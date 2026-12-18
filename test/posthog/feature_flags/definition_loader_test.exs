defmodule PostHog.FeatureFlags.DefinitionLoaderTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  import Mox

  alias PostHog.FeatureFlags.DefinitionLoader

  defmodule ShutdownProvider do
    @behaviour PostHog.FeatureFlags.FlagDefinitionCacheProvider

    def should_fetch_flag_definitions(_state), do: true
    def get_flag_definitions(_state), do: nil
    def on_flag_definitions_received(_state, _definitions), do: :ok

    def shutdown(owner) do
      send(owner, :provider_shutdown)
      :ok
    end
  end

  defmodule RedactedProvider do
    @behaviour PostHog.FeatureFlags.FlagDefinitionCacheProvider

    def should_fetch_flag_definitions(_state), do: false
    def get_flag_definitions(state), do: state.cached
    def on_flag_definitions_received(_state, _definitions), do: :ok

    def shutdown(state) do
      send(state.owner, :redacted_shutdown)
      :ok
    end
  end

  defmodule FailingReadProvider do
    @behaviour PostHog.FeatureFlags.FlagDefinitionCacheProvider

    def should_fetch_flag_definitions(_state), do: false
    def get_flag_definitions(_state), do: raise("cache unavailable")
    def on_flag_definitions_received(_state, _definitions), do: :ok
    def shutdown(_state), do: :ok
  end

  setup :set_mox_from_context
  setup :verify_on_exit!

  defp config(name, overrides \\ []) do
    [
      api_key: "project-token",
      secret_key: "secret-value",
      api_client_module: PostHog.API.Mock,
      supervisor_name: name,
      test_mode: true,
      feature_flags_poll_interval_ms: 60_000
    ]
    |> Keyword.merge(overrides)
    |> PostHog.Config.validate!()
    |> Map.put(:sender_pool_size, 1)
  end

  defp envelope(key \\ "flag") do
    %{
      "flags" => [%{"key" => key, "active" => true, "filters" => %{"groups" => []}}],
      "group_type_mapping" => %{"0" => "organization"},
      "cohorts" => %{"1" => %{}}
    }
  end

  test "wire envelope includes bearer auth, query, and ETag; 304 preserves definitions" do
    test = self()

    PostHog.API.Mock
    |> stub_with(PostHog.API.Stub)
    |> expect(:request, fn :stub_client, :get, "/flags/definitions", opts ->
      send(test, {:request, opts})
      {:ok, %{status: 200, headers: %{"etag" => ["v1"]}, body: envelope()}}
    end)
    |> expect(:request, fn :stub_client, :get, "/flags/definitions", opts ->
      send(test, {:request, opts})
      {:ok, %{status: 304, headers: [{"ETag", "v2"}], body: nil}}
    end)
    |> expect(:request, fn :stub_client, :get, "/flags/definitions", opts ->
      send(test, {:request, opts})
      {:ok, %{status: 304, headers: %{}, body: nil}}
    end)

    cfg = config(__MODULE__.Wire)
    start_supervised!({PostHog.Supervisor, cfg})

    assert DefinitionLoader.ready?(__MODULE__.Wire)
    assert DefinitionLoader.definitions(__MODULE__.Wire).flags_by_key["flag"]
    assert_receive {:request, first}
    assert first[:params] == %{token: "project-token", send_cohorts: true}
    assert {"authorization", "Bearer secret-value"} in first[:headers]
    refute Keyword.has_key?(first, :json)

    loader = GenServer.whereis(PostHog.Registry.via(__MODULE__.Wire, DefinitionLoader))
    loaded_at = :sys.get_state(loader).loaded_at
    Process.sleep(1)
    assert :ok = DefinitionLoader.refresh(__MODULE__.Wire)
    assert_receive {:request, second}
    assert {"if-none-match", "v1"} in second[:headers]
    assert DateTime.compare(:sys.get_state(loader).loaded_at, loaded_at) == :gt
    assert DefinitionLoader.definitions(__MODULE__.Wire).flags_by_key["flag"]

    assert :ok = DefinitionLoader.refresh(__MODULE__.Wire)
    assert_receive {:request, third}
    assert {"if-none-match", "v2"} in third[:headers]
    refute Map.has_key?(PostHog.config(__MODULE__.Wire), :secret_key)
  end

  test "cached definitions remain readable while a refresh is in flight" do
    owner = self()

    PostHog.API.Mock
    |> stub_with(PostHog.API.Stub)
    |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
      {:ok, %{status: 200, body: envelope("stale"), headers: %{}}}
    end)
    |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
      send(owner, {:refresh_started, self()})
      receive(do: (:release_refresh -> :ok))
      {:ok, %{status: 503, body: %{}, headers: %{}}}
    end)

    start_supervised!({PostHog.Supervisor, config(__MODULE__.ConcurrentRead)})
    refresh = Task.async(fn -> DefinitionLoader.refresh(__MODULE__.ConcurrentRead) end)
    assert_receive {:refresh_started, refresh_worker}

    read = Task.async(fn -> DefinitionLoader.evaluation_state(__MODULE__.ConcurrentRead, []) end)

    case Task.yield(read, 100) do
      {:ok, state} ->
        assert state.definitions.flags_by_key["stale"]

      nil ->
        send(refresh_worker, :release_refresh)
        flunk("cached definitions were blocked by the in-flight refresh")
    end

    send(refresh_worker, :release_refresh)
    assert :ok = Task.await(refresh)
  end

  test "valid empty definitions are ready and transient or malformed refreshes preserve stale data" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)

    {:ok, counter} = Agent.start_link(fn -> 0 end)

    expect(PostHog.API.Mock, :request, 3, fn :stub_client, :get, "/flags/definitions", _opts ->
      case Agent.get_and_update(counter, &{&1, &1 + 1}) do
        0 -> {:ok, %{status: 200, body: envelope("stale"), headers: %{}}}
        1 -> {:ok, %{status: 503, body: %{}, headers: %{}}}
        2 -> {:ok, %{status: 200, body: %{"flags" => []}, headers: %{}}}
      end
    end)

    start_supervised!({PostHog.Supervisor, config(__MODULE__.Stale)})
    assert DefinitionLoader.definitions(__MODULE__.Stale).flags_by_key["stale"]

    log = capture_log(fn -> DefinitionLoader.refresh(__MODULE__.Stale) end)
    assert log =~ "HTTP 503"
    assert DefinitionLoader.definitions(__MODULE__.Stale).flags_by_key["stale"]

    log = capture_log(fn -> DefinitionLoader.refresh(__MODULE__.Stale) end)
    assert log =~ "malformed"
    assert DefinitionLoader.definitions(__MODULE__.Stale).flags_by_key["stale"]
  end

  test "a flag local evaluation never resolves warns once until its definition changes" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    checkout = %{"key" => "checkout", "active" => true, "ensure_experience_continuity" => true}
    # The unresolvable-flag check raises on this cohort, which holds an improper list that no
    # JSON definition can produce.
    unreadable = %{"type" => "cohort", "value" => "unreadable"}

    malformed = %{
      "key" => "malformed",
      "active" => true,
      "filters" => %{"groups" => [%{"properties" => [unreadable]}]}
    }

    # The flags service marks a dependency cycle with an empty chain.
    empty_chain = %{
      "type" => "flag",
      "key" => "empty-chain",
      "operator" => "flag_evaluates_to",
      "value" => true,
      "dependency_chain" => []
    }

    cycle = %{
      "key" => "empty-chain",
      "active" => true,
      "filters" => %{"groups" => [%{"properties" => [empty_chain]}]}
    }

    server_regex = %{"key" => "plan", "operator" => "regex", "value" => "(*FAIL)"}

    regex = %{
      "key" => "server-regex",
      "active" => true,
      "filters" => %{"groups" => [%{"properties" => [server_regex]}]}
    }

    object_search = %{
      "key" => "object-search",
      "active" => true,
      "filters" => %{
        "groups" => [
          %{"properties" => [%{"key" => "plan", "operator" => "icontains", "value" => %{}}]}
        ]
      }
    }

    # Each cohort references the two before it, so checking every path would take minutes.
    dag_cohorts =
      Map.new(0..40, fn index ->
        values =
          if index < 2,
            do: [%{"key" => "plan", "value" => "pro"}],
            else: [
              %{"type" => "cohort", "value" => index - 1},
              %{"type" => "cohort", "value" => index - 2}
            ]

        {to_string(index), %{"type" => "AND", "values" => values}}
      end)

    dag = %{
      "key" => "shared-cohorts",
      "active" => true,
      "filters" => %{"groups" => [%{"properties" => [%{"type" => "cohort", "value" => 40}]}]}
    }

    body = fn checkout ->
      %{
        envelope()
        | "flags" => [checkout, malformed, cycle, regex, object_search, dag],
          "cohorts" =>
            Map.put(dag_cohorts, "unreadable", %{"type" => "AND", "values" => [%{} | :improper]})
      }
    end

    expect(PostHog.API.Mock, :request, 4, fn :stub_client, :get, "/flags/definitions", _opts ->
      case Agent.get_and_update(counter, &{&1, &1 + 1}) do
        n when n in [0, 1] -> {:ok, %{status: 200, body: body.(checkout), headers: %{}}}
        2 -> {:ok, %{status: 304, body: nil, headers: %{}}}
        3 -> {:ok, %{status: 200, body: body.(Map.put(checkout, "version", 2)), headers: %{}}}
      end
    end)

    name = __MODULE__.Unresolvable
    warnings = &(~r/"checkout".*\(reason: experience_continuity\)/ |> Regex.scan(&1) |> length())

    unsupported_warnings =
      &(~r/"([a-z-]+)".*\(reason: unsupported_definition\)/
        |> Regex.scan(&1, capture: :all_but_first)
        |> List.flatten()
        |> Enum.sort())

    log =
      capture_log(fn ->
        start_supervised!({PostHog.Supervisor, config(name)})
        assert DefinitionLoader.definitions(name).flags_by_key["malformed"]
      end)

    assert warnings.(log) == 1
    assert unsupported_warnings.(log) == ["empty-chain", "object-search", "server-regex"]

    unchanged = capture_log(fn -> for _ <- 1..2, do: DefinitionLoader.refresh(name) end)
    assert warnings.(unchanged) == 0
    assert unsupported_warnings.(unchanged) == []

    changed = capture_log(fn -> DefinitionLoader.refresh(name) end)
    assert warnings.(changed) == 1
  end

  test "auth and quota responses clear definitions while empty complete definitions remain ready" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)

    {:ok, counter} = Agent.start_link(fn -> 0 end)

    expect(PostHog.API.Mock, :request, 3, fn :stub_client, :get, "/flags/definitions", _opts ->
      case Agent.get_and_update(counter, &{&1, &1 + 1}) do
        0 ->
          {:ok, %{status: 200, body: envelope(), headers: %{}}}

        1 ->
          {:ok, %{status: 401, body: %{}, headers: %{}}}

        2 ->
          {:ok,
           %{
             status: 200,
             body: %{"flags" => [], "group_type_mapping" => %{}, "cohorts" => %{}},
             headers: %{}
           }}
      end
    end)

    start_supervised!({PostHog.Supervisor, config(__MODULE__.Clear)})
    assert DefinitionLoader.ready?(__MODULE__.Clear)
    capture_log(fn -> DefinitionLoader.refresh(__MODULE__.Clear) end)
    refute DefinitionLoader.ready?(__MODULE__.Clear)
    DefinitionLoader.refresh(__MODULE__.Clear)
    assert DefinitionLoader.ready?(__MODULE__.Clear)
    assert DefinitionLoader.definitions(__MODULE__.Clear).flags == []
  end

  test "a successful 200 without ETag clears the prior API validator" do
    test = self()

    PostHog.API.Mock
    |> stub_with(PostHog.API.Stub)
    |> expect(:request, fn :stub_client, :get, "/flags/definitions", opts ->
      send(test, {:etag_request, opts})
      {:ok, %{status: 200, body: envelope(), headers: %{"etag" => "v1"}}}
    end)
    |> expect(:request, fn :stub_client, :get, "/flags/definitions", opts ->
      send(test, {:etag_request, opts})
      {:ok, %{status: 200, body: envelope(), headers: %{}}}
    end)
    |> expect(:request, fn :stub_client, :get, "/flags/definitions", opts ->
      send(test, {:etag_request, opts})
      {:ok, %{status: 304, body: nil, headers: %{}}}
    end)

    start_supervised!({PostHog.Supervisor, config(__MODULE__.EtagClear)})
    assert_receive {:etag_request, first}
    refute Enum.any?(first[:headers], &(elem(&1, 0) == "if-none-match"))

    DefinitionLoader.refresh(__MODULE__.EtagClear)
    assert_receive {:etag_request, second}
    assert {"if-none-match", "v1"} in second[:headers]

    DefinitionLoader.refresh(__MODULE__.EtagClear)
    assert_receive {:etag_request, third}
    refute Enum.any?(third[:headers], &(elem(&1, 0) == "if-none-match"))
  end

  test "transport failures preserve stale definitions and never log bearer secrets" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)
    secret = "secret-value"
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    expect(PostHog.API.Mock, :request, 2, fn :stub_client, :get, "/flags/definitions", _opts ->
      case Agent.get_and_update(counter, &{&1, &1 + 1}) do
        0 -> {:ok, %{status: 200, body: envelope("stale"), headers: %{}}}
        1 -> {:error, %RuntimeError{message: "authorization Bearer #{secret}"}}
      end
    end)

    start_supervised!({PostHog.Supervisor, config(__MODULE__.Transport)})

    log = capture_log(fn -> DefinitionLoader.refresh(__MODULE__.Transport) end)
    assert log =~ "request failed"
    refute log =~ secret
    assert DefinitionLoader.definitions(__MODULE__.Transport).flags_by_key["stale"]
  end

  test "401, 402, and 403 clear definitions while 429 preserves stale state and backs off" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)
    statuses = [401, 402, 403, 429]
    responses = Enum.flat_map(statuses, fn status -> [:ok, status] end)
    {:ok, queue} = Agent.start_link(fn -> responses end)
    owner = self()

    expect(PostHog.API.Mock, :request, 8, fn :stub_client, :get, "/flags/definitions", _opts ->
      case Agent.get_and_update(queue, fn [next | rest] -> {next, rest} end) do
        :ok ->
          {:ok, %{status: 200, body: envelope(), headers: %{}}}

        status ->
          send(owner, {:status_request, status})
          {:ok, %{status: status, body: %{}, headers: %{}}}
      end
    end)

    for status <- statuses do
      name = Module.concat(__MODULE__, "Status#{status}")

      start_supervised!(
        {PostHog.Supervisor, config(name, feature_flags_poll_interval_ms: 60_000)}
      )

      assert DefinitionLoader.ready?(name)
      capture_log(fn -> DefinitionLoader.refresh(name) end)
      assert_receive {:status_request, ^status}

      if status == 429 do
        assert DefinitionLoader.ready?(name)
        loader = GenServer.whereis(PostHog.Registry.via(name, DefinitionLoader))
        state = :sys.get_state(loader)
        assert state.quota_backoff_ms == 120_000
        assert Process.read_timer(state.timer_ref) > 60_000
      else
        refute DefinitionLoader.ready?(name)
      end

      assert :ok = stop_supervised(name)
    end
  end

  test "named instances keep independent immutable definition state" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)

    expect(PostHog.API.Mock, :request, fn :stub_client, :get, "/flags/definitions", _opts ->
      {:ok, %{status: 200, body: envelope("first"), headers: %{}}}
    end)

    start_supervised!({PostHog.Supervisor, config(__MODULE__.First)})
    assert DefinitionLoader.definitions(__MODULE__.First).flags_by_key["first"]

    expect(PostHog.API.Mock, :request, fn :stub_client, :get, "/flags/definitions", _opts ->
      {:ok, %{status: 200, body: envelope("second"), headers: %{}}}
    end)

    start_supervised!({PostHog.Supervisor, config(__MODULE__.Second)})
    assert DefinitionLoader.definitions(__MODULE__.First).flags_by_key["first"]
    refute DefinitionLoader.definitions(__MODULE__.First).flags_by_key["second"]
    assert DefinitionLoader.definitions(__MODULE__.Second).flags_by_key["second"]
  end

  test "registry config redacts privileged key and provider state" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)
    sentinel = {:do_not_expose, make_ref()}

    cfg =
      config(__MODULE__.Redacted,
        enable_local_evaluation: false,
        flag_definition_cache_provider: {ShutdownProvider, sentinel}
      )

    start_supervised!({PostHog.Supervisor, cfg})
    public = PostHog.config(__MODULE__.Redacted)
    refute Map.has_key?(public, :secret_key)
    refute Map.has_key?(public, :flag_definition_cache_provider)
    refute inspect(public) =~ inspect(sentinel)
  end

  test "concurrent manual refreshes are serialized without overlapping API loads" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)
    {:ok, activity} = Agent.start_link(fn -> %{active: 0, max: 0} end)

    expect(PostHog.API.Mock, :request, 6, fn :stub_client, :get, "/flags/definitions", _opts ->
      Agent.update(activity, fn state ->
        active = state.active + 1
        %{state | active: active, max: max(state.max, active)}
      end)

      Process.sleep(5)
      Agent.update(activity, &%{&1 | active: &1.active - 1})
      {:ok, %{status: 200, body: envelope(), headers: %{}}}
    end)

    start_supervised!({PostHog.Supervisor, config(__MODULE__.Serialized)})
    assert DefinitionLoader.ready?(__MODULE__.Serialized)

    1..5
    |> Enum.map(fn _index ->
      Task.async(fn -> DefinitionLoader.refresh(__MODULE__.Serialized) end)
    end)
    |> Task.await_many()

    assert Agent.get(activity, & &1.max) == 1
  end

  test "timed-out definition requests are killed before bounded shutdown and provider cleanup" do
    owner = self()
    stub_with(PostHog.API.Mock, PostHog.API.Stub)

    expect(PostHog.API.Mock, :request, fn :stub_client, :get, "/flags/definitions", _opts ->
      send(owner, {:definition_request_started, self()})
      receive do: (:never -> :ok)
    end)

    cfg =
      config(__MODULE__.Blocked,
        flag_definition_request_timeout_ms: 40,
        flag_definition_cache_provider_timeout_ms: 40,
        flag_definition_cache_provider: {ShutdownProvider, owner}
      )

    start_supervised!({PostHog.Supervisor, cfg})
    assert_receive {:definition_request_started, request_worker}
    request_monitor = Process.monitor(request_worker)
    assert_receive {:DOWN, ^request_monitor, :process, ^request_worker, _reason}
    refute Process.alive?(request_worker)

    loader = GenServer.whereis(PostHog.Registry.via(__MODULE__.Blocked, DefinitionLoader))
    assert :sys.get_state(loader).initial_load_complete?
    refute DefinitionLoader.ready?(__MODULE__.Blocked)
    refute_received :provider_shutdown

    started = System.monotonic_time(:millisecond)
    assert :ok = stop_supervised(__MODULE__.Blocked)
    assert System.monotonic_time(:millisecond) - started < 500
    assert_receive :provider_shutdown
  end

  test "loader state and child start MFA redact secret and provider sentinels" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)
    secret = "secret-sentinel-#{System.unique_integer()}"
    provider_sentinel = "provider-sentinel-#{System.unique_integer()}"

    provider = %{
      owner: self(),
      sentinel: provider_sentinel,
      cached: envelope("redacted")
    }

    cfg =
      config(__MODULE__.Inspect,
        secret_key: secret,
        flag_definition_cache_provider: {RedactedProvider, provider}
      )

    spec = DefinitionLoader.child_spec(config: cfg, callers: [self()])
    refute inspect(spec) =~ secret
    refute inspect(spec) =~ provider_sentinel

    start_supervised!({PostHog.Supervisor, cfg})
    assert DefinitionLoader.ready?(__MODULE__.Inspect)
    loader = GenServer.whereis(PostHog.Registry.via(__MODULE__.Inspect, DefinitionLoader))
    refute inspect(:sys.get_state(loader)) =~ secret
    refute inspect(:sys.get_state(loader)) =~ provider_sentinel
    stop_supervised(__MODULE__.Inspect)
    assert_receive :redacted_shutdown
  end

  test "child shutdown budget covers request and three serial provider boundaries" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)

    cfg =
      config(__MODULE__.Budget,
        flag_definition_request_timeout_ms: 11,
        flag_definition_cache_provider_timeout_ms: 13
      )

    spec = DefinitionLoader.child_spec(config: cfg, callers: [])
    assert spec.shutdown == 11 + 3 * 13 + 1_000
  end

  test "429 backoff never schedules sooner than a long configured baseline" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    expect(PostHog.API.Mock, :request, 2, fn :stub_client, :get, "/flags/definitions", _opts ->
      case Agent.get_and_update(counter, &{&1, &1 + 1}) do
        0 -> {:ok, %{status: 200, body: envelope(), headers: %{}}}
        1 -> {:ok, %{status: 429, body: %{}, headers: %{}}}
      end
    end)

    baseline = 120_000

    start_supervised!(
      {PostHog.Supervisor,
       config(__MODULE__.LongBackoff, feature_flags_poll_interval_ms: baseline)}
    )

    capture_log(fn -> DefinitionLoader.refresh(__MODULE__.LongBackoff) end)
    loader = GenServer.whereis(PostHog.Registry.via(__MODULE__.LongBackoff, DefinitionLoader))
    state = :sys.get_state(loader)
    assert state.quota_backoff_ms >= baseline
    assert Process.read_timer(state.timer_ref) >= baseline - 100
  end

  test "disabled polling loads once, schedules no timer, and still refreshes manually" do
    for {suffix, interval} <- [{ZeroInterval, 0}, {NilInterval, nil}] do
      name = Module.concat(__MODULE__, suffix)
      test = self()
      stub_with(PostHog.API.Mock, PostHog.API.Stub)

      expect(PostHog.API.Mock, :request, 2, fn :stub_client, :get, "/flags/definitions", _opts ->
        send(test, {:loaded, name})
        {:ok, %{status: 200, body: envelope(), headers: %{}}}
      end)

      start_supervised!(
        {PostHog.Supervisor, config(name, feature_flags_poll_interval_ms: interval)}
      )

      assert DefinitionLoader.ready?(name)
      assert_received {:loaded, ^name}
      loader = GenServer.whereis(PostHog.Registry.via(name, DefinitionLoader))
      assert :sys.get_state(loader).timer_ref == nil

      assert :ok = DefinitionLoader.refresh(name)
      assert_received {:loaded, ^name}
      assert :sys.get_state(loader).timer_ref == nil
      assert :ok = stop_supervised(name)
    end
  end

  test "disabled polling schedules no quota backoff re-poll after a 429" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)

    expect(PostHog.API.Mock, :request, fn :stub_client, :get, "/flags/definitions", _opts ->
      {:ok, %{status: 429, body: %{}, headers: %{}}}
    end)

    name = __MODULE__.DisabledQuota

    capture_log(fn ->
      start_supervised!({PostHog.Supervisor, config(name, feature_flags_poll_interval_ms: 0)})
      refute DefinitionLoader.ready?(name)
    end)

    loader = GenServer.whereis(PostHog.Registry.via(name, DefinitionLoader))
    state = :sys.get_state(loader)
    assert state.quota_backoff_ms != nil
    assert state.timer_ref == nil
  end

  test "disabled polling logs once that definitions refresh only through reload_feature_flags/1" do
    stub_with(PostHog.API.Mock, PostHog.API.Stub)

    disabled =
      capture_log(fn ->
        start_supervised!(
          {PostHog.Supervisor, config(__MODULE__.DisabledLog, feature_flags_poll_interval_ms: 0)}
        )

        assert DefinitionLoader.ready?(__MODULE__.DisabledLog)
      end)

    assert [_line] =
             Regex.scan(~r/automatic feature flag definition polling is disabled/, disabled)

    assert disabled =~ "PostHog.FeatureFlags.reload_feature_flags/1"

    enabled =
      capture_log(fn ->
        start_supervised!({PostHog.Supervisor, config(__MODULE__.EnabledLog)})
        assert DefinitionLoader.ready?(__MODULE__.EnabledLog)
      end)

    refute enabled =~ "polling is disabled"
  end

  describe "read-triggered retries of a failed first load" do
    defp start_with_clock(name, overrides) do
      clock = start_supervised!({Agent, fn -> 0 end}, id: {:clock, name})

      config =
        name
        |> config(overrides)
        |> Map.put(:flag_definition_monotonic_ms, fn -> Agent.get(clock, & &1) end)

      capture_log(fn ->
        start_supervised!({PostHog.Supervisor, config})

        # The initial load runs in handle_continue; this call waits for it and its backoff bookkeeping.
        refute DefinitionLoader.ready?(name)
      end)

      clock
    end

    defp advance(clock, ms), do: Agent.update(clock, &(&1 + ms))

    defp read_flag(name) do
      {:ok, _snapshot} =
        PostHog.FeatureFlags.evaluate_flags(name, %{
          distinct_id: "user",
          only_evaluate_locally: true
        })

      # Wait until the loader has handled any retry this read requested.
      _state = :sys.get_state(GenServer.whereis(PostHog.Registry.via(name, DefinitionLoader)))
      :ok
    end

    defp respond_with(test, responses) do
      {:ok, agent} = Agent.start_link(fn -> responses end)

      stub(PostHog.API.Mock, :request, fn :stub_client, :get, "/flags/definitions", _opts ->
        send(test, :definitions_requested)

        Agent.get_and_update(agent, fn
          [response] -> {response, [response]}
          [response | rest] -> {response, rest}
        end)
      end)
    end

    defp failure, do: {:ok, %{status: 503, body: %{}, headers: %{}}}
    defp success, do: {:ok, %{status: 200, body: envelope("beta-ui"), headers: %{}}}

    test "reads retry with a backoff that starts at 5s, doubles, and caps at 60s" do
      name = __MODULE__.RetryBackoff
      stub_with(PostHog.API.Mock, PostHog.API.Stub)
      respond_with(self(), [failure()])
      clock = start_with_clock(name, feature_flags_poll_interval_ms: 0)
      assert_received :definitions_requested

      capture_log(fn ->
        for _ <- 1..20, do: read_flag(name)
        refute_received :definitions_requested

        for {wait, step} <- [{5_000, 1_000}, {10_000, 5_000}, {20_000, 5_000}, {40_000, 10_000}] do
          advance(clock, wait - 1)
          read_flag(name)
          refute_received :definitions_requested

          advance(clock, 1)
          read_flag(name)
          assert_received :definitions_requested

          advance(clock, step)
          read_flag(name)
          refute_received :definitions_requested
          advance(clock, -step)
        end

        for _ <- 1..2 do
          advance(clock, 59_999)
          read_flag(name)
          refute_received :definitions_requested

          advance(clock, 1)
          read_flag(name)
          assert_received :definitions_requested
        end
      end)
    end

    test "reads wait for the quota backoff after a 429 when it is longer than the retry backoff" do
      name = __MODULE__.RetryQuotaBackoff
      stub_with(PostHog.API.Mock, PostHog.API.Stub)
      respond_with(self(), [{:ok, %{status: 429, body: %{}, headers: %{}}}])
      clock = start_with_clock(name, feature_flags_poll_interval_ms: 0)
      assert_received :definitions_requested

      loader = GenServer.whereis(PostHog.Registry.via(name, DefinitionLoader))
      quota_backoff_ms = :sys.get_state(loader).quota_backoff_ms
      assert quota_backoff_ms > 5_000

      capture_log(fn ->
        advance(clock, 5_000)
        read_flag(name)
        refute_received :definitions_requested

        advance(clock, quota_backoff_ms - 5_001)
        read_flag(name)
        refute_received :definitions_requested

        advance(clock, 1)
        read_flag(name)
        assert_received :definitions_requested
      end)
    end

    test "a successful retry evaluates locally and stops read-triggered loads" do
      name = __MODULE__.RetrySuccess
      stub_with(PostHog.API.Mock, PostHog.API.Stub)
      respond_with(self(), [failure(), success()])
      clock = start_with_clock(name, feature_flags_poll_interval_ms: nil)
      assert_received :definitions_requested

      advance(clock, 5_000)
      read_flag(name)
      assert_received :definitions_requested
      assert DefinitionLoader.definitions(name).flags_by_key["beta-ui"]

      advance(clock, 30 * 60_000)
      read_flag(name)
      refute_received :definitions_requested
    end

    test "a manual reload ignores the backoff and its success ends retries" do
      name = __MODULE__.RetryManual
      stub_with(PostHog.API.Mock, PostHog.API.Stub)

      respond_with(self(), [
        failure(),
        success(),
        {:ok, %{status: 401, body: %{}, headers: %{}}}
      ])

      clock = start_with_clock(name, feature_flags_poll_interval_ms: 0)
      assert_received :definitions_requested

      assert :ok = PostHog.FeatureFlags.reload_feature_flags(name)
      assert_received :definitions_requested

      capture_log(fn ->
        assert {:error, _error} = PostHog.FeatureFlags.reload_feature_flags(name)
      end)

      assert_received :definitions_requested
      refute DefinitionLoader.ready?(name)

      advance(clock, 30 * 60_000)
      read_flag(name)
      refute_received :definitions_requested
    end

    test "reads don't message the loader during the backoff or while a retry is in flight" do
      name = __MODULE__.RetryNoMessages
      test = self()
      stub_with(PostHog.API.Mock, PostHog.API.Stub)
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      stub(PostHog.API.Mock, :request, fn :stub_client, :get, "/flags/definitions", _opts ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) > 0 do
          send(test, {:retry_in_flight, self()})
          receive do: (:release -> :ok)
        end

        failure()
      end)

      clock = start_with_clock(name, feature_flags_poll_interval_ms: 0)
      loader = GenServer.whereis(PostHog.Registry.via(name, DefinitionLoader))

      :ok = :sys.suspend(loader)
      for _ <- 1..50, do: read_without_sync(name)
      assert Process.info(loader, :message_queue_len) == {:message_queue_len, 0}
      :ok = :sys.resume(loader)

      advance(clock, 5_000)
      read_without_sync(name)
      assert_receive {:retry_in_flight, request}

      for _ <- 1..200, do: read_without_sync(name)
      assert Process.info(loader, :message_queue_len) == {:message_queue_len, 0}

      capture_log(fn ->
        send(request, :release)
        _state = :sys.get_state(loader)
      end)
    end

    defp read_without_sync(name) do
      {:ok, _snapshot} =
        PostHog.FeatureFlags.evaluate_flags(name, %{
          distinct_id: "user",
          only_evaluate_locally: true
        })
    end

    test "reads never trigger loads while polling is enabled" do
      name = __MODULE__.RetryPollingEnabled
      stub_with(PostHog.API.Mock, PostHog.API.Stub)
      respond_with(self(), [failure()])
      clock = start_with_clock(name, feature_flags_poll_interval_ms: 60_000)
      assert_received :definitions_requested

      advance(clock, 30 * 60_000)
      read_flag(name)
      refute_received :definitions_requested
    end
  end

  describe "PostHog.FeatureFlags.reload_feature_flags/1" do
    test "fetches fresh definitions while polling is disabled and reports a 304 as success" do
      name = __MODULE__.ReloadDisabledPolling
      stub_with(PostHog.API.Mock, PostHog.API.Stub)

      PostHog.API.Mock
      |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
        {:ok, %{status: 200, body: envelope("old"), headers: %{"etag" => ["v1"]}}}
      end)
      |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
        {:ok, %{status: 200, body: envelope("new"), headers: %{"etag" => ["v2"]}}}
      end)
      |> expect(:request, fn :stub_client, :get, "/flags/definitions", opts ->
        assert {"if-none-match", "v2"} in opts[:headers]
        {:ok, %{status: 304, body: nil, headers: %{}}}
      end)

      start_supervised!({PostHog.Supervisor, config(name, feature_flags_poll_interval_ms: 0)})
      assert DefinitionLoader.definitions(name).flags_by_key["old"]

      assert :ok = PostHog.FeatureFlags.reload_feature_flags(name)
      assert DefinitionLoader.definitions(name).flags_by_key["new"]
      refute DefinitionLoader.definitions(name).flags_by_key["old"]

      assert :ok = PostHog.FeatureFlags.reload_feature_flags(name)
      assert DefinitionLoader.definitions(name).flags_by_key["new"]

      loader = GenServer.whereis(PostHog.Registry.via(name, DefinitionLoader))
      assert :sys.get_state(loader).timer_ref == nil
    end

    test "reports a failed refresh and keeps the loaded definitions" do
      name = __MODULE__.ReloadFailure
      stub_with(PostHog.API.Mock, PostHog.API.Stub)

      PostHog.API.Mock
      |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
        {:ok, %{status: 200, body: envelope(), headers: %{}}}
      end)
      |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
        {:ok, %{status: 500, body: %{}, headers: %{}}}
      end)
      |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
        {:ok, %{status: 429, body: %{}, headers: %{}}}
      end)
      |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
        {:ok, %{status: 200, body: "not an envelope", headers: %{}}}
      end)
      |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
        {:ok, %{status: 200, body: envelope(), headers: %{}}}
      end)

      start_supervised!({PostHog.Supervisor, config(name)})
      assert DefinitionLoader.ready?(name)
      loader = GenServer.whereis(PostHog.Registry.via(name, DefinitionLoader))
      %{timer_generation: generation} = :sys.get_state(loader)

      capture_log(fn ->
        for expected <- ["HTTP 500", "HTTP 429", "malformed response"] do
          assert {:error, %PostHog.Error{message: message}} =
                   PostHog.FeatureFlags.reload_feature_flags(name)

          assert message =~ expected
          assert DefinitionLoader.definitions(name).flags_by_key["flag"]
        end
      end)

      assert :ok = PostHog.FeatureFlags.reload_feature_flags(name)

      # Each reload restarts the polling timer.
      state = :sys.get_state(loader)
      assert state.timer_ref != nil
      assert state.timer_generation == generation + 4
    end

    test "reports success when a direct fetch recovers from a cache provider read failure" do
      name = __MODULE__.ReloadProviderFallback
      stub_with(PostHog.API.Mock, PostHog.API.Stub)

      PostHog.API.Mock
      |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
        {:ok, %{status: 500, body: %{}, headers: %{}}}
      end)
      |> expect(:request, fn :stub_client, :get, "/flags/definitions", _opts ->
        {:ok, %{status: 200, body: envelope(), headers: %{}}}
      end)

      capture_log(fn ->
        start_supervised!(
          {PostHog.Supervisor,
           config(name, flag_definition_cache_provider: {FailingReadProvider, nil})}
        )

        refute DefinitionLoader.ready?(name)
        assert :ok = PostHog.FeatureFlags.reload_feature_flags(name)
      end)

      assert DefinitionLoader.definitions(name).flags_by_key["flag"]

      # With definitions loaded, a cache read failure is reported and they are kept.
      capture_log(fn ->
        assert {:error, %PostHog.Error{message: "definition cache provider read failed"}} =
                 PostHog.FeatureFlags.reload_feature_flags(name)
      end)

      assert DefinitionLoader.definitions(name).flags_by_key["flag"]
    end

    test "returns an error without a request when local evaluation is not running" do
      stub_with(PostHog.API.Mock, PostHog.API.Stub)

      for {name, overrides} <- [
            {__MODULE__.ReloadNoSecret, [secret_key: nil]},
            {__MODULE__.ReloadLocalDisabled, [enable_local_evaluation: false]},
            {__MODULE__.ReloadDisabled, [api_key: ""]}
          ] do
        capture_log(fn -> start_supervised!({PostHog.Supervisor, config(name, overrides)}) end)

        assert {:error, %PostHog.Error{message: message}} =
                 PostHog.FeatureFlags.reload_feature_flags(name)

        assert message =~ "requires local evaluation"
      end

      assert {:error, %PostHog.Error{}} =
               PostHog.FeatureFlags.reload_feature_flags(__MODULE__.NeverStarted)
    end

    test "returns an error when the registry is gone between lookups" do
      name = __MODULE__.ReloadRegistryGone
      # A registered process that isn't a Registry makes registry lookups raise ArgumentError.
      start_supervised!(%{
        id: name,
        start: {Agent, :start_link, [fn -> nil end, [name: PostHog.Registry.registry_name(name)]]}
      })

      assert {:error, %PostHog.Error{message: message}} =
               PostHog.FeatureFlags.reload_feature_flags(name)

      assert message =~ "requires local evaluation"
    end
  end

  test "stale timers, late boundary messages, DOWN signals, and stray messages are ignored" do
    stub(PostHog.API.Mock, :client, fn _api_key, _host ->
      %PostHog.API.Client{client: :stub_client, module: PostHog.API.Mock}
    end)

    expect(PostHog.API.Mock, :request, fn :stub_client, :get, "/flags/definitions", _opts ->
      {:ok, %{status: 200, body: envelope(), headers: %{}}}
    end)

    start_supervised!({PostHog.Supervisor, config(__MODULE__.LateMessages)})
    assert DefinitionLoader.ready?(__MODULE__.LateMessages)
    loader = GenServer.whereis(PostHog.Registry.via(__MODULE__.LateMessages, DefinitionLoader))
    state = :sys.get_state(loader)
    send(loader, {:refresh, state.timer_generation - 1})
    send(loader, {:boundary_result, make_ref(), self(), {:ok, :late}})
    send(loader, {:DOWN, make_ref(), :process, self(), :normal})
    send(loader, {:unexpected, :message})
    assert :sys.get_state(loader).definition_generation == state.definition_generation
    assert Process.alive?(loader)
    assert DefinitionLoader.ready?(__MODULE__.LateMessages)
  end

  test "poll timer refreshes and disabled, no-secret, and local-disabled instances start no loader" do
    test = self()
    stub_with(PostHog.API.Mock, PostHog.API.Stub)

    expect(PostHog.API.Mock, :request, 2, fn :stub_client, :get, "/flags/definitions", _opts ->
      send(test, :loaded)
      {:ok, %{status: 200, body: envelope(), headers: %{}}}
    end)

    # Set after validation to bypass the 5s minimum.
    cfg = __MODULE__.Timer |> config() |> Map.put(:feature_flags_poll_interval_ms, 20)
    start_supervised!({PostHog.Supervisor, cfg})

    assert_receive :loaded
    assert_receive :loaded, 200

    for {name, overrides} <- [
          {__MODULE__.NoSecret, [secret_key: nil]},
          {__MODULE__.LocalDisabled, [enable_local_evaluation: false]},
          {__MODULE__.Disabled, [api_key: ""]}
        ] do
      cfg = config(name, overrides)
      start_supervised!({PostHog.Supervisor, cfg})
      assert Process.whereis(PostHog.Registry.registry_name(name))
      assert GenServer.whereis(PostHog.Registry.via(name, DefinitionLoader)) == nil
    end
  end
end
