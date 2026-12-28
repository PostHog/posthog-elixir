defmodule PostHog.FeatureFlags.FlagsV4ResponseTest do
  use PostHog.Case, async: true

  import ExUnit.CaptureLog
  import Mox

  alias PostHog.API
  alias PostHog.FeatureFlags
  alias PostHog.FeatureFlags.Evaluations
  alias PostHog.FeatureFlags.FlagRecord

  @moduletag config: [supervisor_name: __MODULE__.Instance]
  @name __MODULE__.Instance

  @fixtures Path.expand("../../fixtures/feature_flag_rules_v2", __DIR__)
  @source @fixtures |> Path.join("SOURCE.json") |> File.read!() |> Jason.decode!()
  @readers @fixtures |> Path.join("readers.json") |> File.read!() |> Jason.decode!()
  @values @fixtures |> Path.join("v2_value_evaluation.json") |> File.read!() |> Jason.decode!()

  setup :setup_supervisor
  setup :verify_on_exit!

  test "contract fixtures are unchanged copies" do
    for {file, %{"sha256" => expected}} <- @source["files"] do
      contents = File.read!(Path.join(@fixtures, file))
      assert :sha256 |> :crypto.hash(contents) |> Base.encode16(case: :lower) == expected
    end
  end

  describe "contract reader cases" do
    for %{"id" => id} = reader_case <- @readers["cases"] do
      @tag reader_case: reader_case
      test id, %{reader_case: %{"reader" => reader} = reader_case} do
        body = fixture_body(reader_case)
        key = reader["requested_key"]
        expect_flags(body)

        assert {:ok, snapshot} = FeatureFlags.evaluate_flags(@name, "user")
        value = Evaluations.get_flag(snapshot, key)
        payload = Evaluations.get_flag_payload(snapshot, key)
        record = snapshot.records[key]

        case reader["error_code"] do
          "FLAG_NOT_FOUND" ->
            assert value == nil
            assert record == nil

          "PARSE_ERROR" ->
            assert value === false
            assert payload == nil
            assert FlagRecord.unreadable?(record)

          # The server could not evaluate the flag, so the snapshot does not have it.
          "GENERAL" ->
            assert value == nil
            assert payload == nil
            assert %FlagRecord{failed: true, value: nil, unreadable_field: nil} = record
            assert record.config_version === reader["config_version"]

          _none_or_null_value ->
            assert value === reader["value"]
            assert payload == reader["legacy_payload"]
            assert record.config_version === reader["config_version"]
            refute record.failed
        end

        for {sibling, %{"error_code" => "PARSE_ERROR"}} <-
              Map.get(reader_case, "sibling_expectations", %{}) do
          assert Evaluations.get_flag(snapshot, sibling) === false
          assert snapshot.records[sibling].unreadable_field == "value"
        end
      end
    end
  end

  describe "contract value cases" do
    for %{"id" => id, "expected" => %{"status" => "success"}} = value_case <- @values["cases"] do
      @tag value_case: value_case
      test id, %{value_case: %{"expected" => %{"value" => value}, "legacy" => legacy}} do
        expect_flags(%{"flags" => %{"flag" => typed(value)}}, 2)

        assert {:ok, snapshot} = FeatureFlags.evaluate_flags(@name, "user")
        assert Evaluations.get_flag(snapshot, "flag") === legacy["value"]
        assert Evaluations.enabled?(snapshot, "flag") === legacy["enabled"]
        assert Evaluations.get_flag_payload(snapshot, "flag") == legacy["payload"]
        assert snapshot.records["flag"].value === value

        assert {:ok, result} = FeatureFlags.get_feature_flag_result(@name, "flag", "user")
        assert result.enabled === legacy["enabled"]
        assert result.variant === legacy["variant"]
        assert result.payload == legacy["payload"]
      end
    end
  end

  test "keeps the typed record internally" do
    metadata = %{
      "config_version" => 2.0,
      "rule_type" => "experiment",
      "rule_id" => "rule-1",
      "variant_key" => "test"
    }

    expect_flags(%{
      "flags" => %{
        "flag" =>
          typed("copy", %{
            "reason" => %{"code" => "experiment_split", "condition_index" => 1},
            "metadata" => metadata
          })
      }
    })

    assert {:ok, snapshot} = FeatureFlags.evaluate_flags(@name, "user")

    assert snapshot.records["flag"] == %FlagRecord{
             value: "copy",
             reason_code: "experiment_split",
             condition_index: 1,
             config_version: 2,
             rule_type: "experiment",
             rule_id: "rule-1",
             variant_key: "test"
           }

    assert Evaluations.only(snapshot, []).records == %{}
  end

  test "sends the same event for a typed and an older record" do
    reason = %{"code" => "condition_match", "condition_index" => 0, "description" => "Matched"}
    metadata = %{"id" => 7, "version" => 3, "payload" => ~s({"a":1}), "has_experiment" => true}

    typed =
      typed("test", %{
        "reason" => reason,
        "metadata" => Map.merge(metadata, %{"config_version" => 1, "variant_key" => "test"})
      })

    older = %{"enabled" => true, "variant" => "test", "reason" => reason, "metadata" => metadata}

    [typed_event, older_event] =
      for {record, user} <- [{typed, "typed"}, {older, "older"}] do
        expect_flags(%{"flags" => %{"flag" => record}, "requestId" => "request"})
        assert {:ok, snapshot} = FeatureFlags.evaluate_flags(@name, user)
        assert Evaluations.get_flag(snapshot, "flag") == "test"

        event = Enum.find(all_captured(@name), &(&1.distinct_id == user))
        Map.delete(event.properties, :distinct_id)
      end

    assert typed_event == older_event
    assert typed_event[:"$feature_flag_payload"] == %{"a" => 1}
    assert typed_event[:"$feature_flag_reason"] == reason
  end

  test "ignores a payload sent with a number or object value" do
    record = &typed(&1, %{"metadata" => %{"payload" => ~s("ignored")}})
    expect_flags(%{"flags" => %{"number" => record.(0), "object" => record.(%{"a" => 1})}})

    assert {:ok, snapshot} = FeatureFlags.evaluate_flags(@name, "user")
    assert Evaluations.get_flag(snapshot, "number") === true
    assert Evaluations.get_flag_payload(snapshot, "number") === 0
    assert Evaluations.get_flag_payload(snapshot, "object") == %{"a" => 1}
  end

  test "a failed typed record has no value or payload and reports its failure" do
    record =
      typed(%{"a" => 1}, %{
        "failed" => true,
        "reason" => %{"code" => "dependency_error"},
        "metadata" => %{"id" => 9, "payload" => "1"}
      })

    expect_flags(%{"flags" => %{"flag" => record}})

    assert {:ok, nil} = FeatureFlags.get_feature_flag_result(@name, "flag", "user")
    assert [%{properties: properties}] = all_captured(@name)
    assert properties[:"$feature_flag_error"] == "evaluation_failed"
    assert properties[:"$feature_flag_response"] == nil
    assert properties[:"$feature_flag_id"] == 9
    refute Map.has_key?(properties, :"$feature_flag_payload")
  end

  describe "unreadable typed records" do
    for {field, change} <- [
          {"key", %{"key" => 1}},
          {"value", %{"value" => []}},
          {"failed", %{"failed" => "true"}},
          {"reason", %{"reason" => "text"}},
          {"reason.code", %{"reason" => %{"code" => 1}}},
          {"reason.condition_index", %{"reason" => %{"condition_index" => 0.5}}},
          {"reason.description", %{"reason" => %{"description" => %{}}}},
          {"metadata", %{"metadata" => []}},
          {"metadata.id", %{"metadata" => %{"id" => "1"}}},
          {"metadata.version", %{"metadata" => %{"version" => true}}},
          {"metadata.description", %{"metadata" => %{"description" => 1}}},
          {"metadata.has_experiment", %{"metadata" => %{"has_experiment" => "yes"}}},
          {"metadata.forced_variant", %{"metadata" => %{"forced_variant" => 1}}}
        ] do
      @field field
      @change change
      test "a wrong #{field} fails only its own flag" do
        body = %{"flags" => %{"bad" => typed(true, @change), "good" => typed(true)}}
        expect_flags(body)

        assert {:ok, snapshot} = FeatureFlags.evaluate_flags(@name, "user")
        assert snapshot.records["bad"].unreadable_field == @field
        assert Evaluations.get_flag(snapshot, "bad") === false
        refute Evaluations.enabled?(snapshot, "bad")
        assert Evaluations.get_flag(snapshot, "good") === true
        assert Evaluations.event_properties(snapshot)["$feature/good"]
        refute Map.has_key?(Evaluations.event_properties(snapshot), "$feature/bad")
      end
    end

    test "the only flag of a response reads as disabled instead of failing the call" do
      expect_flags(%{"flags" => %{"flag" => typed([])}}, 2)

      assert {:ok, snapshot} = FeatureFlags.evaluate_flags(@name, "user")
      assert Evaluations.get_flag(snapshot, "flag") === false
      assert snapshot |> Evaluations.only(["flag"]) |> Evaluations.get_flag("flag") === false
      assert {:ok, nil} = FeatureFlags.get_feature_flag_result(@name, "flag", "other-user")

      # The snapshot read and the single read each report the failure.
      assert [_, _] = events = all_captured(@name)

      for %{properties: properties} <- events do
        assert properties[:"$feature_flag_error"] == "evaluation_failed"
        assert properties[:"$feature_flag_response"] == nil
      end
    end

    test "a failed flag with a wrong field still reports its failure" do
      record = typed(nil, %{"failed" => true, "metadata" => "bad"})
      expect_flags(%{"flags" => %{"flag" => record}})

      assert {:ok, nil} = FeatureFlags.get_feature_flag_result(@name, "flag", "user")
      assert [%{properties: properties}] = all_captured(@name)
      assert properties[:"$feature_flag_error"] == "evaluation_failed"
    end

    test "a different key member is ignored" do
      expect_flags(%{"flags" => %{"flag" => typed(true, %{"key" => "other"})}})

      assert {:ok, snapshot} = FeatureFlags.evaluate_flags(@name, "user")
      assert Evaluations.get_flag(snapshot, "flag") === true
    end
  end

  test "ignores wrongly typed rule metadata in an older record" do
    older = %{
      "enabled" => true,
      "metadata" => %{"id" => 1, "rule_type" => 5, "config_version" => "2"}
    }

    expect_flags(%{"flags" => %{"flag" => older}})

    assert {:ok, snapshot} = FeatureFlags.evaluate_flags(@name, "user")
    assert Evaluations.get_flag(snapshot, "flag") === true
    assert %FlagRecord{value: true, config_version: 1, rule_type: nil} = snapshot.records["flag"]
  end

  test "logs older records once per instance and typed records never" do
    read = fn record ->
      expect_flags(%{"flags" => %{"flag" => record}})
      capture_log(fn -> assert {:ok, _snapshot} = FeatureFlags.evaluate_flags(@name, "user") end)
    end

    refute read.(typed(true)) =~ "no typed flag values"
    assert read.(%{"enabled" => true}) =~ "no typed flag values"
    refute read.(%{"enabled" => true}) =~ "no typed flag values"
  end

  defp expect_flags(body, times \\ 1) do
    expect(API.Mock, :request, times, fn _client, :post, "/flags", opts ->
      assert opts[:params] == %{v: 4}
      {:ok, %{status: 200, body: body}}
    end)
  end

  defp typed(value, fields \\ %{}) do
    Map.merge(
      %{
        "key" => "flag",
        "value" => value,
        "reason" => %{"code" => "targeting_match", "condition_index" => 0},
        "metadata" => %{"id" => 1, "version" => 1, "config_version" => 2, "payload" => nil}
      },
      fields
    )
  end

  # A case is a template with members set or removed at "/"-separated paths.
  defp fixture_body(%{"template" => template} = reader_case) do
    body = Map.fetch!(@readers["templates"], template)

    body =
      Enum.reduce(Map.get(reader_case, "set", %{}), body, fn {path, value}, body ->
        put_in(body, split_path(path), value)
      end)

    Enum.reduce(Map.get(reader_case, "remove", []), body, fn path, body ->
      body |> pop_in(split_path(path)) |> elem(1)
    end)
  end

  defp split_path("/" <> path), do: String.split(path, "/")
end
