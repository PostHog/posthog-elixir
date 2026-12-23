defmodule PostHog.FeatureFlags.EvaluationsTest do
  use PostHog.Case,
    async: true,
    group: PostHog

  @moduletag config: [supervisor_name: PostHog]

  import Mox

  alias PostHog.API
  alias PostHog.FeatureFlags
  alias PostHog.FeatureFlags.Evaluations

  setup :setup_supervisor
  setup :verify_on_exit!

  defp stub_flags_response do
    %{
      status: 200,
      body: %{
        "flags" => %{
          "boolean-flag" => %{
            "enabled" => true,
            "key" => "boolean-flag",
            "variant" => nil,
            "metadata" => %{"id" => 1, "version" => 2, "payload" => nil},
            "reason" => %{"code" => "condition_match", "description" => "matched"}
          },
          "variant-flag" => %{
            "enabled" => true,
            "key" => "variant-flag",
            "variant" => "control",
            "metadata" => %{
              "id" => 2,
              "version" => 5,
              "payload" => %{"copy" => "hi"},
              "has_experiment" => true
            },
            "reason" => %{"code" => "condition_match", "description" => "matched"}
          },
          "disabled-flag" => %{
            "enabled" => false,
            "key" => "disabled-flag",
            "variant" => nil,
            "metadata" => %{"id" => 3, "version" => 1, "payload" => nil},
            "reason" => %{"code" => "no_condition_match", "description" => "did not match"}
          }
        },
        "requestId" => "req-abc",
        "evaluatedAt" => 1_700_000_000
      }
    }
  end

  describe "access tracking resources" do
    test "snapshots do not start or link processes to the caller" do
      expect(API.Mock, :request, fn _client, :post, "/flags", _opts ->
        {:ok, stub_flags_response()}
      end)

      {:links, links_before} = Process.info(self(), :links)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      Evaluations.enabled?(snapshot, "boolean-flag")
      _ = Evaluations.only(snapshot, ["variant-flag"])
      _ = Evaluations.only_accessed(snapshot)
      _ = Evaluations.empty(PostHog)

      assert Process.info(self(), :links) == {:links, links_before}
    end

    test "keeps the deprecated accessed_pid field as nil" do
      expect(API.Mock, :request, fn _client, :post, "/flags", _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")

      for snapshot <- [
            snapshot,
            Evaluations.only(snapshot, ["boolean-flag"]),
            Evaluations.only_accessed(snapshot),
            Evaluations.empty(PostHog)
          ] do
        assert %Evaluations{accessed_pid: nil} = snapshot
      end
    end

    test "snapshots stay usable after the creating process exits" do
      expect(API.Mock, :request, fn _client, :post, "/flags", _opts ->
        {:ok, stub_flags_response()}
      end)

      test_pid = self()

      {creator, creator_ref} =
        spawn_monitor(fn ->
          receive do: (:go -> :ok)
          {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
          send(test_pid, {:snapshot, snapshot})
        end)

      allow(API.Mock, test_pid, creator)
      send(creator, :go)
      assert_receive {:snapshot, snapshot}
      assert_receive {:DOWN, ^creator_ref, :process, ^creator, :normal}

      assert Evaluations.enabled?(snapshot, "boolean-flag")
      assert Evaluations.accessed(snapshot) == ["boolean-flag"]
    end
  end

  describe "evaluate_flags/2" do
    test "returns a snapshot containing every evaluated flag" do
      expect(API.Mock, :request, fn _client, :post, "/flags", _opts ->
        {:ok, stub_flags_response()}
      end)

      assert {:ok, %Evaluations{distinct_id: "foo"} = snapshot} =
               FeatureFlags.evaluate_flags("foo")

      assert Evaluations.keys(snapshot) == ["boolean-flag", "disabled-flag", "variant-flag"]
      assert snapshot.request_id == "req-abc"
      assert snapshot.evaluated_at == 1_700_000_000
    end

    test "makes exactly one /flags request" do
      expect(API.Mock, :request, 1, fn _client, :post, "/flags", _opts ->
        {:ok, stub_flags_response()}
      end)

      assert {:ok, _} = FeatureFlags.evaluate_flags("foo")
    end

    test "does not fire any $feature_flag_called events on construction" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      assert {:ok, _} = FeatureFlags.evaluate_flags("foo")
      assert all_captured() == []
    end

    test "returns an empty snapshot without a /flags request for an empty flag key list" do
      deny(API.Mock, :request, 4)

      assert {:ok, %Evaluations{distinct_id: "foo", flags: %{}} = snapshot} =
               FeatureFlags.evaluate_flags(%{distinct_id: "foo", flag_keys: []})

      assert Evaluations.keys(snapshot) == []
    end

    test "evaluates all flags through the normal request path when flag_keys is nil" do
      expect(API.Mock, :request, 1, fn _client, :post, "/flags", opts ->
        assert opts[:json] == %{
                 groups: %{},
                 group_properties: %{},
                 geoip_disable: false,
                 distinct_id: "foo"
               }

        {:ok, stub_flags_response()}
      end)

      assert {:ok, snapshot} =
               FeatureFlags.evaluate_flags(%{distinct_id: "foo", flag_keys: nil})

      assert Evaluations.keys(snapshot) == ["boolean-flag", "disabled-flag", "variant-flag"]
    end

    test "translates :flag_keys into flag_keys_to_evaluate in the request body" do
      expect(API.Mock, :request, fn _client, :post, "/flags", opts ->
        assert opts[:json] == %{
                 groups: %{},
                 group_properties: %{},
                 geoip_disable: false,
                 distinct_id: "foo",
                 flag_keys_to_evaluate: ["boolean-flag", "variant-flag"]
               }

        {:ok, stub_flags_response()}
      end)

      assert {:ok, _} =
               FeatureFlags.evaluate_flags(%{
                 distinct_id: "foo",
                 flag_keys: ["boolean-flag", "variant-flag"]
               })
    end

    test "sends empty group objects and enables GeoIP when options are omitted" do
      expect(API.Mock, :request, fn _client, :post, "/flags", opts ->
        assert opts[:json] == %{
                 distinct_id: "foo",
                 groups: %{},
                 group_properties: %{},
                 geoip_disable: false
               }

        {:ok, stub_flags_response()}
      end)

      assert {:ok, _} = FeatureFlags.evaluate_flags("foo")
    end

    test "preserves explicit group context and GeoIP settings" do
      expect(API.Mock, :request, fn _client, :post, "/flags", opts ->
        assert opts[:json] == %{
                 distinct_id: "foo",
                 groups: %{company: "acme"},
                 group_properties: %{company: %{plan: "paid"}},
                 geoip_disable: true
               }

        {:ok, stub_flags_response()}
      end)

      assert {:ok, _} =
               FeatureFlags.evaluate_flags(%{
                 distinct_id: "foo",
                 groups: %{company: "acme"},
                 group_properties: %{company: %{plan: "paid"}},
                 disable_geoip: true
               })
    end

    test "translates disable_geoip to the flags wire key" do
      expect(API.Mock, :request, fn _client, :post, "/flags", opts ->
        assert opts[:json] == %{
                 groups: %{},
                 group_properties: %{},
                 distinct_id: "foo",
                 geoip_disable: true
               }

        {:ok, stub_flags_response()}
      end)

      assert {:ok, _} =
               FeatureFlags.evaluate_flags(%{distinct_id: "foo", disable_geoip: true})
    end

    test "forwards person_properties unchanged in the request body" do
      expect(API.Mock, :request, fn _client, :post, "/flags", opts ->
        assert opts[:json] == %{
                 groups: %{},
                 group_properties: %{},
                 geoip_disable: false,
                 distinct_id: "foo",
                 person_properties: %{plan: "enterprise"}
               }

        {:ok, stub_flags_response()}
      end)

      assert {:ok, _} =
               FeatureFlags.evaluate_flags(%{
                 distinct_id: "foo",
                 person_properties: %{plan: "enterprise"}
               })
    end

    test "reads distinct_id from context when none is provided" do
      PostHog.set_context(%{distinct_id: "from-context"})

      expect(API.Mock, :request, fn _client, :post, "/flags", opts ->
        assert opts[:json] == %{
                 groups: %{},
                 group_properties: %{},
                 geoip_disable: false,
                 distinct_id: "from-context"
               }

        {:ok, stub_flags_response()}
      end)

      assert {:ok, %Evaluations{distinct_id: "from-context"}} = FeatureFlags.evaluate_flags()
    end

    test "returns an empty snapshot when distinct_id cannot be resolved" do
      assert {:ok, %Evaluations{supervisor_name: PostHog, distinct_id: "", flags: %{}}} =
               FeatureFlags.evaluate_flags(nil)

      assert all_captured() == []
    end

    @tag config: [api_key: "", supervisor_name: PostHog]
    test "returns an empty snapshot when PostHog is disabled" do
      assert {:ok, %Evaluations{distinct_id: "foo", flags: %{}}} =
               FeatureFlags.evaluate_flags("foo")
    end

    @tag config: [supervisor_name: MyPostHog]
    test "supports a named PostHog instance" do
      expect(API.Mock, :request, fn _client, :post, "/flags", _opts ->
        {:ok, stub_flags_response()}
      end)

      assert {:ok, %Evaluations{supervisor_name: MyPostHog}} =
               FeatureFlags.evaluate_flags(MyPostHog, "foo")
    end
  end

  describe "enabled?/2 and get_flag/2" do
    setup do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      %{snapshot: snapshot}
    end

    test "enabled?/2 returns the boolean for known flags", %{snapshot: snapshot} do
      assert Evaluations.enabled?(snapshot, "boolean-flag") == true
      assert Evaluations.enabled?(snapshot, "variant-flag") == true
      assert Evaluations.enabled?(snapshot, "disabled-flag") == false
    end

    test "enabled?/2 returns false for unknown flags and fires a flag_missing event",
         %{snapshot: snapshot} do
      assert Evaluations.enabled?(snapshot, "unknown-flag") == false

      assert [
               %{
                 event: "$feature_flag_called",
                 distinct_id: "foo",
                 properties: %{
                   "$feature_flag": "unknown-flag",
                   "$feature_flag_response": nil,
                   "$feature_flag_error": "flag_missing"
                 }
               }
             ] = all_captured()
    end

    test "get_flag/2 returns the variant when present", %{snapshot: snapshot} do
      assert Evaluations.get_flag(snapshot, "variant-flag") == "control"
    end

    test "get_flag/2 returns true/false for boolean flags", %{snapshot: snapshot} do
      assert Evaluations.get_flag(snapshot, "boolean-flag") == true
      assert Evaluations.get_flag(snapshot, "disabled-flag") == false
    end

    test "get_flag/2 returns nil for unknown flags and fires a flag_missing event",
         %{snapshot: snapshot} do
      assert Evaluations.get_flag(snapshot, "unknown-flag") == nil

      assert [
               %{
                 event: "$feature_flag_called",
                 distinct_id: "foo",
                 properties: %{
                   "$feature_flag": "unknown-flag",
                   "$feature_flag_response": nil,
                   "$feature_flag_error": "flag_missing"
                 }
               }
             ] = all_captured()
    end

    test "fires $feature_flag_called with full metadata", %{snapshot: snapshot} do
      assert Evaluations.get_flag(snapshot, "variant-flag") == "control"

      assert [
               %{
                 event: "$feature_flag_called",
                 distinct_id: "foo",
                 properties: properties
               }
             ] = all_captured()

      assert properties[:"$feature_flag"] == "variant-flag"
      assert properties[:"$feature_flag_response"] == "control"
      assert properties[:"$feature_flag_id"] == 2
      assert properties[:"$feature_flag_version"] == 5
      assert %{"code" => "condition_match"} = properties[:"$feature_flag_reason"]
      assert properties[:"$feature_flag_request_id"] == "req-abc"
      assert properties[:"$feature_flag_evaluated_at"] == 1_700_000_000
      refute Map.has_key?(properties, :"$feature_flag_payload")
      assert properties[:"$feature_flag_has_experiment"] == true
      assert properties[:locally_evaluated] == false
      assert properties["$feature/variant-flag"] == "control"
    end

    test "omits $feature_flag_has_experiment when the response omits has_experiment",
         %{snapshot: snapshot} do
      assert Evaluations.enabled?(snapshot, "boolean-flag")

      assert [%{event: "$feature_flag_called", properties: properties}] = all_captured()
      refute Map.has_key?(properties, :"$feature_flag_has_experiment")
    end

    test "omits $feature_flag_has_experiment on flag_missing events", %{snapshot: snapshot} do
      assert Evaluations.enabled?(snapshot, "unknown-flag") == false

      assert [%{event: "$feature_flag_called", properties: properties}] = all_captured()
      assert properties[:"$feature_flag_error"] == "flag_missing"
      refute Map.has_key?(properties, :"$feature_flag_has_experiment")
    end

    test "dedupes repeated access for the same flag value", %{snapshot: snapshot} do
      Evaluations.enabled?(snapshot, "boolean-flag")
      Evaluations.enabled?(snapshot, "boolean-flag")
      Evaluations.get_flag(snapshot, "boolean-flag")

      assert [%{event: "$feature_flag_called"}] = all_captured()
    end

    test "dedupes normalized group context and emits again when the group changes" do
      expect(API.Mock, :request, 3, fn _client, :post, "/flags", _opts ->
        {:ok, stub_flags_response()}
      end)

      contexts = [
        %{company: "company-1", team: 7},
        %{"team" => "7", "company" => "company-1"},
        %{company: "company-2", team: 7}
      ]

      for groups <- contexts do
        assert {:ok, snapshot} =
                 FeatureFlags.evaluate_flags(%{distinct_id: "group-user", groups: groups})

        assert Evaluations.enabled?(snapshot, "boolean-flag")
      end

      groups = Enum.map(all_captured(), & &1.properties[:"$groups"])

      assert groups == [
               %{"company" => "company-2", "team" => "7"},
               %{"company" => "company-1", "team" => "7"}
             ]
    end

    test "fires again when the same flag returns a different value" do
      true_result = %FeatureFlags.Result{key: "changing-flag", enabled: true}
      false_result = %FeatureFlags.Result{key: "changing-flag", enabled: false}

      FeatureFlags.log_feature_flag_usage(PostHog, "foo", true_result)
      FeatureFlags.log_feature_flag_usage(PostHog, "foo", false_result)
      FeatureFlags.log_feature_flag_usage(PostHog, "foo", true_result)
      FeatureFlags.log_feature_flag_usage(PostHog, "foo", false_result)

      events = all_captured()
      assert length(events) == 2

      assert events
             |> Enum.map(& &1.properties[:"$feature_flag_response"])
             |> Enum.sort() == [false, true]
    end
  end

  describe "get_flag_payload/2" do
    setup do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      %{snapshot: snapshot}
    end

    test "returns the configured payload", %{snapshot: snapshot} do
      assert Evaluations.get_flag_payload(snapshot, "variant-flag") == %{"copy" => "hi"}
    end

    test "returns nil when no payload is configured", %{snapshot: snapshot} do
      assert Evaluations.get_flag_payload(snapshot, "boolean-flag") == nil
    end

    test "returns nil for unknown flags", %{snapshot: snapshot} do
      assert Evaluations.get_flag_payload(snapshot, "unknown-flag") == nil
    end

    test "does not fire a $feature_flag_called event or count as access", %{snapshot: snapshot} do
      Evaluations.get_flag_payload(snapshot, "variant-flag")
      Evaluations.get_flag_payload(snapshot, "unknown-flag")

      assert all_captured() == []
      assert Evaluations.accessed(snapshot) == []
    end
  end

  describe "only_accessed/1" do
    setup do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      %{snapshot: snapshot}
    end

    test "narrows the snapshot to flags accessed via enabled?/2", %{snapshot: snapshot} do
      Evaluations.enabled?(snapshot, "boolean-flag")
      narrowed = Evaluations.only_accessed(snapshot)
      assert Evaluations.keys(narrowed) == ["boolean-flag"]
    end

    test "narrows the snapshot to flags accessed via get_flag/2", %{snapshot: snapshot} do
      Evaluations.get_flag(snapshot, "variant-flag")
      narrowed = Evaluations.only_accessed(snapshot)
      assert Evaluations.keys(narrowed) == ["variant-flag"]
    end

    test "does not include flags read only via get_flag_payload/2", %{snapshot: snapshot} do
      Evaluations.get_flag_payload(snapshot, "variant-flag")
      narrowed = Evaluations.only_accessed(snapshot)
      assert Evaluations.keys(narrowed) == []
    end

    test "returns an empty snapshot when nothing has been accessed", %{snapshot: snapshot} do
      narrowed = Evaluations.only_accessed(snapshot)
      assert Evaluations.keys(narrowed) == []
    end

    test "filtered snapshot does not back-propagate access to the parent",
         %{snapshot: snapshot} do
      Evaluations.enabled?(snapshot, "boolean-flag")
      narrowed = Evaluations.only_accessed(snapshot)

      Evaluations.enabled?(narrowed, "boolean-flag")
      Evaluations.get_flag(narrowed, "variant-flag")

      assert Evaluations.accessed(snapshot) == ["boolean-flag"]
    end

    test "drops keys that were accessed but absent from the snapshot",
         %{snapshot: snapshot} do
      Evaluations.enabled?(snapshot, "boolean-flag")
      Evaluations.enabled?(snapshot, "missing-flag")

      assert Evaluations.accessed(snapshot) == ["boolean-flag"]

      narrowed = Evaluations.only_accessed(snapshot)
      assert Evaluations.keys(narrowed) == ["boolean-flag"]
    end
  end

  describe "only/2" do
    setup do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      %{snapshot: snapshot}
    end

    test "narrows the snapshot to the requested keys", %{snapshot: snapshot} do
      narrowed = Evaluations.only(snapshot, ["boolean-flag", "variant-flag"])
      assert Evaluations.keys(narrowed) == ["boolean-flag", "variant-flag"]
    end

    test "silently drops unknown keys", %{snapshot: snapshot} do
      narrowed = Evaluations.only(snapshot, ["boolean-flag", "does-not-exist"])
      assert Evaluations.keys(narrowed) == ["boolean-flag"]
    end

    test "preserves snapshot metadata", %{snapshot: snapshot} do
      narrowed = Evaluations.only(snapshot, ["boolean-flag"])

      assert narrowed.distinct_id == snapshot.distinct_id
      assert narrowed.supervisor_name == snapshot.supervisor_name
      assert narrowed.request_id == snapshot.request_id
      assert narrowed.evaluated_at == snapshot.evaluated_at
    end
  end

  describe "event_properties/1" do
    setup do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      %{snapshot: snapshot}
    end

    test "produces $feature/<key> entries for every flag", %{snapshot: snapshot} do
      properties = Evaluations.event_properties(snapshot)

      assert properties["$feature/boolean-flag"] == true
      assert properties["$feature/variant-flag"] == "control"
      assert properties["$feature/disabled-flag"] == false
    end

    test "omits $active_feature_flags", %{snapshot: snapshot} do
      properties = Evaluations.event_properties(snapshot)

      refute Map.has_key?(properties, :"$active_feature_flags")
      refute Map.has_key?(properties, "$active_feature_flags")
    end

    test "keeps an empty-string variant as the $feature/<key> value" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok,
         %{
           status: 200,
           body: %{
             "flags" => %{
               "legacy-ui" => %{"enabled" => true, "key" => "legacy-ui", "variant" => ""}
             }
           }
         }}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      properties = Evaluations.event_properties(snapshot)

      assert properties == %{"$feature/legacy-ui" => ""}
    end
  end

  describe "set_in_context/2" do
    test "merges $feature/<key> into the context without $active_feature_flags" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      :ok = FeatureFlags.set_in_context(snapshot)

      context = PostHog.get_context()
      assert context["$feature/boolean-flag"] == true
      assert context["$feature/variant-flag"] == "control"
      assert context["$feature/disabled-flag"] == false
      refute Map.has_key?(context, :"$active_feature_flags")
    end

    test "captures triggered after set_in_context attach the snapshot's properties" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      :ok = FeatureFlags.set_in_context(snapshot)

      :ok = PostHog.capture("page_viewed", %{distinct_id: "foo"})

      assert [
               %{
                 event: "page_viewed",
                 distinct_id: "foo",
                 properties: properties
               }
             ] = all_captured()

      assert properties["$feature/boolean-flag"] == true
      assert properties["$feature/variant-flag"] == "control"
      refute Map.has_key?(properties, :"$active_feature_flags")
    end

    test "set_in_context keeps a caller-supplied $active_feature_flags already in context" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      :ok = PostHog.set_context(%{"$active_feature_flags": ["custom"]})
      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      :ok = FeatureFlags.set_in_context(snapshot)
      :ok = PostHog.capture("page_viewed", %{distinct_id: "foo"})

      assert [%{event: "page_viewed", properties: properties}] = all_captured()
      assert properties[:"$active_feature_flags"] == ["custom"]
      assert properties["$feature/variant-flag"] == "control"
    end

    test "captures with a string-key $active_feature_flags do not also carry an atom key" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      :ok = FeatureFlags.set_in_context(snapshot)

      :ok =
        PostHog.capture("page_viewed", %{
          "$active_feature_flags" => ["custom"],
          distinct_id: "foo"
        })

      assert [%{event: "page_viewed", properties: properties}] = all_captured()
      assert properties["$active_feature_flags"] == ["custom"]
      refute Map.has_key?(properties, :"$active_feature_flags")
      assert properties["$feature/variant-flag"] == "control"
    end

    test "does not trigger an additional /flags request when capturing" do
      expect(API.Mock, :request, 1, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      :ok = FeatureFlags.set_in_context(snapshot)
      :ok = PostHog.capture("page_viewed", %{distinct_id: "foo"})
    end
  end

  describe "payload normalization" do
    test "JSON-decodes string payloads from the response" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok,
         %{
           status: 200,
           body: %{
             "flags" => %{
               "json-flag" => %{
                 "enabled" => true,
                 "key" => "json-flag",
                 "metadata" => %{"payload" => ~s({"copy":"hi","count":3})}
               }
             }
           }
         }}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")

      assert Evaluations.get_flag_payload(snapshot, "json-flag") ==
               %{"copy" => "hi", "count" => 3}
    end

    test "leaves non-JSON string payloads as-is" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok,
         %{
           status: 200,
           body: %{
             "flags" => %{
               "string-flag" => %{
                 "enabled" => true,
                 "key" => "string-flag",
                 "metadata" => %{"payload" => "not json"}
               }
             }
           }
         }}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")

      assert Evaluations.get_flag_payload(snapshot, "string-flag") == "not json"
    end

    test "leaves nil payloads as nil" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      assert Evaluations.get_flag_payload(snapshot, "boolean-flag") == nil
    end
  end

  describe "errors_while_computing propagation" do
    defp errored_flags_response do
      response = stub_flags_response()
      put_in(response, [:body, "errorsWhileComputingFlags"], true)
    end

    test "attaches errors_while_computing_flags to events for known flags" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, errored_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      assert snapshot.errors_while_computing == true
      Evaluations.enabled?(snapshot, "boolean-flag")

      assert [
               %{
                 event: "$feature_flag_called",
                 properties: %{
                   "$feature_flag": "boolean-flag",
                   "$feature_flag_error": "errors_while_computing_flags"
                 }
               }
             ] = all_captured()
    end

    test "combines errors_while_computing_flags with flag_missing for missing flags" do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, errored_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      Evaluations.enabled?(snapshot, "missing-flag")

      assert [
               %{
                 event: "$feature_flag_called",
                 properties: %{
                   "$feature_flag": "missing-flag",
                   "$feature_flag_error": "errors_while_computing_flags,flag_missing"
                 }
               }
             ] = all_captured()
    end

    test "omits $feature_flag_error when there are no errors", %{} do
      # uses the default stub_flags_response with errorsWhileComputingFlags absent
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok, stub_flags_response()}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      Evaluations.enabled?(snapshot, "boolean-flag")

      assert [%{properties: properties}] = all_captured()
      refute Map.has_key?(properties, :"$feature_flag_error")
    end
  end

  describe "empty snapshot fallback" do
    test "evaluate_flags(nil) returns an empty snapshot, not an error" do
      assert {:ok, %Evaluations{supervisor_name: PostHog, distinct_id: "", flags: %{}}} =
               FeatureFlags.evaluate_flags(nil)
    end

    test "empty snapshot does not fire events when accessed" do
      {:ok, snapshot} = FeatureFlags.evaluate_flags(nil)

      Evaluations.enabled?(snapshot, "any-flag")
      Evaluations.get_flag(snapshot, "any-flag")
      Evaluations.get_flag_payload(snapshot, "any-flag")

      assert all_captured() == []
    end
  end

  describe "minimal flag called events gate" do
    setup do
      expect(API.Mock, :request, fn _client, _method, _url, _opts ->
        {:ok,
         %{
           status: 200,
           body: %{
             "flags" => %{
               "plain-flag" => %{
                 "enabled" => true,
                 "metadata" => %{"id" => 1, "version" => 2, "has_experiment" => false}
               },
               "experiment-flag" => %{
                 "enabled" => true,
                 "variant" => "control",
                 "metadata" => %{"id" => 2, "version" => 5, "has_experiment" => true}
               }
             },
             "requestId" => "req-abc",
             "evaluatedAt" => 1_700_000_000,
             "minimalFlagCalledEvents" => true
           }
         }}
      end)

      {:ok, snapshot} = FeatureFlags.evaluate_flags("foo")
      %{snapshot: snapshot}
    end

    test "events fired from the snapshot respect the gate per flag", %{snapshot: snapshot} do
      assert Evaluations.enabled?(snapshot, "plain-flag") == true
      assert Evaluations.get_flag(snapshot, "experiment-flag") == "control"

      events = all_captured()
      assert length(events) == 2

      assert %{event: "$feature_flag_called", distinct_id: "foo", properties: minimal} =
               Enum.find(events, &(&1.properties[:"$feature_flag"] == "plain-flag"))

      assert %{event: "$feature_flag_called", distinct_id: "foo", properties: full} =
               Enum.find(events, &(&1.properties[:"$feature_flag"] == "experiment-flag"))

      assert minimal == %{
               locally_evaluated: false,
               "$feature_flag": "plain-flag",
               "$feature_flag_response": true,
               "$feature_flag_has_experiment": false,
               "$feature_flag_id": 1,
               "$feature_flag_version": 2,
               "$feature_flag_request_id": "req-abc",
               "$feature_flag_evaluated_at": 1_700_000_000,
               "$lib": "posthog-elixir",
               "$lib_version": PostHog.Lib.version(),
               "$is_server": true
             }

      assert full["$feature/experiment-flag"] == "control"
      assert full[:"$feature_flag_has_experiment"] == true
      assert full[:"$is_server"] == true
    end

    test "missing flags fall back to the full event shape", %{snapshot: snapshot} do
      assert Evaluations.enabled?(snapshot, "unknown-flag") == false

      assert [%{event: "$feature_flag_called", properties: properties}] = all_captured()
      assert properties[:"$feature_flag_error"] == "flag_missing"
      assert properties[:"$is_server"] == true
    end
  end
end
