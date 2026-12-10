defmodule PostHog.API.Client do
  @moduledoc """
  Behaviour and the default implementation of a PostHog API client. Uses `Req`.

  The default client sends request bodies gzip-compressed and retries on transient
  failures. If you need different behaviour — for example, to disable compression,
  add custom headers, attach telemetry, or use a different HTTP library — you can
  implement this behaviour in your own module and configure it via `api_client_module`.

  ## Using the default client directly

      > client = PostHog.API.Client.client("phc_abcdedfgh", "https://us.i.posthog.com")
      %PostHog.API.Client{
        client: %Req.Request{...},
        module: PostHog.API.Client
      }

      > client.module.request(client.client, :post, "/flags", json: %{distinct_id: "user123"}, params: %{v: 2, config: true})
      {:ok, %Req.Response{status: 200, body: %{...}}}

  ## Writing a custom client

  Implement the `client/2` and `request/4` callbacks, then set the config:

      config :posthog, api_client_module: MyApp.PostHogClient

  ### Wrapping the default client

  The easiest approach is to delegate to the default client and override only what
  you need. For example, to disable gzip compression:

      defmodule MyApp.PostHogClient do
        @behaviour PostHog.API.Client

        @impl true
        def client(api_key, api_host) do
          default = PostHog.API.Client.client(api_key, api_host)
          # Remove the compress_body step added by the default client
          custom = Req.merge(default.client, compress_body: false)
          %{default | client: custom}
        end

        @impl true
        defdelegate request(client, method, url, opts), to: PostHog.API.Client
      end

  ### Adding custom request headers

      defmodule MyApp.PostHogClient do
        @behaviour PostHog.API.Client

        @impl true
        def client(api_key, api_host) do
          default = PostHog.API.Client.client(api_key, api_host)
          custom = Req.merge(default.client, headers: [{"x-custom-header", "value"}])
          %{default | client: custom}
        end

        @impl true
        defdelegate request(client, method, url, opts), to: PostHog.API.Client
      end

  ### Preferring post-quantum TLS key exchange

  On OTP 28.3 to 28.x, Erlang's `:ssl` offers the post-quantum hybrid `x25519mlkem768` after
  the classical groups, so servers normally pick a classical one. To prefer it for PostHog's
  requests only, put it first in the default client's TLS groups. Email attachment uploads use
  the same groups. It needs OTP built against OpenSSL 3.5 or later. OTP 29 or later prefers it
  by default.

      defmodule MyApp.PostHogClient do
        @behaviour PostHog.API.Client

        @impl true
        def client(api_key, api_host) do
          default = PostHog.API.Client.client(api_key, api_host)

          custom =
            Req.merge(default.client,
              connect_options: [
                transport_opts: [supported_groups: [:x25519mlkem768, :x25519, :secp256r1]]
              ]
            )

          %{default | client: custom}
        end

        @impl true
        defdelegate request(client, method, url, opts), to: PostHog.API.Client
      end

  Setting the groups in `config :req, default_options: [connect_options: ...]` also works, but it
  changes TLS for every Req request in your app, and Req then raises
  `cannot set both :finch and :connect_options` for any request that passes `finch:`.

  ### Using a different HTTP library

  You can skip `Req` entirely and use any HTTP client. The `client` term you return
  is opaque — it's passed back to your `request/4` callback as-is.

  NOTE: The code below is not guaranteed to be correct or complete — it's just illustrative of the general approach.

      defmodule MyApp.FinchPostHogClient do
        @behaviour PostHog.API.Client

        @impl true
        def client(api_key, api_host) do
          %PostHog.API.Client{
            client: %{api_key: api_key, api_host: api_host},
            module: __MODULE__
          }
        end

        @impl true
        def request(client, method, url, opts) do
          body = opts[:json] |> Map.put_new(:api_key, client.api_key) |> Jason.encode!()

          Finch.build(method, client.api_host <> url, [{"content-type", "application/json"}], body)
          |> Finch.request(MyApp.Finch)
          |> case do
            {:ok, %Finch.Response{status: status, body: body}} ->
              {:ok, %{status: status, body: Jason.decode!(body)}}

            {:error, exception} ->
              {:error, exception}
          end
        end
      end
  """
  @behaviour __MODULE__

  defstruct [:client, :module, feature_flags_request_max_retries: 1]

  @typedoc """
  Wrapper returned by `c:client/2` and stored in `t:PostHog.Config.config/0`.

  - `:client` - opaque client state passed back to `c:request/4`.
  - `:module` - module implementing this behaviour.
  """
  @type t() :: %__MODULE__{
          client: client(),
          module: atom(),
          feature_flags_request_max_retries: non_neg_integer()
        }

  @typedoc """
  Arbitrary term that is passed as the first argument to the `c:request/4` callback.

  For the default client, this is a `t:Req.Request.t/0` struct.
  """
  @type client() :: any()

  @typedoc """
  Response tuple returned by `c:request/4`.

  Successful responses must expose at least a numeric `:status` and decoded
  `:body`; they may also expose response `:headers`. Errors should return the
  exception or error struct from the HTTP client.
  """
  @type response() :: {:ok, %{status: non_neg_integer(), body: any()}} | {:error, Exception.t()}

  @doc """
  Creates a struct that encapsulates all information required for making requests to PostHog's public endpoints.
  """
  @callback client(api_key :: String.t(), cloud :: String.t()) :: t()

  @doc """
  Sends an API request.

  Things such as the API token are expected to be baked into the `client` argument.
  """
  @callback request(client :: client(), method :: atom(), url :: String.t(), opts :: keyword()) ::
              response()

  # PostHog uses the User-Agent to identify the SDK and classify it as
  # server-side; without it, flags gated to the server runtime are omitted
  # from /flags responses.
  @user_agent PostHog.Lib.user_agent()
  @flags_retry_http_statuses [502, 504]

  @doc """
  The User-Agent header value sent with every API request.
  """
  def user_agent, do: @user_agent

  @doc false
  def retry_flags_request?(_request, %Req.Response{status: status})
      when status in @flags_retry_http_statuses,
      do: true

  def retry_flags_request?(_request, %Req.Response{}), do: false

  def retry_flags_request?(_request, %Req.TransportError{}), do: true

  def retry_flags_request?(_request, %Req.HTTPError{}), do: false

  def retry_flags_request?(_request, _exception), do: false

  @doc false
  def flags_retry_delay(retry_count), do: trunc(300 * :math.pow(2, retry_count))

  @impl __MODULE__
  def client(api_key, api_host) do
    # No TLS options on purpose, so Erlang's :ssl picks the key exchange group. OTP 29+ built
    # against OpenSSL 3.5+ prefers the post-quantum hybrid x25519mlkem768, which PostHog's hosts
    # accept. OTP 28.3+ offers it last; the moduledoc shows how to prefer it for PostHog only.
    # Pinning supported_groups here would cap users at whatever this SDK knew about.
    client =
      Req.new(
        base_url: api_host,
        retry: :transient,
        compress_body: true,
        # OTP 28+ decodes zstd responses with a vendored zstd 1.5.7, which has known decoder bugs.
        # Pinned here so an app-wide `Req.default_options(compressed: true)` can't ask PostHog for
        # zstd. TODO(next major): require an OTP that vendors zstd 1.6.0+ and drop this so
        # PostHog responses can be compressed.
        compressed: false,
        headers: [{"user-agent", @user_agent}]
      )
      |> Req.Request.put_private(:api_key, api_key)

    %__MODULE__{client: client, module: __MODULE__}
  end

  @impl __MODULE__
  def request(client, method, url, opts) do
    client
    |> Req.merge(
      method: method,
      url: url
    )
    |> Req.merge(opts)
    |> then(fn req ->
      req
      |> Req.Request.fetch_option(:json)
      |> case do
        {:ok, json} ->
          api_key = Req.Request.get_private(req, :api_key)
          Req.merge(req, json: Map.put_new(json, :api_key, api_key))

        :error ->
          req
      end
    end)
    |> request_with_compression_fallback()
  end

  defp request_with_compression_fallback(req) do
    req
    |> with_compression_fallback_step()
    |> Req.request()
  end

  defp with_compression_fallback_step(req) do
    %{
      req
      | request_steps:
          Keyword.replace(req.request_steps, :compress_body, &compress_body_with_fallback/1)
    }
  end

  defp compress_body_with_fallback(req) do
    req =
      if req.options[:compress_body] do
        # Req re-encodes the body on retries but keeps headers from the prior attempt.
        Req.Request.delete_header(req, "content-encoding")
      else
        req
      end

    Req.Steps.compress_body(req)
  rescue
    _exception ->
      req
      |> Req.Request.delete_header("content-encoding")
      |> Req.merge(compress_body: false)
  end
end
