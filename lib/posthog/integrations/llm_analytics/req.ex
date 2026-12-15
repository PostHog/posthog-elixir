defmodule PostHog.Integrations.LLMAnalytics.Req do
  @moduledoc since: "2.2.0"
  @moduledoc """
  Req plugin that automatically captures
  [`$ai_generation`](https://posthog.com/docs/llm-analytics/manual-capture?tab=Generation)
  events for LLMs.

  It tries to extract as much information as possible from both requests and
  responses. Currently, it works best with the following APIs:
  * OpenAI (Responses)
  * OpenAI (Chat Completions)
  * Anthropic (Create Message)
  * Gemini (generateContent)

  ## Usage

  Just add it to your `Req` client before making a call:

  ```
  Req.new()
  |> PostHog.Integrations.LLMAnalytics.Req.attach()
  |> Req.post!(url: "https://api.openai.com/v1/responses", json: %{model: "gpt-5-mini", input: "Who are you?"})
  ```

  Optionally, start a new span beforehand to add additional properties to the event:

  ```
  PostHog.LLMAnalytics.start_span(%{"$ai_span_name": "OpenAI Request"})
  Req.post!(client, url: "https://api.openai.com/v1/responses", json: ...)
  ```

  ## Integrating with InstructorLite

  InstructorLite built-in adapters allow customizing the HTTP client using the
  [`http_client`
  option](https://hexdocs.pm/instructor_lite/InstructorLite.Adapters.OpenAI.html#send_request/2).
  Define a wrapper module like this:

  ```
  defmodule ReqWithLLMAnalytics do
    def post(url, opts) do
      Req.new(url: url)
      |> PostHog.Integrations.LLMAnalytics.Req.attach()
      |> Req.post(opts)
    end
  end
  ```

  Then pass this module as the `http_client` option in `adapter_context`.
  Optionally, start a span beforehand!

  ```
  PostHog.LLMAnalytics.start_span(%{"$ai_span_name": "LLM Call"})

  InstructorLite.instruct(%{
      input: [%{role: "user", content: "John is 25yo"}],
      model: "gpt-4o-mini"
    },
    response_model: %{name: :string, age: :integer},
    adapter: InstructorLite.Adapters.OpenAI,
    adapter_context: [
      api_key: "my-secret-key",
      http_client: ReqWithLLMAnalytics
    ]
  )
  {:ok, %{name: "John", age: 25}}
  ```
  """
  @start_at_key :posthog_llm_analytics_start_at
  @properties_key :posthog_llm_analytics_properties

  alias PostHog.LLMAnalytics

  @doc """
  Attaches the LLM Analytics plugin to a `Req.Request` struct.

  ## Parameters

  - `request` - the `Req.Request` to instrument.
  - `options` - plugin options merged into the request.

  ## Options

  - `:posthog_supervisor` - PostHog supervisor name to capture through. Use this
    if you run a [custom PostHog instance](https://posthog.com/docs/libraries/elixir#advanced-configuration).

  ## Returns

  Returns the updated `Req.Request` with request, response, and error steps
  installed.

  ## Examples

      iex> Req.new() |> PostHog.Integrations.LLMAnalytics.Req.attach()
      iex> Req.new() |> PostHog.Integrations.LLMAnalytics.Req.attach(posthog_supervisor: MyPostHog)
  """
  @spec attach(Req.Request.t(), keyword()) :: Req.Request.t()
  def attach(%Req.Request{} = request, options \\ []) do
    request
    |> Req.Request.register_options([:posthog_supervisor])
    |> Req.Request.merge_options(options)
    |> Req.Request.append_request_steps(
      posthog_llm_analytics_request_properties: &put_request_properties/1,
      posthog_llm_analytics_latency_start: &put_start_time/1
    )
    |> Req.Request.prepend_response_steps(posthog_llm_analytics_latency_stop: &put_latency/1)
    |> Req.Request.prepend_error_steps(
      posthog_llm_analytics_latency_stop: &put_latency/1,
      posthog_llm_analytics_error_properties: &put_error_properties/1
    )
    |> Req.Request.append_error_steps(
      posthog_llm_analytics_capture_generation: &capture_generation/1
    )
    |> Req.Request.append_response_steps(
      posthog_llm_analytics_response_properties: &put_response_properties/1,
      posthog_llm_analytics_capture_generation: &capture_generation/1
    )
  end

  defp put_start_time(request) do
    Req.Request.put_private(request, @start_at_key, System.monotonic_time())
  end

  defp put_latency({request, response}) do
    stop_time = System.monotonic_time()
    start_time = Req.Request.get_private(request, @start_at_key)
    latency = System.convert_time_unit(stop_time - start_time, :native, :millisecond) / 1000
    request = put_properties(request, %{"$ai_latency": latency})
    {request, response}
  end

  defp put_request_properties(request) do
    request
    |> put_properties(request_url_properties(request))
    |> put_properties(request_body_properties(request))
  end

  defp put_response_properties({request, response}) do
    properties =
      response.body
      |> response_properties()
      |> Map.put(:"$ai_http_status", response.status)

    {put_properties(request, properties), response}
  end

  defp put_error_properties({request, exception}) when is_exception(exception) do
    request =
      put_properties(request, %{"$ai_is_error": true, "$ai_error": Exception.message(exception)})

    {request, exception}
  end

  defp put_error_properties({request, exception}) do
    request = put_properties(request, %{"$ai_is_error": true, "$ai_error": inspect(exception)})
    {request, exception}
  end

  defp put_properties(request, properties) do
    Req.Request.update_private(request, @properties_key, properties, fn current ->
      Map.merge(current, properties)
    end)
  end

  defp capture_generation({request, response_or_exception}) do
    supervisor = request.options[:posthog_supervisor] || PostHog

    properties =
      request
      |> Req.Request.get_private(@properties_key, %{})
      |> redact_tools()

    span = LLMAnalytics.pop_span(supervisor)
    context = PostHog.get_event_context(supervisor, "$ai_generation")

    # A caller-supplied `$ai_cache_reporting_exclusive` (span or context) wins
    # over the value inferred from the response.
    properties =
      if has_cache_exclusive_override?(span) or has_cache_exclusive_override?(context) do
        Map.delete(properties, :"$ai_cache_reporting_exclusive")
      else
        properties
      end

    PostHog.capture(supervisor, "$ai_generation", Map.merge(span, properties))

    {request, response_or_exception}
  end

  defp has_cache_exclusive_override?(map) do
    Map.has_key?(map, :"$ai_cache_reporting_exclusive") or
      Map.has_key?(map, "$ai_cache_reporting_exclusive")
  end

  defp request_url_properties(
         %Req.Request{url: %URI{host: "api.openai.com", path: "/v1" <> _}} = request
       ) do
    %{
      "$ai_base_url": "https://api.openai.com/v1",
      "$ai_request_url": URI.to_string(request.url),
      "$ai_provider": "openai"
    }
  end

  defp request_url_properties(
         %Req.Request{
           url: %URI{host: "generativelanguage.googleapis.com", path: "/v1beta/models" <> _}
         } = request
       ) do
    properties =
      with true <- is_binary(request.url.query),
           %{"alt" => "sse"} <- URI.decode_query(request.url.query) do
        %{"$ai_stream": true}
      else
        _ -> %{}
      end

    Map.merge(properties, %{
      "$ai_base_url": "https://generativelanguage.googleapis.com/v1beta/models",
      "$ai_request_url": URI.to_string(request.url),
      "$ai_provider": "gemini"
    })
  end

  defp request_url_properties(
         %Req.Request{
           url: %URI{
             host: "generativelanguage.googleapis.com",
             path: "/v1beta/openai/chat/completions"
           }
         } = request
       ) do
    %{
      "$ai_base_url": "https://generativelanguage.googleapis.com/v1beta/openai",
      "$ai_request_url": URI.to_string(request.url),
      "$ai_provider": "gemini"
    }
  end

  defp request_url_properties(
         %Req.Request{url: %URI{host: "api.anthropic.com", path: "/v1/messages" <> _}} = request
       ) do
    %{
      "$ai_base_url": "https://api.anthropic.com/v1/messages",
      "$ai_request_url": URI.to_string(request.url),
      "$ai_provider": "anthropic"
    }
  end

  defp request_url_properties(%Req.Request{} = request) do
    %{
      "$ai_base_url": URI.to_string(%{request.url | path: nil}),
      "$ai_request_url": URI.to_string(request.url)
    }
  end

  defp request_url_properties(_), do: %{}

  defp request_body_properties(%Req.Request{options: %{json: json_body}}) do
    Enum.reduce(
      [:"$ai_input", :"$ai_temperature", :"$ai_stream", :"$ai_max_tokens", :"$ai_tools"],
      %{},
      fn property, properties ->
        if value = request_optional_property(property, json_body) do
          Map.put(properties, property, value)
        else
          properties
        end
      end
    )
  end

  defp request_body_properties(_), do: %{}

  defp request_optional_property(:"$ai_input", body) do
    # OpenAI Responses
    # OpenAI Chat Completions
    # Gemini generateContent
    # Anthropic
    get_in(body, [atom_or_string_key(:input)]) ||
      get_in(body, [atom_or_string_key(:messages)]) ||
      get_in(body, [atom_or_string_key(:contents)])
  end

  defp request_optional_property(:"$ai_temperature", body) do
    # OpenAI Responses
    # OpenAI Chat Completions
    # Anthropic
    get_in(body, [atom_or_string_key(:temperature)]) ||
      get_in(body, [atom_or_string_key(:generationConfig), atom_or_string_key(:temperature)])
  end

  defp request_optional_property(:"$ai_stream", body) do
    # OpenAI Responses
    # OpenAI Chat Completions
    get_in(body, [atom_or_string_key(:stream)])
  end

  defp request_optional_property(:"$ai_max_tokens", body) do
    # OpenAI Responses
    # OpenAI Chat Completions
    # Anthropic
    get_in(body, [atom_or_string_key(:max_output_tokens)]) ||
      get_in(body, [atom_or_string_key(:max_completion_tokens)]) ||
      get_in(body, [atom_or_string_key(:generationConfig), atom_or_string_key(:maxOutputTokens)]) ||
      get_in(body, [atom_or_string_key(:max_tokens)])
  end

  defp request_optional_property(:"$ai_tools", body) do
    # OpenAI Responses
    # OpenAI Chat Completions
    # Gemini
    # Anthropic
    get_in(body, [atom_or_string_key(:tools)])
  end

  defp request_optional_property(_, _), do: nil

  # OpenAI Responses
  defp response_properties(%{
         "model" => model,
         "output" => output,
         "usage" => %{"output_tokens" => output_tokens, "input_tokens" => input_tokens} = usage,
         "tools" => tools,
         "temperature" => temperature
       }) do
    model
    |> successful_response_properties(output, input_tokens, output_tokens)
    |> put_openai_cache(usage["input_tokens_details"])
    |> put_openai_reasoning_tokens(usage["output_tokens_details"])
    |> Map.merge(%{"$ai_tools": tools, "$ai_temperature": temperature})
  end

  # OpenAI Chat Completions
  defp response_properties(%{
         "model" => model,
         "choices" => output,
         "usage" =>
           %{"completion_tokens" => output_tokens, "prompt_tokens" => input_tokens} = usage
       }) do
    model
    |> successful_response_properties(output, input_tokens, output_tokens)
    |> put_openai_cache(usage["prompt_tokens_details"])
    |> put_openai_reasoning_tokens(usage["completion_tokens_details"])
  end

  # Gemini generateContent
  defp response_properties(%{
         "candidates" => output,
         "modelVersion" => model,
         "usageMetadata" => %{"promptTokenCount" => input_tokens} = usage
       }) do
    # Gemini omits candidatesTokenCount when no candidate tokens were produced
    # (e.g. the thinking budget used up maxOutputTokens).
    candidates_tokens = usage["candidatesTokenCount"] || 0
    reasoning_tokens = usage["thoughtsTokenCount"] || 0

    # Built-in tools report retrieved content separately from promptTokenCount.
    # URL context content is billed as input; Google Search retrieval is not,
    # so only add it (to input) when the response used URL context.
    tool_use_tokens =
      if gemini_url_context?(output), do: usage["toolUsePromptTokenCount"] || 0, else: 0

    model
    |> successful_response_properties(
      output,
      input_tokens + tool_use_tokens,
      candidates_tokens + reasoning_tokens
    )
    |> put_cache_read(usage["cachedContentTokenCount"])
    |> flag_inclusive_cache()
  end

  # Anthropic Create Message
  defp response_properties(%{
         "model" => model,
         "content" => output,
         "usage" => %{"output_tokens" => output_tokens, "input_tokens" => input_tokens} = usage
       }) do
    model
    |> successful_response_properties(output, input_tokens, output_tokens)
    |> put_cache_read(usage["cache_read_input_tokens"])
    |> put_cache_creation(usage["cache_creation_input_tokens"])
    |> put_reasoning_tokens(usage["output_tokens_details"])
  end

  defp response_properties(%{"error" => error}) do
    %{
      "$ai_is_error": true,
      "$ai_error": error
    }
  end

  defp response_properties(_), do: %{}

  defp put_openai_cache(properties, details) when is_map(details) do
    properties
    |> put_cache_read(details["cached_tokens"])
    |> put_cache_creation(details["cache_write_tokens"])
    |> flag_inclusive_cache()
  end

  defp put_openai_cache(properties, _), do: properties

  # Only flag inclusive reporting when input tokens can actually contain
  # the cache tokens; otherwise let the backend infer exclusivity.
  defp flag_inclusive_cache(properties) do
    cache_total =
      Map.get(properties, :"$ai_cache_read_input_tokens", 0) +
        Map.get(properties, :"$ai_cache_creation_input_tokens", 0)

    input_tokens = Map.get(properties, :"$ai_input_tokens")

    if cache_total > 0 and is_integer(input_tokens) and input_tokens >= cache_total,
      do: Map.put(properties, :"$ai_cache_reporting_exclusive", false),
      else: properties
  end

  defp put_cache_read(properties, tokens) when is_integer(tokens) and tokens > 0,
    do: Map.put(properties, :"$ai_cache_read_input_tokens", tokens)

  defp put_cache_read(properties, _), do: properties

  defp put_cache_creation(properties, tokens) when is_integer(tokens) and tokens > 0,
    do: Map.put(properties, :"$ai_cache_creation_input_tokens", tokens)

  defp put_cache_creation(properties, _), do: properties

  defp put_reasoning_tokens(properties, %{"thinking_tokens" => tokens})
       when is_integer(tokens) and tokens > 0,
       do: Map.put(properties, :"$ai_reasoning_tokens", tokens)

  defp put_reasoning_tokens(properties, %{"reasoning_tokens" => tokens})
       when is_integer(tokens) and tokens > 0,
       do: Map.put(properties, :"$ai_reasoning_tokens", tokens)

  defp put_reasoning_tokens(properties, _), do: properties

  # PostHog adds reasoning tokens to output tokens when pricing Gemini models,
  # but OpenAI-compatible gateways can already include them in output tokens.
  defp put_openai_reasoning_tokens(%{"$ai_model": model} = properties, details) do
    if is_binary(model) and String.contains?(String.downcase(model), "gemini"),
      do: properties,
      else: put_reasoning_tokens(properties, details)
  end

  defp gemini_url_context?(candidates) when is_list(candidates) do
    Enum.any?(candidates, &(is_map(&1) and is_map(Map.get(&1, "urlContextMetadata"))))
  end

  defp gemini_url_context?(_), do: false

  defp successful_response_properties(model, output, input_tokens, output_tokens) do
    %{
      "$ai_output_choices": output,
      "$ai_input_tokens": input_tokens,
      "$ai_output_tokens": output_tokens,
      "$ai_model": model,
      "$ai_is_error": false
    }
  end

  defp redact_tools(%{"$ai_tools": tools} = properties),
    do: %{properties | "$ai_tools": redact_tool_credentials(tools)}

  defp redact_tools(properties), do: properties

  defp redact_tool_credentials(tools) when is_list(tools), do: Enum.map(tools, &redact_tool/1)
  defp redact_tool_credentials(tools), do: tools

  # Capture encodes a struct as its fields, so a struct is redacted as a map. One with nothing to redact is kept as it
  # is, because the encoder treats some structs, such as Jason.Fragment and dates, differently from their fields.
  defp redact_struct(struct, redact) do
    fields = Map.from_struct(struct)
    redacted = redact.(fields)
    if redacted == fields, do: struct, else: redacted
  end

  # A fragment is already-encoded JSON that capture sends as it is, so it is decoded to be redacted. One that cannot be
  # decoded is replaced by an empty map, because its credentials cannot be found.
  defp redact_fragment(fragment, redact) do
    decoded = fragment |> Jason.encode!() |> Jason.decode!()
    redacted = redact.(decoded)
    if redacted == decoded, do: fragment, else: redacted
  rescue
    _ -> %{}
  end

  defp redact_tool(%Jason.Fragment{} = tool), do: redact_fragment(tool, &redact_tool/1)
  defp redact_tool(%_{} = tool), do: redact_struct(tool, &redact_tool/1)

  defp redact_tool(tool) when is_map(tool) do
    cond do
      mcp_tool?(tool) -> redact_mcp_credentials(tool)
      gemini_tool?(tool) -> redact_gemini_credentials(tool)
      true -> tool
    end
  end

  defp redact_tool(tool), do: tool

  defp mcp_tool?(tool) do
    case Map.get(tool, "type") || Map.get(tool, :type) do
      type when is_binary(type) or is_atom(type) -> to_string(type) in ["mcp", "mcp_server"]
      _ -> false
    end
  end

  defp redact_mcp_credentials(tool) do
    Map.new(tool, fn {key, value} ->
      if value != nil and normalize_key(key) in ["headers", "authorization"],
        do: {key, "[REDACTED]"},
        else: {key, value}
    end)
  end

  @gemini_tool_fields ~w(codeexecution computeruse enterprisewebsearch exaaisearch filesearch googlemaps googlesearch googlesearchretrieval mcpservers parallelaisearch retrieval urlcontext)
  @gemini_credential_keys ~w(apikey apiauth authconfig headers)

  defp gemini_tool?(tool),
    do: Enum.any?(Map.keys(tool), &(normalize_key(&1) in @gemini_tool_fields))

  # Function declarations are the caller's own parameter schemas, which may name a parameter `apiKey`.
  defp redact_gemini_credentials(tool) do
    Map.new(tool, fn {key, value} ->
      if normalize_key(key) == "functiondeclarations",
        do: {key, value},
        else: {key, redact_gemini_keys(value)}
    end)
  end

  defp redact_gemini_keys(%Jason.Fragment{} = value),
    do: redact_fragment(value, &redact_gemini_keys/1)

  defp redact_gemini_keys(%_{} = value), do: redact_struct(value, &redact_gemini_keys/1)

  defp redact_gemini_keys(value) when is_map(value) do
    Map.new(value, fn {key, item} ->
      if item != nil and normalize_key(key) in @gemini_credential_keys,
        do: {key, "[REDACTED]"},
        else: {key, redact_gemini_keys(item)}
    end)
  end

  defp redact_gemini_keys(value) when is_list(value), do: Enum.map(value, &redact_gemini_keys/1)
  defp redact_gemini_keys(value), do: value

  defp normalize_key(key) when is_atom(key) or is_binary(key),
    do: key |> to_string() |> String.downcase() |> String.replace(~r/[-_\s]/, "")

  defp normalize_key(_), do: ""

  defp atom_or_string_key(key) do
    fn :get, data, next ->
      value = Access.get(data, key) || Access.get(data, Atom.to_string(key))

      if value do
        next.(value)
      else
        nil
      end
    end
  end
end
