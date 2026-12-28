defmodule SdkComplianceAdapter.Router do
  @moduledoc """
  HTTP router for the SDK compliance adapter.

  Implements the standard adapter interface defined by the PostHog SDK Test Harness.
  """
  use Plug.Router
  use Plug.ErrorHandler

  require Logger

  # Capture SDK version at compile time since Mix isn't available at runtime
  @sdk_version Application.spec(:posthog, :vsn) |> to_string()
  @adapter_version Application.spec(:sdk_compliance_adapter, :vsn) |> to_string()

  plug(Plug.Logger)
  plug(:match)

  plug(Plug.Parsers,
    parsers: [:json],
    json_decoder: JSON,
    pass: ["*/*"]
  )

  plug(:dispatch)

  @impl Plug.ErrorHandler
  def handle_errors(conn, %{kind: _kind, reason: reason, stack: stack}) do
    Logger.error(
      "Error in #{conn.method} #{conn.request_path}: #{inspect(reason)}\n#{Exception.format_stacktrace(stack)}"
    )

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(500, JSON.encode!(%{success: false, error: inspect(reason)}))
  end

  # GET /health - Health check endpoint
  get "/health" do
    response = %{
      sdk_name: "posthog-elixir",
      sdk_version: @sdk_version,
      adapter_version: @adapter_version,
      capabilities: ["capture_v0", "encoding_gzip", "flags_response_v4", "feature_flag_payloads"]
    }

    json_response(conn, 200, response)
  end

  # POST /init - Initialize SDK with configuration
  post "/init" do
    params = conn.body_params

    # Stop existing PostHog supervisor if running
    stop_posthog()

    # Reset state
    SdkComplianceAdapter.State.reset()

    # Build configuration
    config = build_config(params)
    SdkComplianceAdapter.State.set_config(config)

    # Start PostHog with the new configuration
    {:ok, _pid} = start_posthog(config)
    json_response(conn, 200, %{success: true})
  end

  # POST /capture - Capture a single event
  post "/capture" do
    params = conn.body_params

    distinct_id = params["distinct_id"]
    event = params["event"]
    properties = params["properties"] || %{}

    if is_nil(distinct_id) or is_nil(event) do
      json_response(conn, 400, %{success: false, error: "Missing distinct_id or event"})
    else
      # Use the SDK's public API as-is
      Process.put({__MODULE__, :timestamp_override}, params["timestamp"])

      try do
        PostHog.bare_capture(SdkComplianceAdapter.PostHog, event, distinct_id, properties)
      after
        Process.delete({__MODULE__, :timestamp_override})
      end

      # Track captured event
      SdkComplianceAdapter.State.increment_events_captured()

      # The SDK doesn't return UUID, so we return a placeholder
      # The test harness will check the actual UUID in the batch request
      json_response(conn, 200, %{success: true})
    end
  end

  # POST /flush - Flush pending events
  post "/flush" do
    # Get the configured interval
    config = SdkComplianceAdapter.State.get_config()
    interval_ms = config[:max_batch_time_ms] || 100

    # Wait for events to be sent (interval + buffer)
    wait_time = interval_ms + 500
    Process.sleep(wait_time)

    state = SdkComplianceAdapter.State.get()

    json_response(conn, 200, %{
      success: true,
      events_flushed: state.total_events_sent
    })
  end

  # GET /state - Get internal SDK state
  get "/state" do
    state = SdkComplianceAdapter.State.get()

    response = %{
      pending_events: state.pending_events,
      total_events_captured: state.total_events_captured,
      total_events_sent: state.total_events_sent,
      total_retries: state.total_retries,
      last_error: state.last_error,
      requests_made: state.requests_made
    }

    json_response(conn, 200, response)
  end

  # POST /get_feature_flag - Evaluate a feature flag
  post "/get_feature_flag" do
    read_flag(conn, &PostHog.FeatureFlags.Evaluations.get_flag/2)
  end

  # POST /get_feature_flag_payload - Read a feature flag's payload
  post "/get_feature_flag_payload" do
    read_flag(conn, &PostHog.FeatureFlags.Evaluations.get_flag_payload/2)
  end

  # POST /reset - Reset SDK state
  post "/reset" do
    stop_posthog()
    SdkComplianceAdapter.State.reset()
    json_response(conn, 200, %{success: true})
  end

  match _ do
    json_response(conn, 404, %{error: "Not found"})
  end

  # Helper functions

  defp json_response(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(data))
  end

  defp read_flag(conn, read) do
    params = conn.body_params

    key = params["key"]
    distinct_id = params["distinct_id"]

    cond do
      is_nil(key) ->
        json_response(conn, 400, %{success: false, error: "Missing key"})

      is_nil(distinct_id) ->
        json_response(conn, 400, %{success: false, error: "Missing distinct_id"})

      true ->
        options =
          Enum.reduce(
            [:person_properties, :groups, :group_properties, :disable_geoip],
            %{distinct_id: distinct_id, flag_keys: [key]},
            fn option, options ->
              case Map.fetch(params, Atom.to_string(option)) do
                {:ok, value} -> Map.put(options, option, value)
                :error -> options
              end
            end
          )

        # This instance has no local definitions configured, so each evaluation
        # uses the SDK's remote path, including when force_remote is false.
        case PostHog.FeatureFlags.evaluate_flags(SdkComplianceAdapter.PostHog, options) do
          {:ok, evaluations} ->
            value = read.(evaluations, key)

            config = SdkComplianceAdapter.State.get_config()
            interval_ms = config[:max_batch_time_ms] || 100
            Process.sleep(interval_ms + 500)

            json_response(conn, 200, %{success: true, value: value})

          {:error, reason} ->
            json_response(conn, 200, %{success: false, error: inspect(reason)})
        end
    end
  end

  # before_send runs synchronously in the capturing process. Pass the raw
  # override through that public hook; timestamp normalization stays SDK-owned.
  @doc false
  def timestamp_override(event) do
    case Process.get({__MODULE__, :timestamp_override}) do
      nil -> event
      timestamp -> Map.put(event, :timestamp, timestamp)
    end
  end

  defp build_config(params) do
    api_key = params["api_key"]
    host = params["host"]

    # Default values optimized for testing
    flush_at = params["flush_at"] || 1
    flush_interval_ms = params["flush_interval_ms"] || 100

    %{
      api_key: api_key,
      api_host: host,
      api_client_module: SdkComplianceAdapter.TrackedClient,
      supervisor_name: SdkComplianceAdapter.PostHog,
      max_batch_events: flush_at,
      max_batch_time_ms: flush_interval_ms,
      # Use a single sender for predictable testing
      sender_pool_size: 1
    }
  end

  defp start_posthog(config) do
    # Extract extra config that's not part of the validation schema
    extra_config = Map.take(config, [:max_batch_events, :max_batch_time_ms, :sender_pool_size])

    # Build the base config for validation
    base_config = [
      api_key: config.api_key,
      api_host: config.api_host,
      api_client_module: config.api_client_module,
      supervisor_name: config.supervisor_name,
      before_send: &__MODULE__.timestamp_override/1
    ]

    # Validate and start PostHog supervisor
    case PostHog.Config.validate(base_config) do
      {:ok, validated_config} ->
        # Merge extra config after validation
        final_config = Map.merge(validated_config, extra_config)
        child_spec = {PostHog.Supervisor, final_config}
        DynamicSupervisor.start_child(SdkComplianceAdapter.DynamicSupervisor, child_spec)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp stop_posthog do
    case Process.whereis(SdkComplianceAdapter.PostHog) do
      nil ->
        :ok

      pid ->
        # terminate_child can return :ok or {:error, :not_found}
        # We don't care about the result - just try to stop it
        _ = DynamicSupervisor.terminate_child(SdkComplianceAdapter.DynamicSupervisor, pid)
        :ok
    end
  end
end
