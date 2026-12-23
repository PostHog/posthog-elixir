defmodule PostHog.Handler do
  @moduledoc """
  A [`logger handler`](https://www.erlang.org/doc/apps/kernel/logger_chapter.html#handlers).

  When the application provides OpenTelemetry, exception events include the active
  span's `$trace_id` and `$span_id`. The handler reads the span in the process that
  logs the exception, including spans that are not sampled. Event context, log
  metadata, and global properties take precedence over these derived IDs.

  OpenTelemetry is not required. Missing or unreadable trace context does not
  prevent exception capture.
  """
  @behaviour :logger_handler

  alias PostHog.Context
  alias PostHog.ErrorTracking.Sources

  @compile {:no_warn_undefined, [:otel_tracer, :otel_span]}

  @impl :logger_handler
  @doc false
  def log(%{meta: %{posthog_skip_capture: true}}, _config), do: :ok

  def log(log_event, %{config: config}) do
    maybe_properties =
      cond do
        get_in(log_event, [:meta, :crash_reason]) ->
          properties(log_event, config)

        is_nil(config.capture_level) ->
          nil

        Logger.compare_levels(log_event.level, config.capture_level) in [:gt, :eq] ->
          properties(log_event, config)

        true ->
          nil
      end

    with %{} = properties <- maybe_properties do
      PostHog.bare_capture(
        config.supervisor_name,
        "$exception",
        Map.get(properties, :distinct_id, "unknown"),
        properties
      )
    end

    :ok
  end

  defp trace_properties do
    with true <- Code.ensure_loaded?(:otel_tracer),
         span <- :otel_tracer.current_span_ctx(),
         true <- :otel_span.is_valid(span),
         trace_id when trace_id in 1..0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF <-
           :otel_span.trace_id(span),
         span_id when span_id in 1..0xFFFFFFFFFFFFFFFF <- :otel_span.span_id(span) do
      %{
        "$trace_id": Base.encode16(<<trace_id::128>>, case: :lower),
        "$span_id": Base.encode16(<<span_id::64>>, case: :lower)
      }
    else
      _ -> %{}
    end
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  defp properties(log_event, config) do
    exceptions = exceptions(log_event, config)

    metadata =
      log_event.meta
      |> then(fn metadata ->
        if config.metadata == :all do
          metadata
          |> Map.delete(Context.logger_metadata_key())
          |> Map.drop([
            :crash_reason,
            :error_logger,
            :gl,
            :report_cb
          ])
        else
          Map.take(metadata, [:distinct_id | config.metadata])
        end
      end)
      |> Map.drop(["$exception_list"])
      |> enrich_metadata(log_event, config.metadata)
      |> maybe_update_file_key()

    Context.get(config.supervisor_name, "$exception")
    |> enrich_context(log_event)
    |> Map.put(:"$exception_list", exceptions)
    |> Map.merge(metadata)
    |> add_trace_properties(config.global_properties)
  end

  defp add_trace_properties(properties, global_properties) do
    supplied = Map.merge(properties, global_properties)

    trace_properties()
    |> Enum.reject(fn {key, _} ->
      Map.has_key?(supplied, key) or Map.has_key?(supplied, Atom.to_string(key))
    end)
    |> Map.new()
    |> Map.merge(properties)
  end

  defguardp is_exit_reason(reason)
            when not is_exception(reason) and
                   (not is_tuple(reason) or elem(reason, 0) != :nocatch)

  # `length/1` fails the guard for an improper list instead of raising.
  # credo:disable-for-next-line Credo.Check.Warning.ExpensiveEmptyEnumCheck
  defguardp is_proper_list(list) when is_list(list) and length(list) >= 0

  # Without the Elixir translator, OTP reports keep a two-argument `report_cb`.
  defguardp has_report_text(meta)
            when is_map_key(meta, :report_cb) and
                   is_function(:erlang.map_get(:report_cb, meta), 1)

  # These reports print the process state, messages, arguments and dictionary.
  # The reason and stack trace are already in the entry built from
  # `crash_reason`, so only the first line is kept.
  @crash_report_labels [
    {:gen_server, :terminate},
    {:gen_statem, :terminate},
    {:gen_event, :terminate},
    {Task.Supervisor, :terminating},
    {:proc_lib, :crash}
  ]

  if Version.match?(System.version(), ">= 1.19.0") do
    # Crash reports are cut to their first line, so there is nothing to trim.
    defp to_reporter(%{msg: {:report, %{label: label}}} = log_event)
         when label in @crash_report_labels,
         do: Map.update!(log_event, :meta, &Map.delete(&1, :crash_reason))

    # Web servers such as Bandit and Cowboy print the reason and stack trace in
    # their own log text, so the reporter entry keeps them to trim them there too.
    defp to_reporter(log_event) do
      Map.update!(log_event, :meta, fn meta ->
        {crash_reason, meta} = Map.pop(meta, :crash_reason)
        Map.put(meta, :__posthog_reported_crash__, crash_reason)
      end)
    end

    # Reports, such as GenServer crash, should be seen as downstream effects of
    # initial exceptions
    defp exceptions(%{meta: %{crash_reason: _}, msg: {:report, _}} = log_event, config) do
      initial_exception = exception(log_event, config)

      reporter_exception = log_event |> to_reporter() |> exception(config)

      [initial_exception, reporter_exception]
    end

    # Bare process crash shaped like complex error but it really isnt
    defp exceptions(
           %{meta: %{crash_reason: _, error_logger: %{emulator: true}}, msg: {:string, _}} =
             log_event,
           config
         ) do
      [exception(log_event, config)]
    end

    # Non-reports, such as log messages with attached crash_reason, should be seen
    # as primary errors and define grouping.
    defp exceptions(%{meta: %{crash_reason: _}} = log_event, config) do
      initial_exception = exception(log_event, config)

      # Mark the copy so `do_type/1` keeps the message-derived type here: this
      # entry names the issue, and the attached crash usually explains it better
      # than the logging call site would.
      reporter_exception =
        log_event
        |> to_reporter()
        |> put_in([:meta, :__posthog_crash_reporter__], true)
        |> exception(config)

      [reporter_exception, initial_exception]
    end
  end

  defp exceptions(log_event, config) do
    [exception(log_event, config)]
  end

  defp scrub_exit_text(text, reason, allowed),
    do: replace_or_cut(text, Exception.format_exit(reason), format_exit(reason, allowed))

  defp replace_or_cut(text, full, full), do: text

  # When the text does not hold the term as `Exception` prints it, only the first
  # line is kept, since the term may be printed another way.
  defp replace_or_cut(text, full, trimmed) do
    if String.contains?(text, full),
      do: String.replace(text, full, trimmed),
      else: first_line(text)
  end

  defp exception(log_event, config) do
    [
      &type(&1, config.metadata),
      &value(&1, config.metadata),
      &stacktrace(&1, config.in_app_modules, config)
    ]
    |> Enum.reduce(
      %{
        mechanism: %{handled: not Map.has_key?(log_event.meta, :crash_reason), type: "generic"}
      },
      fn fun, acc ->
        Map.merge(acc, fun.(log_event))
      end
    )
    |> scrub_reported_crash(log_event.meta, config.metadata)
  end

  defp scrub_reported_crash(
         exception,
         %{__posthog_reported_crash__: {reason, stacktrace}},
         allowed
       )
       when allowed != :all do
    exception
    |> scrub_exit_reason(reason, allowed)
    |> scrub_frame_arguments(stacktrace)
  end

  defp scrub_reported_crash(exception, _meta, _allowed), do: exception

  # `type` is the first line of the text, so it holds the reason only when the
  # reason starts on that line.
  defp scrub_exit_reason(exception, reason, allowed) when is_exit_reason(reason) do
    full = Exception.format_exit(reason)
    trimmed = format_exit(reason, allowed)

    %{
      exception
      | type: String.replace(exception.type, first_line(full), first_line(trimmed)),
        value: replace_or_cut(exception.value, full, trimmed)
    }
  end

  defp scrub_exit_reason(exception, _reason, _allowed), do: exception

  # The first frame of a `FunctionClauseError` or `UndefinedFunctionError` holds
  # the call arguments, such as the whole `Plug.Conn`.
  defp scrub_frame_arguments(exception, stacktrace) when is_proper_list(stacktrace) do
    for frame <- Enum.uniq(stacktrace),
        trimmed_frame = drop_frame_arguments(frame),
        trimmed_frame != frame,
        reduce: exception do
      exception ->
        full = Exception.format_stacktrace_entry(frame)
        trimmed = Exception.format_stacktrace_entry(trimmed_frame)

        %{
          exception
          | type: String.replace(exception.type, full, trimmed),
            value: replace_or_cut(exception.value, full, trimmed)
        }
    end
  end

  defp scrub_frame_arguments(exception, _stacktrace), do: exception

  defp type(%{meta: %{crash_reason: {reason, _}}}, allowed) when is_exit_reason(reason) do
    %{type: "** (exit) " <> (reason |> format_exit(allowed) |> first_line())}
  end

  defp type(%{msg: {:report, %{label: {kind, _} = label}}, meta: meta} = log_event, allowed)
       when (label in @crash_report_labels or kind == :supervisor) and allowed != :all and
              not has_report_text(meta),
       do: %{type: raw_report_name(log_event)}

  defp type(log_event, _allowed) do
    log_event
    |> do_type()
    |> String.split("\n")
    |> then(fn [type | _] -> %{type: type} end)
  end

  defp do_type(%{meta: %{crash_reason: {reason, _}}}) when is_exception(reason),
    do: inspect(reason.__struct__)

  defp do_type(%{meta: %{crash_reason: {{:nocatch, throw}, _}}}),
    do: Exception.format_banner(:throw, throw)

  defp do_type(%{meta: %{crash_reason: {reason, _}}}),
    do: Exception.format_banner(:exit, reason)

  # Plain log messages usually interpolate dynamic values (ids, URLs, inspected
  # terms), which makes the message itself a poor grouping key: error tracking
  # would create a separate issue for every distinct message. Key the type on the
  # logging call site instead; the full message is still available in `value`.
  # Restricted to the :elixir domain (Logger calls): on OTP < 27 or Elixir < 1.19
  # the translator flattens OTP/SASL reports into string messages whose mfa points
  # inside OTP (e.g. :supervisor.restart/2), and those keep their report text.
  defp do_type(%{
         level: level,
         msg: {:string, _},
         meta: %{mfa: {module, function, arity}, domain: [:elixir | _]} = meta
       })
       when not is_map_key(meta, :__posthog_crash_reporter__),
       do: "Logger #{level} (#{Exception.format_mfa(module, function, arity)})"

  defp do_type(%{msg: {:string, chardata}}), do: IO.chardata_to_string(chardata)

  defp do_type(%{msg: {:report, %{label: {:gen_server, :terminate}}}}) do
    "GenServer terminating"
  end

  defp do_type(%{msg: {:report, %{label: {Task.Supervisor, :terminating}}}}) do
    "Task terminating"
  end

  defp do_type(%{msg: {:report, %{label: {:gen_statem, :terminate}}}}) do
    ":gen_statem terminating"
  end

  defp do_type(%{msg: {:report, %{label: {:proc_lib, :crash}}}}) do
    "Process terminating"
  end

  defp do_type(%{msg: {:report, report}, meta: %{report_cb: report_cb}})
       when is_function(report_cb, 1) do
    {io_format, data} = report_cb.(report)

    io_format
    |> :io_lib.format(data)
    |> IO.chardata_to_string()
  end

  defp do_type(%{msg: {:report, report}}), do: inspect(report)

  defp do_type(%{msg: {io_format, data}}),
    do: io_format |> :io_lib.format(data) |> IO.chardata_to_string()

  # The whole report would be printed on one line, so only its name is sent.
  defp raw_report_name(%{msg: {:report, %{label: {kind, _} = label}}})
       when kind in [:gen_event, :supervisor],
       do: inspect(label)

  defp raw_report_name(log_event), do: do_type(log_event)

  defp value(%{msg: {:report, %{label: {kind, _} = label}}, meta: meta} = log_event, allowed)
       when (label in @crash_report_labels or kind == :supervisor) and allowed != :all and
              not has_report_text(meta) and not is_map_key(meta, :crash_reason),
       do: %{value: raw_report_name(log_event)}

  defp value(%{meta: meta, msg: {:report, %{label: label}}} = log_event, allowed)
       when label in @crash_report_labels and allowed != :all and
              not is_map_key(meta, :crash_reason) do
    %{value: text} = value(log_event)
    %{value: first_line(text)}
  end

  defp value(%{meta: %{crash_reason: {%ErlangError{} = error, _}}}, allowed)
       when allowed != :all,
       do: %{value: error |> drop_bad_term() |> Exception.message()}

  defp value(%{meta: %{crash_reason: {reason, _}}}, allowed) when is_exit_reason(reason) do
    %{value: format_exit(reason, allowed)}
  end

  # Supervisor reports print the child's start arguments after the exit reason,
  # so the text is cut there.
  defp value(%{msg: {:report, %{label: {:supervisor, _}} = report}} = log_event, allowed)
       when allowed != :all do
    %{value: text} = value(log_event)

    text =
      case report do
        %{report: [_ | _] = entries} ->
          case {List.keyfind(entries, :reason, 0), List.keyfind(entries, :errorContext, 0)} do
            # The translator prints the inner reason when a start function fails.
            {{:reason, {:EXIT, reason}}, {:errorContext, :start_error}} ->
              scrub_exit_text(text, reason, allowed)

            {{:reason, reason}, _} ->
              scrub_exit_text(text, reason, allowed)

            {nil, _} ->
              text
          end

        _ ->
          text
      end

    %{value: drop_start_call(text)}
  end

  # Older Elixir versions hand supervisor reports over as text, so the exit
  # reason cannot be trimmed and is cut with the start arguments.
  defp value(%{msg: {:string, _}, meta: %{domain: [:otp, :sasl | _]} = meta} = log_event, allowed)
       when allowed != :all and not is_map_key(meta, :crash_reason) do
    %{value: text} = value(log_event)
    %{value: text |> String.split("\n** (exit) ", parts: 2) |> hd() |> drop_start_call()}
  end

  defp value(log_event, _allowed), do: value(log_event)

  defp drop_start_call(text) do
    text |> String.split("\nStart Call: ", parts: 2) |> hd()
  end

  defp first_line(text), do: text |> String.split("\n", parts: 2) |> hd()

  # Exit reasons of `gen_server`, `gen_statem` and `supervisor` that hold a
  # returned value, request, action or child specification, which can hold the
  # process state or start arguments.
  @bad_term_tags [
    :bad_return_value,
    :bad_call,
    :bad_cast,
    :bad_return_from_init,
    :bad_return_from_callback_mode,
    :bad_return_from_state_function,
    :bad_state_enter_return_from_state_function,
    :bad_action_from_state_function,
    :bad_reply_action_from_state_function,
    :bad_state_enter_action_from_state_function,
    :bad_return,
    :bad_start_spec,
    :start_spec
  ]

  # `Exception.format_exit/1` prints the arguments of a failed call, the arguments
  # in a stack trace and the value of a bad return. Those hold messages and
  # process state, so they are replaced by the arity or left out.
  defp format_exit(reason, :all), do: Exception.format_exit(reason)

  defp format_exit({:shutdown, {:failed_to_start_child, child, {:EXIT, reason}}}, allowed),
    do: format_start_child(child, reason, allowed)

  defp format_exit({:shutdown, {:failed_to_start_child, child, reason}}, allowed),
    do: format_start_child(child, reason, allowed)

  defp format_exit({:bad_return_value, _value}, _allowed), do: "bad return value"
  defp format_exit({:bad_call, _request}, _allowed), do: "bad call"
  defp format_exit({:bad_cast, _request}, _allowed), do: "bad cast"

  defp format_exit({:bad_return, {module, :init, _value}}, _allowed) when is_atom(module),
    do: Exception.format_mfa(module, :init, 1) <> " returned a bad value"

  defp format_exit({:bad_start_spec, _children}, _allowed),
    do: "bad child specification, invalid children"

  # Holds only the child id, which tells which children clash.
  defp format_exit({:start_spec, {:duplicate_child_name, _id}} = reason, _allowed),
    do: Exception.format_exit(reason)

  defp format_exit({:start_spec, {error, _value}}, _allowed) when is_atom(error),
    do: "bad child specification, " <> (error |> Atom.to_string() |> String.replace("_", " "))

  defp format_exit({:start_spec, _spec}, _allowed), do: "bad child specification"

  defp format_exit({tag, _term}, _allowed) when tag in @bad_term_tags, do: Atom.to_string(tag)

  # Improper lists are left to `Exception.format_exit/1`, since `Enum.map/2` and
  # `length/1` raise on them.
  defp format_exit({reason, [_ | _] = stacktrace}, _allowed) when is_proper_list(stacktrace) do
    Exception.format_exit({drop_bad_term(reason), Enum.map(stacktrace, &drop_frame_arguments/1)})
  end

  defp format_exit({reason, {module, function, args}}, allowed)
       when is_atom(module) and is_atom(function) and is_proper_list(args) do
    "exited in: " <>
      format_call(module, function, args) <>
      "\n    ** (EXIT) " <> indent(format_exit(reason, allowed))
  end

  defp format_exit(reason, _allowed), do: Exception.format_exit(reason)

  # A module or registered name does not hold data, and tells which server
  # was called.
  defp format_call(module, function, [name]) when is_atom(name),
    do: Exception.format_mfa(module, function, [name])

  defp format_call(module, function, [name | _]) when is_atom(name) do
    call = Exception.format_mfa(module, function, [name])
    binary_part(call, 0, byte_size(call) - 1) <> ", ...)"
  end

  defp format_call(module, function, args),
    do: Exception.format_mfa(module, function, length(args))

  defp drop_bad_term({tag, _term}) when tag in @bad_term_tags, do: tag

  defp drop_bad_term(%ErlangError{original: original} = error),
    do: %{error | original: drop_bad_term(original)}

  defp drop_bad_term(reason), do: reason

  defp format_start_child(child, reason, allowed) do
    "shutdown: failed to start child: " <>
      inspect(child) <> "\n    ** (EXIT) " <> indent(format_exit(reason, allowed))
  end

  defp drop_frame_arguments({module, function, args, location})
       when is_proper_list(args),
       do: {module, function, length(args), location}

  defp drop_frame_arguments(frame), do: frame

  defp indent(text), do: String.replace(text, "\n", "\n    ")

  defp value(%{meta: %{crash_reason: {reason, _stacktrace}}}) when is_exception(reason),
    do: %{value: Exception.message(reason)}

  defp value(%{meta: %{crash_reason: {{:nocatch, throw}, _stacktrace}}}),
    do: %{value: inspect(throw)}

  defp value(%{meta: %{crash_reason: {reason, _stacktrace}}}),
    do: %{value: Exception.format_exit(reason)}

  defp value(%{msg: {:string, chardata}}), do: %{value: IO.chardata_to_string(chardata)}

  defp value(%{msg: {:report, report}, meta: %{report_cb: report_cb}})
       when is_function(report_cb, 1) do
    {io_format, data} = report_cb.(report)
    io_format |> :io_lib.format(data) |> IO.chardata_to_string() |> then(&%{value: &1})
  end

  defp value(%{msg: {:report, report}}), do: %{value: inspect(report)}

  defp value(%{msg: {io_format, data}}),
    do: io_format |> :io_lib.format(data) |> IO.chardata_to_string() |> then(&%{value: &1})

  defp stacktrace(
         %{meta: %{crash_reason: {_reason, [_ | _] = stacktrace}}},
         in_app_modules,
         config
       ),
       do: %{stacktrace: do_stacktrace(stacktrace, in_app_modules, config)}

  defp stacktrace(
         %{msg: {:report, %{client_info: {_, {_, [_ | _] = stacktrace}}}}},
         in_app_modules,
         config
       ),
       do: %{stacktrace: do_stacktrace(stacktrace, in_app_modules, config)}

  defp stacktrace(
         %{meta: %{mfa: {module, function, arity_or_args}, file: file, line: line}},
         in_app_modules,
         config
       )
       when is_binary(file) or is_list(file) do
    filename =
      file |> IO.chardata_to_string() |> normalize_source_filename(config.root_source_code_paths)

    frame =
      %{
        platform: "custom",
        lang: "elixir",
        function: Exception.format_mfa(module, function, arity_or_args),
        filename: filename,
        lineno: line,
        module: inspect(module),
        in_app: module in in_app_modules,
        resolved: true,
        synthetic: true
      }
      |> maybe_add_source_context(filename, line, config)

    %{stacktrace: %{type: "raw", frames: [frame]}}
  end

  defp stacktrace(_event, _, _), do: %{}

  defp normalize_source_filename(filename, root_paths) do
    relative_to_source_root =
      root_paths
      |> Enum.map(&Path.expand/1)
      |> Enum.sort_by(&String.length/1, :desc)
      |> Enum.find_value(fn root ->
        relative = Path.relative_to(filename, root)

        if relative != filename do
          relative
        end
      end)

    relative_to_source_root || Path.relative_to_cwd(filename)
  end

  defp do_stacktrace([_ | _] = stacktrace, in_app_modules, config) do
    frames =
      for {module, function, arity_or_args, location} <- stacktrace do
        in_app = module in in_app_modules
        filename = Keyword.get(location, :file, []) |> IO.chardata_to_string()
        lineno = Keyword.get(location, :line)
        arity = with args when is_list(args) <- arity_or_args, do: length(args)

        %{
          platform: "custom",
          lang: "elixir",
          function: Exception.format_mfa(module, function, arity),
          filename: filename,
          lineno: lineno,
          module: inspect(module),
          in_app: in_app,
          resolved: true
        }
        |> maybe_add_source_context(filename, lineno, config)
      end

    # `__STACKTRACE__` is innermost-first (crash site first). The canonical wire
    # order is bottom-up: frames[0] is the outermost entry point and the last
    # frame is the crash site. Reverse to match.
    %{
      type: "raw",
      frames: Enum.reverse(frames)
    }
  end

  defp maybe_add_source_context(frame, filename, lineno, config) do
    with true <- config.enable_source_code_context,
         %{} = source_map <- Sources.get_source_map_for_file(config.supervisor_name, filename) do
      {pre_context, context_line, post_context} =
        Sources.get_source_context(source_map, lineno, config.context_lines)

      frame
      |> Map.put(:context_line, context_line)
      |> Map.put(:pre_context, pre_context)
      |> Map.put(:post_context, post_context)
    else
      _ -> frame
    end
  end

  defp enrich_context(context, %{meta: %{conn: conn}}) when is_struct(conn, Plug.Conn) do
    case context do
      # Context was set and survived
      %{"$current_url" => _} ->
        context

      _ ->
        conn
        |> PostHog.Integrations.Plug.conn_to_context()
        |> Map.merge(context)
    end
  end

  defp enrich_context(context, _log_event), do: context

  defp maybe_update_file_key(%{file: chardata} = metadata) when is_list(chardata) do
    Map.update!(metadata, :file, &IO.chardata_to_string/1)
  rescue
    _ -> metadata
  end

  defp maybe_update_file_key(metadata), do: metadata

  # Process state and messages routinely hold credentials and user data, so
  # they are sent only when the `:metadata` option asks for them.
  @crash_report_payload_keys [
    :genserver_state,
    :genserver_last_message,
    :gen_statem_state,
    :gen_statem_queue,
    :gen_statem_postponed
  ]

  defp enrich_metadata(metadata, log_event, allowed) do
    [
      :genserver_name,
      :genserver_state,
      :genserver_last_message,
      :genserver_process_label,
      :genserver_client,
      :task_name,
      :task_process_label,
      :task_starter,
      :gen_statem_name,
      :gen_statem_state,
      :gen_statem_queue,
      :gen_statem_client,
      :gen_statem_process_label,
      :gen_statem_callback_mode,
      :gen_statem_postponed,
      :gen_statem_state_enter
    ]
    |> Enum.reject(fn key ->
      key in @crash_report_payload_keys and allowed != :all and key not in allowed
    end)
    |> Enum.reduce(metadata, fn key, acc ->
      key |> extract_extra_meta(log_event) |> Map.merge(acc)
    end)
  end

  defp extract_extra_meta(:genserver_name, %{
         msg: {:report, %{label: {:gen_server, :terminate}, name: name}}
       }),
       do: %{genserver_name: name}

  defp extract_extra_meta(:genserver_state, %{
         msg: {:report, %{label: {:gen_server, :terminate}, state: state}}
       }),
       do: %{genserver_state: state}

  defp extract_extra_meta(:genserver_last_message, %{
         msg: {:report, %{label: {:gen_server, :terminate}, last_message: last_message}}
       }),
       do: %{genserver_last_message: last_message}

  defp extract_extra_meta(:genserver_process_label, %{
         msg: {:report, %{label: {:gen_server, :terminate}, process_label: process_label}}
       }),
       do: %{genserver_process_label: process_label}

  defp extract_extra_meta(:genserver_client, %{
         msg: {:report, %{label: {:gen_server, :terminate}, client_info: {_, {client, _}}}}
       }),
       do: %{genserver_client: client}

  defp extract_extra_meta(:genserver_client, %{
         msg: {:report, %{label: {:gen_server, :terminate}, client_info: {client, _}}}
       }),
       do: %{genserver_client: client}

  defp extract_extra_meta(:task_name, %{
         msg: {:report, %{label: {Task.Supervisor, :terminating}, report: %{name: name}}}
       }),
       do: %{task_name: name}

  defp extract_extra_meta(:task_process_label, %{
         msg:
           {:report,
            %{label: {Task.Supervisor, :terminating}, report: %{process_label: process_label}}}
       }),
       do: %{task_process_label: process_label}

  defp extract_extra_meta(:task_starter, %{
         msg: {:report, %{label: {Task.Supervisor, :terminating}, report: %{starter: starter}}}
       }),
       do: %{task_starter: starter}

  defp extract_extra_meta(:gen_statem_name, %{
         msg: {:report, %{label: {:gen_statem, :terminate}, name: name}}
       }),
       do: %{gen_statem_name: name}

  defp extract_extra_meta(:gen_statem_state, %{
         msg: {:report, %{label: {:gen_statem, :terminate}, state: state}}
       }),
       do: %{gen_statem_state: state}

  defp extract_extra_meta(:gen_statem_queue, %{
         msg: {:report, %{label: {:gen_statem, :terminate}, queue: queue}}
       }),
       do: %{gen_statem_queue: queue}

  defp extract_extra_meta(:gen_statem_client, %{
         msg: {:report, %{label: {:gen_statem, :terminate}, client_info: {_, {client, _}}}}
       }),
       do: %{gen_statem_client: client}

  defp extract_extra_meta(:gen_statem_client, %{
         msg: {:report, %{label: {:gen_statem, :terminate}, client_info: {client, _}}}
       }),
       do: %{gen_statem_client: client}

  defp extract_extra_meta(:gen_statem_process_label, %{
         msg: {:report, %{label: {:gen_statem, :terminate}, process_label: process_label}}
       }),
       do: %{gen_statem_process_label: process_label}

  defp extract_extra_meta(:gen_statem_callback_mode, %{
         msg: {:report, %{label: {:gen_statem, :terminate}, callback_mode: callback_mode}}
       }),
       do: %{gen_statem_callback_mode: callback_mode}

  defp extract_extra_meta(:gen_statem_postponed, %{
         msg: {:report, %{label: {:gen_statem, :terminate}, postponed: postponed}}
       }),
       do: %{gen_statem_postponed: postponed}

  defp extract_extra_meta(:gen_statem_state_enter, %{
         msg: {:report, %{label: {:gen_statem, :terminate}, state_enter: state_enter}}
       }),
       do: %{gen_statem_state_enter: state_enter}

  defp extract_extra_meta(_, _), do: %{}
end
