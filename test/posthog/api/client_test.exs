defmodule PostHog.API.ClientTest do
  use ExUnit.Case, async: true

  alias PostHog.API.Client
  alias PostHog.API.FunAdapter

  test "client/2 sets the posthog-elixir User-Agent" do
    %Client{client: req} = Client.client("phc_test", "https://us.i.posthog.com")

    version = Application.spec(:posthog, :vsn) |> to_string()
    expected = "posthog-elixir/#{version}"
    assert Client.user_agent() == expected
    assert req.headers["user-agent"] == [expected]
  end

  for {case_name, response_or_exception, expected} <- [
        {"transport timeout", %Req.TransportError{reason: :timeout}, true},
        {"transport closed", %Req.TransportError{reason: :closed}, true},
        {"contract http status 502", %Req.Response{status: 502}, true},
        {"contract http status 504", %Req.Response{status: 504}, true},
        {"http error", %Req.HTTPError{reason: :closed}, false},
        {"http status 408", %Req.Response{status: 408}, false},
        {"http status 429", %Req.Response{status: 429}, false},
        {"http status 500", %Req.Response{status: 500}, false},
        {"http status 503", %Req.Response{status: 503}, false}
      ] do
    test "flags retry policy handles #{case_name}" do
      assert Client.retry_flags_request?(
               %Req.Request{},
               unquote(Macro.escape(response_or_exception))
             ) == unquote(expected)
    end
  end

  for {retry_count, expected_delay} <- [{0, 300}, {1, 600}, {2, 1200}] do
    test "flags retry delay for retry count #{retry_count}" do
      assert Client.flags_retry_delay(unquote(retry_count)) == unquote(expected_delay)
    end
  end

  test "request fallback continues uncompressed when compression step raises" do
    parent = self()

    req =
      Req.new(
        body: [123_456],
        compress_body: true
      )
      |> FunAdapter.put(fn req ->
        send(
          parent,
          {:request, Req.Request.fetch_option(req, :compress_body),
           Req.Request.get_header(req, "content-encoding"), req.body}
        )

        {req, Req.Response.new(status: 200, body: %{})}
      end)

    assert {:ok, %{status: 200}} = Client.request(req, :post, "/", [])
    assert_received {:request, {:ok, false}, [], [123_456]}
  end

  test "request retries keep the compressed body reusable" do
    parent = self()
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    req =
      Req.new(
        base_url: "https://example.com",
        retry: :transient,
        retry_delay: fn _ -> 0 end,
        max_retries: 2,
        compress_body: true
      )
      |> FunAdapter.put(fn req ->
        attempt = Agent.get_and_update(calls, fn calls -> {calls + 1, calls + 1} end)
        send(parent, {:request, Req.Request.get_header(req, "content-encoding"), req.body})
        {req, Req.Response.new(status: if(attempt <= 2, do: 503, else: 200), body: %{})}
      end)

    assert {:ok, %{status: 200}} = Client.request(req, :post, "/", json: %{event: "test"})
    assert_received {:request, ["gzip"], first_body}
    assert_received {:request, ["gzip"], second_body}
    assert_received {:request, ["gzip"], third_body}

    assert first_body |> :zlib.gunzip() |> Jason.decode!() == %{
             "event" => "test",
             "api_key" => nil
           }

    assert Agent.get(calls, & &1) == 3
    assert :zlib.gunzip(first_body) == :zlib.gunzip(second_body)
    assert :zlib.gunzip(second_body) == :zlib.gunzip(third_body)
  end

  test "request fallback does not catch adapter exceptions" do
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    req =
      Req.new(
        body: "ok",
        compress_body: true
      )
      |> FunAdapter.put(fn _req ->
        Agent.update(calls, &(&1 + 1))
        raise RuntimeError, "request failed"
      end)

    assert_raise RuntimeError, "request failed", fn ->
      Client.request(req, :post, "/", [])
    end

    assert Agent.get(calls, & &1) == 1
  end

  test "request fallback preserves normal compression" do
    parent = self()

    req =
      Req.new(
        body: "hello",
        compress_body: true
      )
      |> FunAdapter.put(fn req ->
        send(parent, {:request, Req.Request.get_header(req, "content-encoding"), req.body})
        {req, Req.Response.new(status: 200, body: %{})}
      end)

    assert {:ok, %{status: 200}} = Client.request(req, :post, "/", [])
    assert_received {:request, ["gzip"], gzipped_body}
    assert :zlib.gunzip(gzipped_body) == "hello"
  end

  describe "remote_config_payload/4" do
    setup do
      %Client{client: req} = Client.client("phc_test", "https://us.i.posthog.com")
      secret = PostHog.Config.Secret.new("phs_x")
      {:ok, req: req, secret: secret}
    end

    test "keeps the encoded path and does not retry", %{req: req, secret: secret} do
      parent = self()

      req =
        Req.merge(req,
          retry_delay: fn _ -> 0 end
        )
        |> FunAdapter.put(fn req ->
          send(parent, {:url, req.url})
          {req, Req.Response.new(status: 503, body: %{})}
        end)

      assert {:ok, %Req.Response{status: 503}, :raw} =
               PostHog.API.remote_config_payload(
                 %Client{client: req, module: Client},
                 "phc_test",
                 secret,
                 "a/b"
               )

      assert_received {:url, url}
      refute_received {:url, _}
      assert url.path == "/api/projects/@current/feature_flags/a%2Fb/remote_config"
      assert url.query == "token=phc_test"
    end

    test "returns the raw body of a JSON response", %{req: req, secret: secret} do
      req =
        FunAdapter.put(req, fn req ->
          {req,
           Req.Response.new(
             status: 200,
             headers: [{"content-type", "application/json"}],
             body: ~s("x")
           )}
        end)

      assert {:ok, %Req.Response{status: 200, body: ~s("x")}, :raw} =
               PostHog.API.remote_config_payload(
                 %Client{client: req, module: Client},
                 "phc_test",
                 secret,
                 "flag"
               )
    end
  end
end

defmodule PostHog.API.ClientReqDefaultsTest do
  # Req.default_options is app-wide, so this runs alone, after the async tests.
  use ExUnit.Case, async: false

  alias PostHog.API.Client
  alias PostHog.API.FunAdapter

  setup do
    previous = Application.fetch_env(:req, :default_options)
    Application.put_env(:req, :default_options, compressed: true)

    on_exit(fn ->
      case previous do
        {:ok, options} -> Application.put_env(:req, :default_options, options)
        :error -> Application.delete_env(:req, :default_options)
      end
    end)
  end

  test "an app-wide compressed: true doesn't make PostHog requests ask for or decode compressed responses" do
    parent = self()
    gzipped = :zlib.gzip(~s({"ok":true}))

    %Client{client: req} = Client.client("phc_test", "https://us.i.posthog.com")

    req =
      FunAdapter.put(req, fn req ->
        send(parent, {:accept_encoding, Req.Request.get_header(req, "accept-encoding")})

        response =
          Req.Response.new(status: 200, body: gzipped)
          |> Req.Response.put_header("content-encoding", "gzip")

        {req, response}
      end)

    assert {:ok, %{status: 200, body: ^gzipped}} = Client.request(req, :post, "/flags", json: %{})
    assert_received {:accept_encoding, []}
  end
end
