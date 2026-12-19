defmodule PostHog.FeatureFlags.DefinitionLoader do
  @moduledoc false
  use GenServer

  require Logger

  defmodule Config do
    @moduledoc false
    @enforce_keys [
      :api_client,
      :api_key,
      :secret_key,
      :supervisor_name,
      :feature_flags_poll_interval_ms,
      :flag_definition_request_timeout_ms,
      :flag_definition_cache_provider_timeout_ms,
      :monotonic_ms
    ]
    defstruct @enforce_keys ++ [flag_definition_cache_provider: nil]
  end

  defimpl Inspect, for: Config do
    import Inspect.Algebra

    def inspect(_config, _opts),
      do: concat(["#PostHog.FeatureFlags.DefinitionLoader.Config<redacted>"])
  end

  defmodule NegativeKnowledge do
    @moduledoc false
    use GenServer

    @capacity 1_000

    def child_spec(opts) do
      name = Keyword.fetch!(opts, :supervisor_name)

      %{
        id: __MODULE__,
        start: {__MODULE__, :start_link, [name]}
      }
    end

    def start_link(name), do: GenServer.start_link(__MODULE__, name, name: via(name))

    def reset(name, generation),
      do: GenServer.call(via(name), {:reset, generation}, :infinity)

    def update(name, generation, requested, returned, clean?, started \\ nil),
      do:
        GenServer.call(
          via(name),
          {:update, generation, requested, returned, clean?, started},
          :infinity
        )

    @doc """
    Returns a marker for a probe that is about to start. An update carrying it
    can't retain a key that another response returned after the marker.
    """
    def probe_started(name), do: GenServer.call(via(name), :probe_started, :infinity)

    def known(name, generation, keys) do
      state = cached(name)

      if state.generation == generation do
        keys = MapSet.new(keys)
        {MapSet.intersection(keys, state.keys), MapSet.intersection(keys, state.present)}
      else
        {MapSet.new(), MapSet.new()}
      end
    end

    @impl GenServer
    def init(name) do
      state =
        %{name: name, generation: current_generation(name), instance: make_ref()}
        |> Map.merge(empty_keys())

      {:ok, publish(state)}
    end

    @impl GenServer
    def handle_call({:reset, generation}, _from, state) do
      state = state |> Map.merge(empty_keys()) |> Map.put(:generation, generation)
      {:reply, :ok, publish(state)}
    end

    def handle_call(:probe_started, _from, state) do
      {:reply, {state.generation, state.instance, state.clock}, state}
    end

    def handle_call(
          {:update, generation, requested, returned, clean?, started},
          _from,
          %{generation: generation} = state
        ) do
      requested = Enum.reject(requested, &returned_since?(state, &1, started))

      state =
        state
        |> Map.put(:generation, generation)
        |> update_retained_missing(requested, returned, clean?)
        |> record_returned(returned)
        |> forget_returned(clean_omissions(requested, returned, clean?))
        |> publish()

      {:reply, :ok, state}
    end

    def handle_call(
          {:update, _generation, _requested, _returned, _clean?, _started},
          _from,
          state
        ),
        do: {:reply, :ok, state}

    defp cached(name) do
      registry = PostHog.Registry.registry_name(name)

      case Registry.lookup(registry, __MODULE__) do
        [{_pid, %{generation: _generation} = state}] -> state
        _other -> empty()
      end
    rescue
      ArgumentError -> empty()
    end

    defp current_generation(name) do
      registry = PostHog.Registry.registry_name(name)

      case Registry.lookup(registry, PostHog.FeatureFlags.DefinitionLoader) do
        [{_pid, %{generation: generation}}] -> generation
        _other -> nil
      end
    rescue
      ArgumentError -> nil
    end

    defp empty, do: %{generation: nil, keys: MapSet.new(), present: MapSet.new()}

    defp empty_keys,
      do: %{
        keys: MapSet.new(),
        order: [],
        clock: 0,
        returned_at: %{},
        returned_order: [],
        returned_floor: 0,
        present: MapSet.new()
      }

    # A key returned after this probe started may be a flag the probe's own
    # omission predates. When the bounded history no longer covers the probe's
    # start, the probe's omissions are not trusted.
    defp returned_since?(_state, _key, nil), do: false

    # A restart resets the clock, so a marker from an earlier instance can't be compared.
    defp returned_since?(state, key, {generation, instance, started}) do
      cond do
        generation != state.generation -> true
        instance != state.instance -> true
        state.returned_floor > started -> true
        true -> Map.get(state.returned_at, key, -1) > started
      end
    end

    defp clean_omissions(_requested, _returned, false), do: MapSet.new()

    defp clean_omissions(requested, returned, true),
      do: MapSet.difference(MapSet.new(requested), MapSet.new(returned))

    # A trusted clean omission means the key is no longer confirmed present, even
    # when the bounded missing-key store couldn't retain it. The return history is
    # kept, so older omissions still can't record the key as missing.
    defp forget_returned(state, omitted),
      do: %{state | present: MapSet.difference(state.present, omitted)}

    defp record_returned(state, returned) do
      clock = state.clock + 1
      returned_at = Enum.reduce(returned, state.returned_at, &Map.put(&2, &1, clock))
      returned_set = MapSet.new(returned)
      order = Enum.reject(state.returned_order, &MapSet.member?(returned_set, &1))
      order = order ++ (returned_set |> MapSet.to_list() |> Enum.sort())
      {evicted, order} = Enum.split(order, max(length(order) - @capacity, 0))

      floor =
        evicted
        |> Enum.map(&Map.fetch!(returned_at, &1))
        |> Enum.max(fn -> state.returned_floor end)
        |> max(state.returned_floor)

      present =
        state.present
        |> MapSet.union(returned_set)
        |> MapSet.difference(MapSet.new(evicted))

      %{
        state
        | clock: clock,
          returned_at: Map.drop(returned_at, evicted),
          returned_order: order,
          returned_floor: floor,
          present: present
      }
    end

    # Keys `/flags` returned in this generation are confirmed present until a
    # refresh, eviction from the bounded history, or a clean omission.
    defp publish(state) do
      registry = PostHog.Registry.registry_name(state.name)
      cached = Map.take(state, [:generation, :keys, :present])

      Registry.update_value(registry, __MODULE__, fn _old -> cached end)
      state
    end

    defp update_retained_missing(state, requested, returned, clean?) do
      returned = MapSet.new(returned)

      order = Enum.reject(state.order, &MapSet.member?(returned, &1))
      keys = MapSet.difference(state.keys, returned)

      {order, keys} =
        if clean? do
          omissions =
            requested
            |> MapSet.new()
            |> MapSet.difference(returned)
            |> MapSet.to_list()
            |> Enum.sort()
            |> Enum.take(-@capacity)

          omission_keys = MapSet.new(omissions)
          order = Enum.reject(order, &MapSet.member?(omission_keys, &1)) ++ omissions
          {order, MapSet.union(keys, omission_keys)}
        else
          {order, keys}
        end

      overflow = max(length(order) - @capacity, 0)
      retained_order = Enum.drop(order, overflow)

      %{
        state
        | order: retained_order,
          keys: MapSet.intersection(keys, MapSet.new(retained_order))
      }
    end

    defp via(name), do: PostHog.Registry.via(name, __MODULE__)
  end

  @max_quota_backoff_ms 60_000
  @initial_read_retry_backoff_ms 5_000
  @max_read_retry_backoff_ms 60_000

  @type snapshot :: %{
          flags: [map()],
          flags_by_key: %{String.t() => map()},
          group_type_mapping: map(),
          cohorts: map(),
          property_matching_version: term(),
          minimal_flag_called_events: boolean(),
          definition_reasons: %{String.t() => atom()}
        }

  def child_spec(opts) do
    config = opts |> Keyword.fetch!(:config) |> private_config()
    callers = Keyword.get(opts, :callers, [])

    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [config, callers]},
      shutdown:
        config.flag_definition_request_timeout_ms +
          3 * config.flag_definition_cache_provider_timeout_ms + 1_000
    }
  end

  def start_link(%Config{} = config, callers) do
    GenServer.start_link(__MODULE__, {config, callers}, name: via(config.supervisor_name))
  end

  @spec definitions(PostHog.supervisor_name()) :: snapshot() | nil
  def definitions(name \\ PostHog), do: readable_evaluation_state(name).definitions

  @spec ready?(PostHog.supervisor_name()) :: boolean()
  def ready?(name \\ PostHog), do: not is_nil(definitions(name))

  @spec refresh(PostHog.supervisor_name()) :: :ok
  def refresh(name \\ PostHog), do: GenServer.call(via(name), :refresh, :infinity)

  @doc false
  def monotonic_ms, do: System.monotonic_time(:millisecond)

  @doc false
  def evaluation_state(name, keys) do
    state = readable_evaluation_state(name)
    if read_retry_due_for_reader?(state), do: request_read_retry(name)
    {known_missing, known_present} = NegativeKnowledge.known(name, state.generation, keys)

    %{
      definitions: state.definitions,
      generation: state.generation,
      known_missing: known_missing,
      known_present: known_present
    }
  end

  @doc false
  def update_negative_knowledge(
        name,
        generation,
        requested_keys,
        returned_keys,
        clean?,
        started \\ nil
      ) do
    NegativeKnowledge.update(name, generation, requested_keys, returned_keys, clean?, started)
  end

  @doc false
  def probe_started(name), do: NegativeKnowledge.probe_started(name)

  # Checked against the published state so reads during the backoff, or while a
  # retry is in flight, don't message the loader.
  defp read_retry_due_for_reader?(%{next_read_retry_at: retry_at, monotonic_ms: monotonic_ms})
       when is_integer(retry_at),
       do: monotonic_ms.() >= retry_at

  defp read_retry_due_for_reader?(_state), do: false

  # Non-blocking: the loader rechecks the backoff, so concurrent due reads retry once.
  defp request_read_retry(name) do
    GenServer.cast(via(name), :read_retry)
  catch
    :exit, _reason -> :ok
  end

  defp readable_evaluation_state(name) do
    state = cached_evaluation_state(name)

    if state.initial_load_complete? do
      state
    else
      try do
        GenServer.call(via(name), :cached_evaluation_state, :infinity)
      catch
        :exit, _reason -> state
      end
    end
  end

  defp cached_evaluation_state(name) do
    registry = PostHog.Registry.registry_name(name)

    case Registry.lookup(registry, __MODULE__) do
      [{_pid, %{definitions: _definitions} = state}] ->
        state

      _other ->
        empty_evaluation_state()
    end
  rescue
    ArgumentError -> empty_evaluation_state()
  end

  defp empty_evaluation_state do
    %{
      definitions: nil,
      generation: nil,
      initial_load_complete?: true,
      next_read_retry_at: nil
    }
  end

  defp via(name), do: PostHog.Registry.via(name, __MODULE__)

  @impl GenServer
  def init({%Config{} = config, callers}) do
    Process.flag(:trap_exit, true)
    Process.put(:"$callers", callers)

    state = %{
      definitions: nil,
      definition_generation: {make_ref(), 0},
      etag: nil,
      loaded_at: nil,
      timer_ref: nil,
      timer_generation: 0,
      quota_backoff_ms: nil,
      refresh_result: :ok,
      initial_load_complete?: false,
      loaded_once?: false,
      last_failed_load_at: nil,
      read_retry_backoff_ms: nil,
      # Flag key => {reason, definition} already warned about as never locally resolvable.
      warned_unresolvable_flags: %{},
      config: config
    }

    :ok = NegativeKnowledge.reset(config.supervisor_name, state.definition_generation)

    if polling_disabled?(config) do
      warning(
        "posthog automatic feature flag definition polling is disabled " <>
          "(feature_flags_poll_interval_ms is 0 or nil); definitions load once at startup and " <>
          "refresh only when you call PostHog.FeatureFlags.reload_feature_flags/1"
      )
    end

    {:ok, publish_evaluation_state(state), {:continue, :initial_load}}
  end

  @impl GenServer
  def handle_continue(:initial_load, state) do
    state = state |> refresh_and_schedule() |> Map.put(:initial_load_complete?, true)
    {:noreply, publish_evaluation_state(state)}
  end

  @impl GenServer
  def handle_call(:cached_evaluation_state, _from, state),
    do: {:reply, evaluation_state_from(state), state}

  def handle_call(:definitions, _from, state), do: {:reply, state.definitions, state}
  def handle_call(:ready?, _from, state), do: {:reply, not is_nil(state.definitions), state}
  def handle_call(:refresh, _from, state), do: {:reply, :ok, refresh_and_schedule(state)}

  def handle_call(:reload, _from, state) do
    state = refresh_and_schedule(state)
    {:reply, state.refresh_result, state}
  end

  @impl GenServer
  def handle_cast(:read_retry, state) do
    if read_retry_due?(state),
      do: {:noreply, refresh_and_schedule(state)},
      else: {:noreply, state}
  end

  @impl GenServer
  def handle_info({:refresh, generation}, %{timer_generation: generation} = state),
    do: {:noreply, refresh_and_schedule(state)}

  def handle_info({:refresh, _stale_generation}, state), do: {:noreply, state}
  def handle_info({:boundary_result, _ref, _pid, _result}, state), do: {:noreply, state}
  def handle_info({:DOWN, _monitor, :process, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    cancel_timer(state.timer_ref)

    case state.config.flag_definition_cache_provider do
      {module, provider_state} ->
        case invoke_provider(state, module, :shutdown, [provider_state]) do
          {:ok, :ok} -> :ok
          result -> provider_warning(:shutdown, result)
        end

      nil ->
        :ok
    end
  end

  defp refresh_and_schedule(state) do
    state = %{invalidate_timer(state) | refresh_result: :ok} |> clear_read_retry()

    state =
      try do
        refresh_state(state)
      rescue
        _exception ->
          fail(state, "definition refresh failed unexpectedly; keeping stale definitions")
      catch
        _kind, _reason ->
          fail(state, "definition refresh failed unexpectedly; keeping stale definitions")
      end

    state
    |> track_load_attempt()
    |> schedule_refresh()
    |> publish_evaluation_state()
  end

  # Unpublishes the pending read retry while this load is in flight.
  defp clear_read_retry(%{last_failed_load_at: nil} = state), do: state

  defp clear_read_retry(state),
    do: publish_evaluation_state(%{state | last_failed_load_at: nil})

  defp track_load_attempt(%{definitions: nil, loaded_once?: false} = state) do
    backoff =
      case state.read_retry_backoff_ms do
        nil -> @initial_read_retry_backoff_ms
        backoff -> min(backoff * 2, @max_read_retry_backoff_ms)
      end

    %{
      state
      | last_failed_load_at: state.config.monotonic_ms.(),
        read_retry_backoff_ms: backoff
    }
  end

  defp track_load_attempt(%{definitions: nil} = state), do: state
  defp track_load_attempt(state), do: %{state | loaded_once?: true}

  defp retry_on_read?(state),
    do: polling_disabled?(state.config) and not state.loaded_once?

  defp read_retry_due?(state) do
    case next_read_retry_at(state) do
      nil -> false
      retry_at -> state.config.monotonic_ms.() >= retry_at
    end
  end

  # A 429 sets a quota backoff, so a read retry waits for whichever backoff is longer.
  defp next_read_retry_at(state) do
    if retry_on_read?(state) and is_nil(state.definitions) and
         is_integer(state.last_failed_load_at) do
      state.last_failed_load_at + max(state.read_retry_backoff_ms, state.quota_backoff_ms || 0)
    end
  end

  defguardp polling_disabled(interval) when interval in [0, nil]

  defp polling_disabled?(config), do: polling_disabled(config.feature_flags_poll_interval_ms)

  defp publish_evaluation_state(state) do
    registry = PostHog.Registry.registry_name(state.config.supervisor_name)

    cached = evaluation_state_from(state)

    Registry.update_value(registry, __MODULE__, fn _old -> cached end)
    state
  end

  defp evaluation_state_from(state) do
    %{
      definitions: state.definitions,
      generation: state.definition_generation,
      initial_load_complete?: state.initial_load_complete?,
      next_read_retry_at: next_read_retry_at(state),
      monotonic_ms: state.config.monotonic_ms
    }
  end

  defp invalidate_timer(state) do
    cancel_timer(state.timer_ref)
    %{state | timer_ref: nil, timer_generation: state.timer_generation + 1}
  end

  # Polling disabled: no recurring timer, not even for quota backoff.
  defp schedule_refresh(%{config: %{feature_flags_poll_interval_ms: interval}} = state)
       when polling_disabled(interval),
       do: state

  defp schedule_refresh(state) do
    delay = state.quota_backoff_ms || state.config.feature_flags_poll_interval_ms
    generation = state.timer_generation
    timer_ref = Process.send_after(self(), {:refresh, generation}, delay)
    %{state | timer_ref: timer_ref}
  end

  defp refresh_state(%{config: %{flag_definition_cache_provider: nil}} = state),
    do: fetch_direct(state, false)

  # Cache-only readers must not acquire fetch leadership from the provider.
  defp refresh_state(
         %{
           config: %{secret_key: nil, flag_definition_cache_provider: {module, provider_state}}
         } = state
       ),
       do: read_provider_without_fetch_ownership(state, module, provider_state)

  defp refresh_state(
         %{
           config: %{flag_definition_cache_provider: {module, provider_state}}
         } = state
       ) do
    case invoke_provider(state, module, :should_fetch_flag_definitions, [provider_state]) do
      {:ok, true} ->
        fetch_direct(state, true)

      {:ok, false} ->
        read_provider_without_fetch_ownership(state, module, provider_state)

      other ->
        provider_warning(:should_fetch_flag_definitions, other)
        fetch_direct(state, true)
    end
  end

  defp read_provider_without_fetch_ownership(state, module, provider_state) do
    case invoke_provider(state, module, :get_flag_definitions, [provider_state]) do
      {:ok, nil} ->
        provider_cache_miss(state)

      {:ok, cached} ->
        case normalize_envelope(cached) do
          {:ok, snapshot, _complete} -> install(state, snapshot, nil)
          :error -> provider_read_failure(state, :malformed)
        end

      other ->
        provider_read_failure(state, other)
    end
  end

  defp provider_cache_miss(state) do
    cond do
      recover_with_direct_fetch?(state) ->
        fetch_direct(state, false)

      is_nil(state.definitions) ->
        %{
          state
          | refresh_result: refresh_error("definition cache provider returned no definitions")
        }

      true ->
        state
    end
  end

  defp provider_read_failure(state, reason) do
    provider_warning(:get_flag_definitions, reason)

    if recover_with_direct_fetch?(state) do
      fetch_direct(state, false)
    else
      %{state | refresh_result: refresh_error("definition cache provider read failed")}
    end
  end

  defp recover_with_direct_fetch?(state),
    do: is_nil(state.definitions) and not is_nil(state.config.secret_key)

  defp fetch_direct(%{config: %{secret_key: nil}} = state, _store?) do
    fail(
      state,
      "definition refresh requires a secret_key to fetch from PostHog; keeping stale definitions"
    )
  end

  defp fetch_direct(state, store?) do
    config = state.config

    result =
      invoke_boundary(
        config.flag_definition_request_timeout_ms,
        fn ->
          PostHog.API.flag_definitions(
            config.api_client,
            config.api_key,
            config.secret_key,
            state.etag
          )
        end
      )

    response =
      case result do
        {:ok, api_result} -> api_result
        {:error, boundary_reason} -> {:error, boundary_reason}
      end

    handle_response(state, response, store?)
  end

  defp handle_response(state, {:ok, %{status: 200, body: body} = response}, store?) do
    case normalize_envelope(body) do
      {:ok, snapshot, complete} ->
        state = install(state, snapshot, response_etag(response))
        state = %{state | quota_backoff_ms: nil}
        if store?, do: store_provider(state, complete), else: state

      :error ->
        fail(state, "definition refresh returned a malformed response; keeping stale definitions")
    end
  end

  defp handle_response(state, {:ok, %{status: 304} = response}, _store?) do
    state
    |> Map.put(:etag, response_etag(response) || state.etag)
    |> successful_definition_refresh(state.definitions)
  end

  defp handle_response(state, {:ok, %{status: status}}, _store?) when status in [401, 402, 403] do
    state =
      fail(
        state,
        "definition refresh was rejected with HTTP #{status}; clearing local definitions"
      )

    %{state | definitions: nil, etag: nil, loaded_at: nil, quota_backoff_ms: nil}
  end

  defp handle_response(state, {:ok, %{status: 429}}, _store?) do
    state =
      fail(state, "definition refresh was quota limited with HTTP 429; keeping stale definitions")

    %{state | quota_backoff_ms: next_quota_backoff(state)}
  end

  defp handle_response(state, {:ok, %{status: status}}, _store?) do
    fail(state, "definition refresh failed with HTTP #{status}; keeping stale definitions")
  end

  defp handle_response(state, {:error, :timeout}, _store?) do
    fail(state, "definition refresh timed out; keeping stale definitions")
  end

  defp handle_response(state, {:error, _reason}, _store?) do
    # Do not inspect custom-client failures: request terms may contain authorization headers.
    fail(state, "definition refresh request failed; keeping stale definitions")
  end

  defp handle_response(state, _other, _store?) do
    fail(state, "definition refresh returned an unexpected response; keeping stale definitions")
  end

  defp next_quota_backoff(state) do
    # With polling disabled there is no poll interval, so read retries back off from a 30s baseline.
    baseline =
      case state.config.feature_flags_poll_interval_ms do
        interval when polling_disabled(interval) -> 30_000
        interval -> interval
      end

    current = max(state.quota_backoff_ms || baseline, baseline)
    cap = max(@max_quota_backoff_ms, baseline * 8)
    current |> Kernel.*(2) |> max(baseline) |> min(cap)
  end

  # A 304 keeps the installed definitions, so only an install can change what to warn about.
  defp install(state, snapshot, etag) do
    reasons = PostHog.FeatureFlags.LocalEvaluator.definition_reasons(snapshot)

    state
    |> Map.put(:etag, etag)
    |> successful_definition_refresh(Map.put(snapshot, :definition_reasons, reasons))
    |> warn_unresolvable_flags()
  end

  defp successful_definition_refresh(state, snapshot) do
    generation = next_definition_generation(state.definition_generation)
    :ok = NegativeKnowledge.reset(state.config.supervisor_name, generation)

    %{
      state
      | definitions: snapshot,
        definition_generation: generation,
        loaded_at: DateTime.utc_now(),
        quota_backoff_ms: nil
    }
  end

  defp warn_unresolvable_flags(%{definitions: definitions} = state) do
    # Rebuilt from the current definitions, so deleted, resolvable or client-only flags
    # warn again if they later return to a warning-eligible definition.
    unresolvable =
      definitions.definition_reasons
      |> Enum.reject(fn {key, _reason} ->
        value(definitions.flags_by_key[key], "evaluation_runtime") == "client"
      end)
      |> Map.new(fn {key, reason} ->
        {key, {reason, definitions.flags_by_key[key]}}
      end)

    unresolvable
    |> Enum.reject(fn {key, entry} -> Map.get(state.warned_unresolvable_flags, key) == entry end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.each(fn {key, {reason, _flag}} -> warning(unresolvable_flag_message(key, reason)) end)

    %{state | warned_unresolvable_flags: unresolvable}
  rescue
    # The warning is a diagnostic. It must never stop definitions from loading.
    _exception -> state
  end

  defp unresolvable_flag_message(key, :experience_continuity) do
    "feature flag #{inspect(key)} has experience continuity enabled and can't be evaluated " <>
      "locally (reason: experience_continuity). Evaluating it makes a /flags request, or leaves " <>
      "it unresolved with only_evaluate_locally: true. To evaluate it locally, disable " <>
      "experience continuity on the flag in PostHog."
  end

  defp unresolvable_flag_message(key, reason) do
    "feature flag #{inspect(key)} uses something local evaluation doesn't support, such as a " <>
      "static cohort, an unknown operator, a malformed value, or a missing or circular flag " <>
      "dependency (reason: #{reason}). Evaluating it makes a /flags request when evaluation " <>
      "reaches that part, or leaves it unresolved with only_evaluate_locally: true. To evaluate " <>
      "it locally, change the flag in PostHog or upgrade posthog."
  end

  defp next_definition_generation({incarnation, revision}),
    do: {incarnation, revision + 1}

  defp store_provider(
         %{config: %{flag_definition_cache_provider: {module, provider_state}}} = state,
         complete
       ) do
    case invoke_provider(state, module, :on_flag_definitions_received, [provider_state, complete]) do
      {:ok, :ok} ->
        state

      other ->
        provider_warning(:on_flag_definitions_received, other)
        state
    end
  end

  defp normalize_envelope(body) when is_map(body) do
    flags = value(body, "flags")
    mapping = value(body, "group_type_mapping")
    cohorts = value(body, "cohorts")

    if is_list(flags) and is_map(mapping) and is_map(cohorts) do
      minimal = value(body, "minimal_flag_called_events") == true
      property_matching_version = value(body, "property_matching_version")

      snapshot = %{
        flags: flags,
        flags_by_key:
          Map.new(Enum.filter(flags, &(is_map(&1) and is_binary(value(&1, "key")))), fn flag ->
            {value(flag, "key"), flag}
          end),
        group_type_mapping: mapping,
        cohorts: cohorts,
        property_matching_version: property_matching_version,
        minimal_flag_called_events: minimal
      }

      complete = %{
        "flags" => flags,
        "group_type_mapping" => mapping,
        "cohorts" => cohorts,
        "property_matching_version" => property_matching_version,
        "minimal_flag_called_events" => minimal
      }

      {:ok, snapshot, complete}
    else
      :error
    end
  end

  defp normalize_envelope(_body), do: :error

  defp value(map, "flags"), do: Map.get(map, "flags", Map.get(map, :flags))

  defp value(map, "group_type_mapping"),
    do: Map.get(map, "group_type_mapping", Map.get(map, :group_type_mapping))

  defp value(map, "cohorts"), do: Map.get(map, "cohorts", Map.get(map, :cohorts))

  defp value(map, "minimal_flag_called_events"),
    do: Map.get(map, "minimal_flag_called_events", Map.get(map, :minimal_flag_called_events))

  defp value(map, "property_matching_version"),
    do: Map.get(map, "property_matching_version", Map.get(map, :property_matching_version, 1))

  defp value(map, "key"), do: Map.get(map, "key", Map.get(map, :key))

  defp value(map, "evaluation_runtime"),
    do: Map.get(map, "evaluation_runtime", Map.get(map, :evaluation_runtime))

  defp response_etag(%{headers: headers}), do: header_value(headers, "etag")
  defp response_etag(_response), do: nil

  defp header_value(headers, key) when is_map(headers) do
    Enum.find_value(headers, fn {name, header} ->
      if String.downcase(to_string(name)) == key, do: first_header(header)
    end)
  end

  defp header_value(headers, key) when is_list(headers) do
    Enum.find_value(headers, fn
      {name, header} -> if String.downcase(to_string(name)) == key, do: first_header(header)
      _ -> nil
    end)
  end

  defp header_value(_headers, _key), do: nil
  defp first_header([header | _]), do: header
  defp first_header(header) when is_binary(header), do: header
  defp first_header(_header), do: nil

  defp invoke_provider(state, module, callback, args) do
    invoke_boundary(
      state.config.flag_definition_cache_provider_timeout_ms,
      fn -> apply(module, callback, args) end
    )
  end

  defp invoke_boundary(timeout, callback) do
    parent = self()
    callers = Process.get(:"$callers", [])
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        result = safely_invoke(callback)
        send(parent, {:boundary_result, ref, self(), result})
      end)

    receive do
      {:boundary_result, ^ref, ^pid, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, boundary_error(reason)}
    after
      timeout ->
        Process.exit(pid, :kill)
        await_down(monitor, pid)
        drain_boundary_result(ref, pid)
        {:error, :timeout}
    end
  end

  defp safely_invoke(callback) do
    {:ok, callback.()}
  rescue
    _exception -> {:error, :exception}
  catch
    :exit, reason -> {:error, boundary_error(reason)}
    _kind, _reason -> {:error, :throw}
  end

  defp boundary_error(:normal), do: :normal
  defp boundary_error(:killed), do: :timeout
  defp boundary_error(_reason), do: :exit

  defp await_down(monitor, pid) do
    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    after
      100 -> Process.demonitor(monitor, [:flush])
    end
  end

  defp drain_boundary_result(ref, pid) do
    receive do
      {:boundary_result, ^ref, ^pid, _result} -> :ok
    after
      0 -> :ok
    end
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  defp provider_warning(callback, result) do
    reason =
      case result do
        {:error, reason} -> reason
        {:ok, unexpected} -> {:unexpected_return, unexpected}
        other -> other
      end

    warning("definition cache provider #{callback} failed (#{provider_reason(reason)})")
  end

  defp provider_reason(:timeout), do: "timeout"
  defp provider_reason(:exception), do: "exception"
  defp provider_reason(:exit), do: "exit"
  defp provider_reason(:throw), do: "throw"
  defp provider_reason(:malformed), do: "malformed data"
  defp provider_reason({:unexpected_return, _value}), do: "unexpected return"
  defp provider_reason(_reason), do: "error"

  defp private_config(config) do
    struct!(Config, %{
      api_client: config.api_client,
      api_key: config.api_key,
      secret_key: config.secret_key,
      supervisor_name: config.supervisor_name,
      feature_flags_poll_interval_ms: config.feature_flags_poll_interval_ms,
      flag_definition_request_timeout_ms: config.flag_definition_request_timeout_ms,
      flag_definition_cache_provider_timeout_ms: config.flag_definition_cache_provider_timeout_ms,
      flag_definition_cache_provider: config.flag_definition_cache_provider,
      monotonic_ms: Map.get(config, :flag_definition_monotonic_ms, &monotonic_ms/0)
    })
  end

  defp fail(state, message) do
    warning(message)
    %{state | refresh_result: refresh_error(message)}
  end

  defp refresh_error(message), do: {:error, %PostHog.Error{message: message}}

  defp warning(message), do: Logger.warning(message, posthog_skip_capture: true)
end
