defmodule PostHog.HandlerTest do
  # On older OTP versions, concurrent log capture can restore the global translator
  # removed by setup_all, dropping SASL reports before they reach our handler.
  use PostHog.Case, async: false

  require Logger

  @moduletag capture_log: true

  setup_all {LoggerHandlerKit.Arrange, :ensure_per_handler_translation}
  setup :setup_supervisor
  setup :setup_logger_handler

  for {name, trace_id, span_id, flags, properties} <- [
        {"sampled", 0x123456789ABCDEF0123456789ABCDEF0, 0x123456789ABCDEF0, 1, %{}},
        {"unsampled", 0x123456789ABCDEF0123456789ABCDEF0, 0x123456789ABCDEF0, 0, %{}},
        {"leading zeros", 3, 4, 0, %{}},
        {"caller trace ID", 3, 4, 1, %{"$trace_id": "caller-trace"}},
        {"caller span ID", 3, 4, 1, %{"$span_id": "caller-span"}}
      ] do
    @trace_id trace_id
    @span_id span_id
    @trace_flags flags
    @trace_properties properties

    test "adds active trace context to exceptions: #{name}", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      span = :otel_tracer.non_recording_span(@trace_id, @span_id, @trace_flags)
      context = :otel_tracer.set_current_span(:otel_ctx.new(), span)
      token = :otel_ctx.attach(context)
      PostHog.set_event_context(supervisor_name, "$exception", @trace_properties)

      try do
        Logger.error("Example failure", distinct_id: "example-user")
        LoggerHandlerKit.Assert.assert_logged(ref)
      after
        :otel_ctx.detach(token)
      end

      assert [%{event: "$exception", properties: properties}] = all_captured(supervisor_name)

      expected =
        Map.merge(
          %{
            "$trace_id": Base.encode16(<<@trace_id::128>>, case: :lower),
            "$span_id": Base.encode16(<<@span_id::64>>, case: :lower)
          },
          @trace_properties
        )

      assert Map.take(properties, [:"$trace_id", :"$span_id"]) == expected

      Logger.error("Outside the span", distinct_id: "example-user")
      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: outside_properties}, _] = all_captured(supervisor_name)
      assert Map.take(outside_properties, [:"$trace_id", :"$span_id"]) == @trace_properties
    end
  end

  for {name, source, properties} <- [
        {"atom event context", :context,
         %{"$trace_id": "caller-trace", "$span_id": "caller-span"}},
        {"string event context", :context,
         %{"$trace_id" => "caller-trace", "$span_id" => "caller-span"}},
        {"atom log metadata", :metadata,
         %{"$trace_id": "caller-trace", "$span_id": "caller-span"}},
        {"string log metadata", :metadata,
         %{"$trace_id" => "caller-trace", "$span_id" => "caller-span"}},
        {"atom global properties", :global,
         %{"$trace_id": "caller-trace", "$span_id": "caller-span"}}
      ] do
    @source source
    @properties properties
    @tag config: [
           metadata: :all,
           global_properties: if(source == :global, do: properties, else: %{})
         ]

    test "preserves trace IDs from #{name}", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      span = :otel_tracer.non_recording_span(3, 4, 1)
      token = :otel_ctx.attach(:otel_tracer.set_current_span(:otel_ctx.new(), span))

      if @source == :context do
        PostHog.set_event_context(supervisor_name, "$exception", @properties)
      end

      metadata = if @source == :metadata, do: @properties, else: %{}

      try do
        :logger.log(:error, "Example failure", metadata)
        LoggerHandlerKit.Assert.assert_logged(ref)
      after
        :otel_ctx.detach(token)
      end

      assert [%{properties: captured}] = all_captured(supervisor_name)
      trace_keys = [:"$trace_id", :"$span_id", "$trace_id", "$span_id"]
      assert Map.take(captured, trace_keys) == @properties
    end
  end

  for {name, span} <- [
        {"no active span", :undefined},
        {"zero trace ID", :otel_tracer.non_recording_span(0, 4, 1)},
        {"zero span ID", :otel_tracer.non_recording_span(3, 0, 1)}
      ] do
    @span span

    test "omits invalid ambient trace context: #{name}", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      context = :otel_tracer.set_current_span(:otel_ctx.new(), @span)
      token = :otel_ctx.attach(context)

      try do
        Logger.error("Example failure", distinct_id: "example-user")
        LoggerHandlerKit.Assert.assert_logged(ref)
      after
        :otel_ctx.detach(token)
      end

      assert [%{event: "$exception", properties: properties}] = all_captured(supervisor_name)
      refute Map.has_key?(properties, :"$trace_id")
      refute Map.has_key?(properties, :"$span_id")
    end
  end

  test "takes distinct_id from metadata", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    Logger.info("Hello World", distinct_id: "foo")
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             uuid: _,
             distinct_id: "foo",
             properties: %{
               "$exception_list": [
                 %{
                   type: "Logger info (" <> _,
                   value: "Hello World",
                   mechanism: %{handled: true, type: "generic"}
                 }
               ]
             }
           } = event
  end

  @tag config: [global_properties: %{foo: "bar"}]
  test "always exports global context", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    Logger.info("Hello World")
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             uuid: _,
             properties: %{
               "$lib": "posthog-elixir",
               "$lib_version": _,
               foo: "bar",
               "$exception_list": [
                 %{
                   type: "Logger info (" <> _,
                   value: "Hello World",
                   mechanism: %{handled: true, type: "generic"}
                 }
               ]
             }
           } = event
  end

  test "adds synthetic stacktrace frame for plain logger messages", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    expected_line = log_plain_message()
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             properties: %{
               "$exception_list": [
                 %{
                   type: "Logger info (PostHog.HandlerTest.log_plain_message/0)",
                   value: "Hello World",
                   stacktrace: %{
                     type: "raw",
                     frames: [
                       %{
                         platform: "custom",
                         lang: "elixir",
                         filename: filename,
                         function: function,
                         lineno: ^expected_line,
                         module: "PostHog.HandlerTest",
                         in_app: false,
                         resolved: true,
                         synthetic: true
                       }
                     ]
                   }
                 }
               ]
             }
           } = event

    assert filename == "test/posthog/handler_test.exs"
    assert function == "PostHog.HandlerTest.log_plain_message/0"
  end

  defp log_plain_message do
    expected_line = __ENV__.line + 1
    Logger.info("Hello World")
    expected_line
  end

  test "plain log message type groups by call site, not message content", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    log_crawl_failure("https://a.example")
    LoggerHandlerKit.Assert.assert_logged(ref)
    log_crawl_failure("https://b.example")
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [
             %{properties: %{"$exception_list": [exception_a]}},
             %{properties: %{"$exception_list": [exception_b]}}
           ] = all_captured(supervisor_name)

    assert exception_a.type == "Logger error (PostHog.HandlerTest.log_crawl_failure/1)"
    assert exception_b.type == exception_a.type

    assert Enum.sort([exception_a.value, exception_b.value]) == [
             "Failed to crawl https://a.example",
             "Failed to crawl https://b.example"
           ]
  end

  defp log_crawl_failure(url) do
    Logger.error("Failed to crawl #{url}")
  end

  @tag handle_sasl_reports: true
  test "translated OTP report strings keep their message-derived type", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    # On OTP < 27 / Elixir < 1.19 the Logger translator flattens OTP/SASL reports
    # into string messages whose mfa points inside OTP; those must not be
    # re-typed to the (meaningless) OTP call site. Uses :logger.log/3 because the
    # Elixir Logger API always prepends :elixir to the domain.
    :logger.log(:error, "Child :task of Supervisor #PID<0.123.0> caused shutdown", %{
      mfa: {:supervisor, :restart, 2},
      domain: [:otp, :sasl]
    })

    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             properties: %{
               "$exception_list": [
                 %{type: "Child :task of Supervisor #PID<0.123.0> caused shutdown"}
               ]
             }
           } = event
  end

  @tag config: [capture_level: :warning]
  test "ignores messages lower than capture_level", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    Logger.info("Hello World")
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [] = all_captured(supervisor_name)
  end

  @tag config: [capture_level: :warning]
  test "ignores logs marked to skip PostHog capture", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    Logger.error("PostHog SDK diagnostic", posthog_skip_capture: true)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [] = all_captured(supervisor_name)
  end

  @tag config: [capture_level: :warning]
  test "logs with crash reason always captured", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    Logger.debug("Hello World", crash_reason: {"exit reason", []})
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               uuid: _,
               properties: %{
                 "$exception_list": [
                   %{
                     type: "** (exit) \"exit reason\"",
                     value: "\"exit reason\"",
                     mechanism: %{handled: false, type: "generic"}
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               uuid: _,
               properties: %{
                 "$exception_list": [
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "Hello World",
                     value: "Hello World"
                   },
                   %{
                     type: "** (exit) \"exit reason\"",
                     value: "\"exit reason\"",
                     mechanism: %{handled: false, type: "generic"}
                   }
                 ]
               }
             } = event
    end
  end

  test "string message", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.string_message()
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             uuid: _,
             properties: %{
               "$exception_list": [
                 %{
                   type: "Hello World",
                   value: "Hello World",
                   mechanism: %{handled: true}
                 }
               ]
             }
           } = event
  end

  test "charlist message", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.charlist_message()
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             uuid: _,
             properties: %{
               "$exception_list": [
                 %{
                   type: "Hello World",
                   value: "Hello World",
                   mechanism: %{handled: true}
                 }
               ]
             }
           } = event
  end

  test "chardata message", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.chardata_message(:proper)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             uuid: _,
             properties: %{
               "$exception_list": [
                 %{
                   type: "Hello World",
                   value: "Hello World",
                   mechanism: %{handled: true}
                 }
               ]
             }
           } = event
  end

  test "chardata message - emoji", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    Logger.bare_log(:info, [?H, ["ello", []], 32, ~c"World 🪩"])
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             properties: %{
               "$exception_list": [
                 %{
                   type: "Hello World 🪩",
                   value: "Hello World 🪩",
                   mechanism: %{handled: true}
                 }
               ]
             }
           } = event
  end

  test "chardata message - improper", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    LoggerHandlerKit.Act.chardata_message(:improper)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             uuid: _,
             properties: %{
               "$exception_list": [
                 %{
                   type: "Hello World",
                   value: "Hello World",
                   mechanism: %{handled: true}
                 }
               ]
             }
           } = event
  end

  test "io format", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.io_format()
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             uuid: _,
             properties: %{
               "$exception_list": [
                 %{
                   type: "Hello World",
                   value: "Hello World",
                   mechanism: %{handled: true}
                 }
               ]
             }
           } = event
  end

  test "keyword report", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.keyword_report()
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             uuid: _,
             properties: %{
               "$exception_list": [
                 %{
                   type: "[hello: \"world\"]",
                   value: "[hello: \"world\"]",
                   mechanism: %{handled: true}
                 }
               ]
             }
           } = event
  end

  test "map report", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.map_report()
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             uuid: _,
             properties: %{
               "$exception_list": [
                 %{
                   type: "%{hello: \"world\"}",
                   value: "%{hello: \"world\"}",
                   mechanism: %{handled: true}
                 }
               ]
             }
           } = event
  end

  test "struct report", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.struct_report()
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             properties: %{
               "$exception_list": [
                 %{
                   type: "%LoggerHandlerKit.FakeStruct{hello: \"world\"}",
                   value: "%LoggerHandlerKit.FakeStruct{hello: \"world\"}",
                   mechanism: %{handled: true}
                 }
               ]
             }
           } = event
  end

  test "task error exception", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.task_error(:exception)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "RuntimeError",
                     value: "oops",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           in_app: false,
                           filename: "lib/task/supervised.ex",
                           function: "Task.Supervised.invoke_mfa/2",
                           lineno: _,
                           module: "Task.Supervised",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           in_app: false,
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.task_error/1",
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ]
                     }
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 task_process_label: :undefined,
                 task_starter: "#PID<" <> _,
                 task_name: "#PID<" <> _,
                 "$exception_list": [
                   %{
                     type: "RuntimeError",
                     value: "oops",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           in_app: false,
                           filename: "lib/task/supervised.ex",
                           function: "Task.Supervised.invoke_mfa/2",
                           lineno: _,
                           module: "Task.Supervised",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           in_app: false,
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.task_error/1",
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ]
                     }
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "Task terminating",
                     value: "Task" <> _
                   }
                 ]
               }
             } = event
    end

    # Regression: frames follow canonical bottom-up order, so the first frame is
    # the outermost entry point and the last frame is the crash site.
    assert %{properties: %{"$exception_list": [%{stacktrace: %{frames: frames}} | _]}} = event
    assert %{function: "Task.Supervised.invoke_mfa/2"} = List.first(frames)
    assert %{function: "anonymous fn/0 in LoggerHandlerKit.Act.task_error/1"} = List.last(frames)
  end

  test "task error throw", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.task_error(:throw)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "** (throw) \"catch!\"",
                     value: "\"catch!\"",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           in_app: false,
                           filename: "lib/task/supervised.ex",
                           function: "Task.Supervised.invoke_mfa/2",
                           lineno: _,
                           module: "Task.Supervised",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           in_app: false,
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.task_error/1",
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ]
                     }
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 task_process_label: :undefined,
                 task_starter: "#PID<" <> _,
                 task_name: "#PID<" <> _,
                 "$exception_list": [
                   %{
                     type: "** (throw) \"catch!\"",
                     value: "\"catch!\"",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           in_app: false,
                           filename: "lib/task/supervised.ex",
                           function: "Task.Supervised.invoke_mfa/2",
                           lineno: _,
                           module: "Task.Supervised",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           in_app: false,
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.task_error/1",
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ]
                     }
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "Task terminating",
                     value: "Task" <> _
                   }
                 ]
               }
             } = event
    end
  end

  test "task error exit", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.task_error(:exit)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "** (exit) \"i quit\"",
                     value: "\"i quit\"",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           in_app: false,
                           filename: "lib/task/supervised.ex",
                           function: "Task.Supervised.invoke_mfa/2",
                           lineno: _,
                           module: "Task.Supervised",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           in_app: false,
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.task_error/1",
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ]
                     }
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 task_process_label: :undefined,
                 task_starter: "#PID<" <> _,
                 task_name: "#PID<" <> _,
                 "$exception_list": [
                   %{
                     type: "** (exit) \"i quit\"",
                     value: "\"i quit\"",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           in_app: false,
                           filename: "lib/task/supervised.ex",
                           function: "Task.Supervised.invoke_mfa/2",
                           lineno: _,
                           module: "Task.Supervised",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           in_app: false,
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.task_error/1",
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ]
                     }
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "Task terminating",
                     value: "Task" <> _
                   }
                 ]
               }
             } = event
    end
  end

  test "genserver crash exception", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    LoggerHandlerKit.Act.genserver_crash(:exception)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "RuntimeError",
                     value: "oops",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           filename: "proc_lib.erl",
                           function: ":proc_lib.init_p_do_apply/3",
                           in_app: false,
                           lineno: _,
                           module: ":proc_lib",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.handle_msg" <> _,
                           in_app: false,
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.try_handle_call/4",
                           in_app: false,
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           in_app: false,
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.genserver_crash/1",
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ]
                     }
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 genserver_name: "#PID<" <> _,
                 genserver_process_label: :undefined,
                 genserver_client: "#PID<" <> _,
                 "$exception_list": [
                   %{
                     type: "RuntimeError",
                     value: "oops",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           filename: "proc_lib.erl",
                           function: ":proc_lib.init_p_do_apply/3",
                           in_app: false,
                           lineno: _,
                           module: ":proc_lib",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.handle_msg" <> _,
                           in_app: false,
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.try_handle_call/4",
                           in_app: false,
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           in_app: false,
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.genserver_crash/1",
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ]
                     }
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "GenServer terminating",
                     value: "GenServer" <> _
                   }
                 ]
               }
             } = event
    end
  end

  test "genserver crash exit", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.genserver_crash(:exit)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "** (exit) \"i quit\"",
                     value: "\"i quit\"",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           filename: "proc_lib.erl",
                           function: ":proc_lib.init_p_do_apply/3",
                           in_app: false,
                           lineno: _,
                           module: ":proc_lib",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.handle_msg" <> _,
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir",
                           in_app: false
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.try_handle_call/4",
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir",
                           in_app: false
                         },
                         %{
                           in_app: false,
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.genserver_crash/1",
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ]
                     }
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 genserver_name: "#PID<" <> _,
                 genserver_process_label: :undefined,
                 genserver_client: "#PID<" <> _,
                 "$exception_list": [
                   %{
                     type: "** (exit) \"i quit\"",
                     value: "\"i quit\"",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           filename: "proc_lib.erl",
                           function: ":proc_lib.init_p_do_apply/3",
                           in_app: false,
                           lineno: _,
                           module: ":proc_lib",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.handle_msg" <> _,
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir",
                           in_app: false
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.try_handle_call/4",
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir",
                           in_app: false
                         },
                         %{
                           in_app: false,
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.genserver_crash/1",
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ]
                     }
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "GenServer terminating",
                     value: "GenServer" <> _
                   }
                 ]
               }
             } = event
    end
  end

  test "genserver crash exit with struct", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    LoggerHandlerKit.Act.genserver_crash(:exit_with_struct)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "** (exit) %LoggerHandlerKit.FakeStruct{hello: \"world\"}",
                     value: "%LoggerHandlerKit.FakeStruct{hello: \"world\"}",
                     mechanism: %{handled: false, type: "generic"}
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 genserver_name: "#PID<" <> _,
                 genserver_process_label: :undefined,
                 genserver_client: "#PID<" <> _,
                 "$exception_list": [
                   %{
                     type: "** (exit) %LoggerHandlerKit.FakeStruct{hello: \"world\"}",
                     value: "%LoggerHandlerKit.FakeStruct{hello: \"world\"}",
                     mechanism: %{handled: false, type: "generic"}
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "GenServer terminating",
                     value: "GenServer" <> _
                   }
                 ]
               }
             } = event
    end
  end

  test "genserver crash throw", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.genserver_crash(:throw)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "** (exit) bad return value",
                     value: "bad return value",
                     mechanism: %{handled: false, type: "generic"}
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 genserver_name: "#PID<" <> _,
                 genserver_process_label: :undefined,
                 genserver_client: "#PID<" <> _,
                 "$exception_list": [
                   %{
                     type: "** (exit) bad return value",
                     value: "bad return value",
                     mechanism: %{handled: false, type: "generic"}
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "GenServer terminating",
                     value: "GenServer" <> _
                   }
                 ]
               }
             } = event
    end
  end

  describe "crashed process state and messages" do
    @secret "sk_live_crash_report_secret"

    defp crash_genserver do
      {:ok, pid} = LoggerHandlerKit.GenServer.start(%{api_key: @secret})

      try do
        # The test server has no clause for a three-item message, so this
        # crashes it with the secret as its last message.
        GenServer.call(pid, {:run, fn -> :ok end, @secret})
      catch
        :exit, _ -> :ok
      end
    end

    defp crash_gen_statem do
      {:ok, pid} = LoggerHandlerKit.GenStatem.start(%{api_key: @secret})

      try do
        :gen_statem.call(pid, {:run, fn -> raise "oops" end})
      catch
        :exit, _ -> :ok
      end
    end

    defp dump(events), do: inspect(events, limit: :infinity, printable_limit: :infinity)

    test "genserver state and last message are not sent by default", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      crash_genserver()
      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{event: "$exception", properties: properties}] = all_captured(supervisor_name)
      refute Map.has_key?(properties, :genserver_state)
      refute Map.has_key?(properties, :genserver_last_message)
      refute dump(properties) =~ @secret

      unless pre_19?() do
        assert %{genserver_name: "#PID<" <> _, "$exception_list": [_, reporter]} = properties
        assert %{type: "GenServer terminating", value: "GenServer #PID<" <> rest} = reporter
        assert String.ends_with?(rest, " terminating")
      end
    end

    test "gen_statem state, queue and postponed events are not sent by default", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      crash_gen_statem()
      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{event: "$exception", properties: properties}] = all_captured(supervisor_name)
      refute Map.has_key?(properties, :gen_statem_state)
      refute Map.has_key?(properties, :gen_statem_queue)
      refute Map.has_key?(properties, :gen_statem_postponed)
      refute dump(properties) =~ @secret

      unless pre_19?() do
        assert %{gen_statem_name: "#PID<" <> _, "$exception_list": [_, reporter]} = properties
        assert %{type: ":gen_statem terminating", value: ":gen_statem #PID<" <> rest} = reporter
        assert String.ends_with?(rest, " terminating")
      end
    end

    @tag config: [metadata: [:genserver_state, :genserver_last_message]]
    test "listed genserver keys are sent, and the report text stays short", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      crash_genserver()
      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: properties}] = all_captured(supervisor_name)

      unless pre_19?() do
        assert %{
                 genserver_state: %{api_key: @secret},
                 genserver_last_message: [:run, _fun, @secret],
                 "$exception_list": [_, reporter]
               } = properties

        refute reporter.value =~ @secret
        refute reporter.value =~ "\n"
      end
    end

    @tag config: [metadata: [:genserver_state]]
    test "only the listed genserver key is sent", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      crash_genserver()
      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: properties}] = all_captured(supervisor_name)
      refute Map.has_key?(properties, :genserver_last_message)

      unless pre_19?() do
        assert %{genserver_state: %{api_key: @secret}} = properties
      end
    end

    @tag config: [metadata: :all]
    test "state, last message and report text are sent with metadata :all", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      crash_genserver()
      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: properties}] = all_captured(supervisor_name)

      unless pre_19?() do
        assert %{
                 genserver_state: %{api_key: @secret},
                 genserver_last_message: [:run, _fun, @secret],
                 "$exception_list": [_, %{value: value}]
               } = properties

        assert value =~ "Last message"
        assert value =~ @secret
      end
    end

    @tag config: [metadata: [:gen_statem_state, :gen_statem_queue, :gen_statem_postponed]]
    test "listed gen_statem keys are sent, and the report text stays short", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      crash_gen_statem()
      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: properties}] = all_captured(supervisor_name)

      unless pre_19?() do
        assert %{
                 gen_statem_state: [:started, %{api_key: @secret}],
                 gen_statem_queue: [%{call: _, run: _}],
                 gen_statem_postponed: [],
                 "$exception_list": [_, reporter]
               } = properties

        refute reporter.value =~ @secret
      end
    end

    test "task arguments are not sent by default", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      {:ok, supervisor} = Task.Supervisor.start_link()

      supervisor
      |> Task.Supervisor.async_nolink(Kernel, :apply, [fn _ -> raise "oops" end, [@secret]])
      |> Task.yield()

      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: properties}] = all_captured(supervisor_name)
      refute dump(properties) =~ @secret

      unless pre_19?() do
        assert %{"$exception_list": [_, %{type: "Task terminating", value: "Task #PID<" <> _}]} =
                 properties
      end
    end

    defmodule CrashingEventHandler do
      @behaviour :gen_event

      @impl :gen_event
      def init(state), do: {:ok, state}

      @impl :gen_event
      def handle_event({:run, fun}, _state), do: fun.()

      @impl :gen_event
      def handle_call(_request, state), do: {:ok, :ok, state}
    end

    defmodule SupervisedWorker do
      def start_link(callers, state) do
        # The supervisor logs from the process that calls this function.
        Process.put(:"$callers", callers)
        GenServer.start_link(LoggerHandlerKit.GenServer, {callers, state})
      end
    end

    defp start_supervised_worker do
      callers = [self() | Process.get(:"$callers") || []]

      child = %{
        id: :worker,
        restart: :temporary,
        start: {SupervisedWorker, :start_link, [callers, %{api_key: @secret}]}
      }

      {:ok, supervisor} = Supervisor.start_link([child], strategy: :one_for_one)
      [{:worker, worker, _, _}] = Supervisor.which_children(supervisor)
      worker
    end

    test "gen_event handler state and last message are not sent by default", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      callers = [self() | Process.get(:"$callers") || []]
      {:ok, manager} = :gen_event.start()
      :ok = :gen_event.add_handler(manager, CrashingEventHandler, %{api_key: @secret})

      :gen_event.notify(
        manager,
        {:run,
         fn ->
           Process.put(:"$callers", callers)
           raise "oops"
         end}
      )

      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: properties}] = all_captured(supervisor_name)
      refute dump(properties) =~ @secret

      unless pre_19?() do
        assert %{"$exception_list": [%{type: "RuntimeError"}, %{value: value}]} = properties
        assert value =~ ~r/^:gen_event handler .+ terminating$/
      end
    end

    test "arguments of a failed call are not sent in the exit reason by default", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      {:ok, pid} = LoggerHandlerKit.GenServer.start(%{api_key: @secret})
      {:ok, supervisor} = Task.Supervisor.start_link()

      # The test server has no clause for this message. The task then exits
      # with the server's stack trace, which holds the callback arguments.
      supervisor
      |> Task.Supervisor.async_nolink(fn -> GenServer.call(pid, {:token, @secret}) end)
      |> Task.yield()

      LoggerHandlerKit.Assert.assert_logged(ref)
      LoggerHandlerKit.Assert.assert_logged(ref)

      events = all_captured(supervisor_name)
      assert length(events) == 2
      refute dump(events) =~ @secret

      exits =
        for %{properties: %{"$exception_list": list}} <- events,
            %{type: "** (exit) " <> _} = entry <- list,
            do: entry

      assert [%{type: "** (exit) exited in: GenServer.call/3", value: value}] = exits
      assert value =~ "exited in: GenServer.call/3"
      assert value =~ "(FunctionClauseError) no function clause matching"
      assert value =~ "LoggerHandlerKit.GenServer.handle_call/3"
    end

    test "arguments of a timed out call are not sent by default", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      {:ok, pid} = LoggerHandlerKit.GenServer.start(nil)
      {:ok, supervisor} = Task.Supervisor.start_link()

      supervisor
      |> Task.Supervisor.async_nolink(fn -> GenServer.call(pid, {:token, @secret}, 0) end)
      |> Task.yield()

      LoggerHandlerKit.Assert.assert_logged(ref)

      events = all_captured(supervisor_name)
      refute dump(events) =~ @secret

      assert Enum.any?(events, fn %{properties: %{"$exception_list": [first | _]}} ->
               first.type == "** (exit) exited in: GenServer.call/3" and
                 first.value == "exited in: GenServer.call/3\n    ** (EXIT) time out"
             end)
    end

    test "a bad return value is not sent by default", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      {:ok, pid} = LoggerHandlerKit.GenServer.start(%{api_key: @secret})

      try do
        GenServer.call(pid, {:run, fn state -> {:oops, state} end})
      catch
        :exit, _ -> :ok
      end

      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: properties}] = all_captured(supervisor_name)
      refute dump(properties) =~ @secret

      assert %{"$exception_list": [%{type: "** (exit) bad return value", value: value} | _]} =
               properties

      assert value == "bad return value"
    end

    @tag config: [metadata: :all]
    test "exit reasons are sent in full with metadata :all", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      {:ok, pid} = LoggerHandlerKit.GenServer.start(%{api_key: @secret})

      try do
        GenServer.call(pid, {:run, fn state -> {:oops, state} end})
      catch
        :exit, _ -> :ok
      end

      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: %{"$exception_list": [%{value: value} | _]}}] =
               all_captured(supervisor_name)

      assert value =~ "bad return value: {:oops, %{api_key: #{inspect(@secret)}}}"
    end

    @tag handle_sasl_reports: true
    test "child start arguments are not sent in supervisor reports by default", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      # Initializes key ownership, so that events captured from the supervisor
      # process are attributed to this test.
      all_captured(supervisor_name)
      worker = start_supervised_worker()
      monitor = Process.monitor(worker)
      Process.exit(worker, :kill)
      assert_receive {:DOWN, ^monitor, _, _, _}

      # One report for the started child, one for the killed child.
      LoggerHandlerKit.Assert.assert_logged(ref)
      LoggerHandlerKit.Assert.assert_logged(ref)

      events = all_captured(supervisor_name)
      assert length(events) == 2
      refute dump(events) =~ @secret

      values = for %{properties: %{"$exception_list": [%{value: value}]}} <- events, do: value
      assert Enum.any?(values, &(&1 =~ ~r/\AChild :worker of Supervisor .+ started\nPid: /))

      # Older Elixir versions hand the report over as text, which is cut
      # before the exit reason.
      terminated =
        if pre_19?(),
          do: ~r/^Child :worker of Supervisor .+ terminated$/,
          else: ~r/^Child :worker of Supervisor .+ terminated\n\*\* \(exit\) killed/

      assert Enum.any?(values, &(&1 =~ terminated))
    end

    @tag handle_sasl_reports: true
    test "exit reason and start arguments are not sent when the supervisor report arrives as text",
         %{
           handler_ref: ref,
           config: %{supervisor_name: supervisor_name}
         } do
      # On Elixir < 1.19 the Logger translator hands the report over as text.
      # Uses :logger.log/3 because the Elixir Logger API always prepends
      # :elixir to the domain.
      text =
        "Child :worker of Supervisor #PID<0.123.0> (Supervisor.Default) terminated\n" <>
          "** (exit) bad return value: {:oops, %{api_key: #{inspect(@secret)}}}\n" <>
          "Pid: #PID<0.124.0>\n" <>
          "Start Call: Worker.start_link(%{api_key: #{inspect(@secret)}})\nRestart: :temporary"

      :logger.log(:error, text, %{mfa: {:supervisor, :do_restart, 3}, domain: [:otp, :sasl]})
      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: %{"$exception_list": [%{value: value}]} = properties}] =
               all_captured(supervisor_name)

      refute dump(properties) =~ @secret
      assert value == "Child :worker of Supervisor #PID<0.123.0> (Supervisor.Default) terminated"
    end

    @tag handle_sasl_reports: true
    @tag config: [metadata: :all]
    test "supervisor reports are sent in full with metadata :all", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      start_supervised_worker()
      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: %{"$exception_list": [%{value: value}]}}] =
               all_captured(supervisor_name)

      assert value =~ "Start Call: "
      assert value =~ @secret
    end

    @tag handle_sasl_reports: true
    test "process dictionary and mailbox are not sent by default", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      callers = [self() | Process.get(:"$callers") || []]

      pid =
        :proc_lib.spawn(fn ->
          Process.put(:"$callers", callers)
          Process.put(:db_password, @secret)
          send(self(), {:token, @secret})
          raise "oops"
        end)

      monitor = Process.monitor(pid)
      assert_receive {:DOWN, ^monitor, _, _, _}
      LoggerHandlerKit.Assert.assert_logged(ref)

      assert [%{properties: properties}] = all_captured(supervisor_name)
      refute dump(properties) =~ @secret

      unless pre_19?() do
        assert %{
                 "$exception_list": [
                   _,
                   %{type: "Process terminating", value: "Process #PID<" <> _}
                 ]
               } = properties
      end
    end

    for {name, reason} <- [
          {"stack trace", {:bad_data, ["a" | "b"]}},
          {"call arguments", {:timeout, {GenServer, :call, [:a | :b]}}},
          {"frame arguments", {:bad_data, [{Mod, :fun, [:a | :b], []}]}}
        ] do
      @reason reason
      test "an exit reason with an improper list in its #{name} is captured", %{
        handler_id: handler_id,
        handler_ref: ref,
        config: %{supervisor_name: supervisor_name}
      } do
        {:ok, supervisor} = Task.Supervisor.start_link()

        supervisor
        |> Task.Supervisor.async_nolink(fn -> exit(@reason) end)
        |> Task.yield()

        LoggerHandlerKit.Assert.assert_logged(ref)

        assert {:ok, _} = :logger.get_handler_config(handler_id)

        assert [%{properties: %{"$exception_list": [%{type: "** (exit) " <> _} | _]}}] =
                 all_captured(supervisor_name)
      end
    end

    test "the name of a called server is sent when it is an atom", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      {:ok, supervisor} = Task.Supervisor.start_link()

      supervisor
      |> Task.Supervisor.async_nolink(fn -> GenServer.call(MyApp.Missing, {:token, @secret}) end)
      |> Task.yield()

      LoggerHandlerKit.Assert.assert_logged(ref)

      events = all_captured(supervisor_name)
      refute dump(events) =~ @secret

      assert [%{properties: %{"$exception_list": [first | _]}}] = events
      assert first.type == "** (exit) exited in: GenServer.call(MyApp.Missing, ...)"

      assert first.value ==
               "exited in: GenServer.call(MyApp.Missing, ...)\n    ** (EXIT) no process: " <>
                 "the process is not alive or there's no process currently associated " <>
                 "with the given name, possibly because its application isn't started"
    end

    test "gen_statem bad return data is not sent by default", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      {:ok, pid} = LoggerHandlerKit.GenStatem.start(nil)
      {:ok, supervisor} = Task.Supervisor.start_link()
      secret = @secret

      supervisor
      |> Task.Supervisor.async_nolink(fn ->
        :gen_statem.call(pid, {:run, fn -> {:oops, %{api_key: secret}} end})
      end)
      |> Task.yield()

      LoggerHandlerKit.Assert.assert_logged(ref)
      LoggerHandlerKit.Assert.assert_logged(ref)

      events = all_captured(supervisor_name)
      assert length(events) == 2
      refute dump(events) =~ @secret

      types = for %{properties: %{"$exception_list": [first | _]}} <- events, do: first.type
      assert "** (exit) bad_return_from_state_function" in types
    end

    @tag handle_sasl_reports: true
    test "the exit reason in a supervisor report does not send the state", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      all_captured(supervisor_name)
      worker = start_supervised_worker()
      LoggerHandlerKit.Assert.assert_logged(ref)

      try do
        GenServer.call(worker, {:run, fn state -> {:oops, state} end})
      catch
        :exit, _ -> :ok
      end

      # The server's crash report, its process crash report and the
      # supervisor's report.
      LoggerHandlerKit.Assert.assert_logged(ref)
      LoggerHandlerKit.Assert.assert_logged(ref)
      LoggerHandlerKit.Assert.assert_logged(ref)

      events = all_captured(supervisor_name)
      assert length(events) == 4
      refute dump(events) =~ @secret

      values = for %{properties: %{"$exception_list": [%{value: value}]}} <- events, do: value

      unless pre_19?() do
        assert Enum.any?(
                 values,
                 &(&1 =~
                     ~r/^Child :worker of Supervisor .+ terminated\n\*\* \(exit\) bad return value\nPid: /)
               )
      end
    end

    @tag handle_sasl_reports: true
    test "the stack trace in a supervisor report does not send the state", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      all_captured(supervisor_name)
      worker = start_supervised_worker()
      LoggerHandlerKit.Assert.assert_logged(ref)

      try do
        GenServer.call(worker, {:token, :no_clause})
      catch
        :exit, _ -> :ok
      end

      LoggerHandlerKit.Assert.assert_logged(ref)
      LoggerHandlerKit.Assert.assert_logged(ref)
      LoggerHandlerKit.Assert.assert_logged(ref)

      events = all_captured(supervisor_name)
      assert length(events) == 4
      refute dump(events) =~ @secret
    end

    @tag handle_sasl_reports: true
    test "gen_statem bad return data is not sent in the process crash report", %{
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      all_captured(supervisor_name)
      {:ok, pid} = LoggerHandlerKit.GenStatem.start(nil)

      try do
        :gen_statem.call(pid, {:run, fn -> {:oops, %{api_key: @secret}} end})
      catch
        :exit, _ -> :ok
      end

      LoggerHandlerKit.Assert.assert_logged(ref)
      LoggerHandlerKit.Assert.assert_logged(ref)

      events = all_captured(supervisor_name)
      assert length(events) == 2
      refute dump(events) =~ @secret

      assert Enum.any?(events, fn %{properties: %{"$exception_list": [first | _]}} ->
               first.type == "ErlangError" and
                 first.value == "Erlang error: :bad_return_from_state_function"
             end)
    end

    defmodule FailingStart do
      def start_link(callers, kind, secret) do
        # The supervisor logs from the process that calls this function.
        Process.put(:"$callers", callers)
        fail(kind, secret)
      end

      defp fail(:raise, secret), do: String.to_existing_atom({:token, secret})
      defp fail(:exit, secret), do: exit({:bad_return_value, secret})
    end

    for {kind, expected} <- [
          {:raise, "an exception was raised:"},
          {:exit, "bad return value"}
        ] do
      @kind kind
      @expected expected
      @tag handle_sasl_reports: true
      test "a start function that fails with #{kind} does not send its arguments", %{
        handler_ref: ref,
        config: %{supervisor_name: supervisor_name}
      } do
        all_captured(supervisor_name)
        Process.flag(:trap_exit, true)
        callers = [self() | Process.get(:"$callers") || []]
        child = %{id: :worker, start: {FailingStart, :start_link, [callers, @kind, @secret]}}

        assert {:error, _} = Supervisor.start_link([child], strategy: :one_for_one)
        LoggerHandlerKit.Assert.assert_logged(ref)

        assert [%{properties: %{"$exception_list": [%{value: value}]}} = event] =
                 all_captured(supervisor_name)

        refute dump(event) =~ @secret
        assert value =~ "failed to start"

        unless pre_19?() do
          assert value =~ "\n** (exit) " <> @expected
        end
      end
    end

    for {reason, expected} <- [
          {{:bad_return, {MyApp.Sup, :init, {:error, @secret}}},
           "MyApp.Sup.init/1 returned a bad value"},
          {{:bad_start_spec, [@secret]}, "bad child specification, invalid children"},
          {{:start_spec, {:invalid_mfa, {MyApp.Worker, :start_link, {:key, @secret}}}},
           "bad child specification, invalid mfa"},
          {{:start_spec, @secret}, "bad child specification"}
        ] do
      @reason reason
      @expected expected
      test "supervisor exit reason #{inspect(elem(reason, 0))} is sent as #{inspect(expected)}",
           %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
        {:ok, supervisor} = Task.Supervisor.start_link()

        supervisor
        |> Task.Supervisor.async_nolink(fn -> exit(@reason) end)
        |> Task.yield()

        LoggerHandlerKit.Assert.assert_logged(ref)

        assert [%{properties: %{"$exception_list": [first | _]}}] =
                 events = all_captured(supervisor_name)

        refute dump(events) =~ @secret
        assert first.type == "** (exit) " <> @expected
        assert first.value == @expected
      end
    end

    test "crash and supervisor reports are not sent in full without a translator", %{
      handler_id: handler_id,
      handler_ref: ref,
      config: %{supervisor_name: supervisor_name}
    } do
      :ok = :logger.remove_handler_filter(handler_id, :logger_translator)

      for label <- [
            {:gen_server, :terminate},
            {:gen_event, :terminate},
            {:supervisor, :child_terminated}
          ] do
        :logger.log(:error, %{label: label, state: @secret}, %{
          report_cb: fn _report, _config -> "" end
        })

        LoggerHandlerKit.Assert.assert_logged(ref)
      end

      events = all_captured(supervisor_name)
      refute dump(events) =~ @secret

      entries = for %{properties: %{"$exception_list": [e]}} <- events, do: {e.type, e.value}

      assert Enum.sort(entries) == [
               {"GenServer terminating", "GenServer terminating"},
               {"{:gen_event, :terminate}", "{:gen_event, :terminate}"},
               {"{:supervisor, :child_terminated}", "{:supervisor, :child_terminated}"}
             ]
    end
  end

  test "gen_state_m crash exception", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    LoggerHandlerKit.Act.gen_statem_crash(:exception)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "RuntimeError",
                     value: "oops",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       frames: [
                         %{
                           function: ":proc_lib.init_p_do_apply/3",
                           module: ":proc_lib",
                           filename: "proc_lib.erl",
                           in_app: false,
                           lineno: _,
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           function: ":gen_statem.loop_state_callback/11",
                           module: ":gen_statem",
                           filename: "gen_statem.erl",
                           in_app: false,
                           lineno: _,
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.gen_statem_crash/1",
                           module: "LoggerHandlerKit.Act",
                           filename: "lib/logger_handler_kit/act.ex",
                           in_app: false,
                           lineno: _,
                           platform: "custom",
                           lang: "elixir"
                         }
                       ],
                       type: "raw"
                     }
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 gen_statem_name: "#PID<" <> _,
                 gen_statem_client: "#PID<" <> _,
                 gen_statem_process_label: :undefined,
                 gen_statem_callback_mode: :state_functions,
                 gen_statem_state_enter: false,
                 "$exception_list": [
                   %{
                     type: "RuntimeError",
                     value: "oops",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       frames: [
                         %{
                           function: ":proc_lib.init_p_do_apply/3",
                           module: ":proc_lib",
                           filename: "proc_lib.erl",
                           in_app: false,
                           lineno: _,
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           function: ":gen_statem.loop_state_callback/11",
                           module: ":gen_statem",
                           filename: "gen_statem.erl",
                           in_app: false,
                           lineno: _,
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           function: "anonymous fn/0 in LoggerHandlerKit.Act.gen_statem_crash/1",
                           module: "LoggerHandlerKit.Act",
                           filename: "lib/logger_handler_kit/act.ex",
                           in_app: false,
                           lineno: _,
                           platform: "custom",
                           lang: "elixir"
                         }
                       ],
                       type: "raw"
                     }
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     stacktrace: %{
                       frames: [_ | _] = reporter_frames,
                       type: "raw"
                     },
                     type: ":gen_statem terminating",
                     value: ":gen_statem" <> _
                   }
                 ]
               }
             } = event

      # Canonical bottom-up order: the reporter's call chain ends at the crash
      # site, so these frames are the last three (innermost last).
      assert [
               %{
                 function: "LoggerHandlerKit.Act.gen_statem_crash/1",
                 module: "LoggerHandlerKit.Act",
                 filename: "lib/logger_handler_kit/act.ex"
               },
               %{
                 function: ":gen_statem.call/3",
                 module: ":gen_statem",
                 filename: "gen_statem.erl"
               },
               %{
                 function: ":gen.do_call/4",
                 module: ":gen",
                 filename: "gen.erl"
               }
             ] = Enum.take(reporter_frames, -3)
    end
  end

  test "bare process crash exception", %{
    handler_id: handler_id,
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    # We use this call to initialize key ownership. LoggerHandlerKit will share
    # ownership to PostHog.Ownership server, but the key has to be initialized.
    all_captured(supervisor_name)
    LoggerHandlerKit.Act.bare_process_crash(handler_id, :exception)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             properties: %{
               "$exception_list": [
                 %{
                   type: "RuntimeError",
                   value: "oops",
                   mechanism: %{handled: false, type: "generic"},
                   stacktrace: %{
                     frames: [
                       %{
                         filename: "lib/logger_handler_kit/act.ex",
                         function: "anonymous fn/0 in LoggerHandlerKit.Act.bare_process_crash/2",
                         in_app: false,
                         lineno: _,
                         module: "LoggerHandlerKit.Act",
                         platform: "custom",
                         lang: "elixir"
                       }
                     ],
                     type: "raw"
                   }
                 }
               ]
             }
           } = event
  end

  test "bare process crash throw", %{
    handler_id: handler_id,
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    # We use this call to initialize key ownership. LoggerHandlerKit will share
    # ownership to PostHog.Ownership server, but the key has to be initialized.
    all_captured(supervisor_name)
    LoggerHandlerKit.Act.bare_process_crash(handler_id, :throw)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             properties: %{
               "$exception_list": [
                 %{
                   type: "ErlangError",
                   value: "Erlang error: {:nocatch, \"catch!\"}",
                   mechanism: %{handled: false, type: "generic"},
                   stacktrace: %{
                     frames: [
                       %{
                         filename: "lib/logger_handler_kit/act.ex",
                         function: "anonymous fn/0 in LoggerHandlerKit.Act.bare_process_crash/2",
                         in_app: false,
                         lineno: _,
                         module: "LoggerHandlerKit.Act",
                         platform: "custom",
                         lang: "elixir"
                       }
                     ],
                     type: "raw"
                   }
                 }
               ]
             }
           } = event
  end

  @tag handle_sasl_reports: true
  test "genserver init crash", %{handler_ref: ref, config: %{supervisor_name: supervisor_name}} do
    LoggerHandlerKit.Act.genserver_init_crash()
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "RuntimeError",
                     value: "oops",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       frames: [
                         %{
                           filename: "proc_lib.erl",
                           function: ":proc_lib.init_p_do_apply/3",
                           in_app: false,
                           lineno: _,
                           module: ":proc_lib",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.init_it/6",
                           in_app: false,
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.init_it/2",
                           in_app: false,
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "lib/logger_handler_kit/act.ex",
                           function:
                             "anonymous fn/0 in LoggerHandlerKit.Act.genserver_init_crash/0",
                           in_app: false,
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ],
                       type: "raw"
                     }
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "RuntimeError",
                     value: "oops",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       frames: [
                         %{
                           filename: "proc_lib.erl",
                           function: ":proc_lib.init_p_do_apply/3",
                           in_app: false,
                           lineno: _,
                           module: ":proc_lib",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.init_it/6",
                           in_app: false,
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "gen_server.erl",
                           function: ":gen_server.init_it/2",
                           in_app: false,
                           lineno: _,
                           module: ":gen_server",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "lib/logger_handler_kit/act.ex",
                           function:
                             "anonymous fn/0 in LoggerHandlerKit.Act.genserver_init_crash/0",
                           in_app: false,
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ],
                       type: "raw"
                     }
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "Process terminating",
                     value: "Process" <> _
                   }
                 ]
               }
             } = event
    end
  end

  @tag handle_sasl_reports: true
  test "proc_lib crash exception", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    LoggerHandlerKit.Act.proc_lib_crash(:exception)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "RuntimeError",
                     value: "oops",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       frames: [
                         %{
                           filename: "proc_lib.erl",
                           function: ":proc_lib.init_p/3",
                           in_app: false,
                           lineno: _,
                           module: ":proc_lib",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/1 in LoggerHandlerKit.Act.proc_lib_crash/1",
                           in_app: false,
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ],
                       type: "raw"
                     }
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "RuntimeError",
                     value: "oops",
                     mechanism: %{handled: false, type: "generic"},
                     stacktrace: %{
                       frames: [
                         %{
                           filename: "proc_lib.erl",
                           function: ":proc_lib.init_p/3",
                           in_app: false,
                           lineno: _,
                           module: ":proc_lib",
                           platform: "custom",
                           lang: "elixir"
                         },
                         %{
                           filename: "lib/logger_handler_kit/act.ex",
                           function: "anonymous fn/1 in LoggerHandlerKit.Act.proc_lib_crash/1",
                           in_app: false,
                           lineno: _,
                           module: "LoggerHandlerKit.Act",
                           platform: "custom",
                           lang: "elixir"
                         }
                       ],
                       type: "raw"
                     }
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "Process terminating",
                     value: "Process" <> _
                   }
                 ]
               }
             } = event
    end
  end

  @tag handle_sasl_reports: true
  test "supervisor progress report failed to start child", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    LoggerHandlerKit.Act.supervisor_progress_report(:failed_to_start_child)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             properties: %{
               "$exception_list": [
                 %{
                   type: "Child :task of Supervisor" <> type_end,
                   value: "Child :task of Supervisor" <> value_end,
                   mechanism: %{handled: true, type: "generic"}
                 }
               ]
             }
           } = event

    assert String.ends_with?(type_end, "failed to start")
    refute value_end =~ "Start Call: "
  end

  @tag handle_sasl_reports: true, config: [capture_level: :debug]
  test "supervisor progress report child started", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    LoggerHandlerKit.Act.supervisor_progress_report(:child_started)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             properties: %{
               "$exception_list": [
                 %{
                   type: "Child :task of Supervisor" <> type_end,
                   value: "Child :task of Supervisor" <> value_end,
                   mechanism: %{handled: true, type: "generic"}
                 }
               ]
             }
           } = event

    assert String.ends_with?(type_end, "started")
    refute value_end =~ "Start Call: "
  end

  @tag handle_sasl_reports: true
  test "supervisor progress report child terminated", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    # We use this call to initialize key ownership. LoggerHandlerKit will share
    # ownership to PostHog.Ownership server, but the key has to be initialized.
    all_captured(supervisor_name)
    LoggerHandlerKit.Act.supervisor_progress_report(:child_terminated)
    LoggerHandlerKit.Assert.assert_logged(ref)
    LoggerHandlerKit.Assert.assert_logged(ref)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [_, _, _] = events = all_captured(supervisor_name)

    for event <- events do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "Child :task of Supervisor" <> type_end,
                     mechanism: %{handled: true, type: "generic"}
                   }
                 ]
               }
             } = event

      assert Enum.any?([
               String.ends_with?(type_end, "started"),
               String.ends_with?(type_end, "terminated"),
               String.ends_with?(type_end, "caused shutdown")
             ])
    end

    types =
      Enum.map(events, fn %{properties: %{"$exception_list": [%{type: type}]}} -> type end)

    for suffix <- ["started", "terminated", "caused shutdown"] do
      assert Enum.count(types, &String.ends_with?(&1, suffix)) == 1
    end
  end

  @tag config: [metadata: [:extra]]
  test "exports metadata if configured", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    Logger.error("Error with metadata", extra: "Foo", hello: "world")
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             properties: %{
               extra: "Foo",
               "$exception_list": [
                 %{
                   type: "Logger error (" <> _,
                   value: "Error with metadata",
                   mechanism: %{handled: true}
                 }
               ]
             }
           } = event

    refute Map.has_key?(event.properties, :hello)
  end

  @tag config: [metadata: :all]
  test "exports all metadata if configured", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    PostHog.set_context(supervisor_name, %{should: "work"})
    PostHog.set_context(%{shouldnt: "work"})
    Logger.metadata(foo: "bar")
    Logger.error("Error with metadata", hello: "world")
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             properties:
               %{
                 hello: "world",
                 foo: "bar",
                 should: "work",
                 "$exception_list": [
                   %{
                     type: "Logger error (" <> _,
                     value: "Error with metadata",
                     mechanism: %{handled: true}
                   }
                 ]
               } = properties
           } = event

    refute Map.has_key?(properties, :shouldnt)
  end

  @tag config: [metadata: :all]
  test "updates file metadata to be a string", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    Logger.error("Error with default metadata")
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [%{properties: %{file: file}}] = all_captured(supervisor_name)
    assert is_binary(file)
  end

  @tag config: [metadata: :all]
  test "noop if file is non chardata", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    Logger.error("Error with default metadata", file: 123)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [%{properties: %{file: 123}}] = all_captured(supervisor_name)
  end

  @tag config: [metadata: [:extra]]
  test "ensures metadata is serializable", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    LoggerHandlerKit.Act.metadata_serialization(:all)
    LoggerHandlerKit.Act.string_message()
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    assert %{
             event: "$exception",
             properties: %{extra: maybe_encoded}
           } = event

    assert %{
             boolean: true,
             string: "hello world",
             binary: "<<1, 2, 3>>",
             atom: :foo,
             integer: 42,
             datetime: ~U[2025-06-01 12:34:56.000Z],
             struct: %{hello: "world"},
             tuple: [:ok, "hello"],
             keyword: %{hello: "world"},
             improper_keyword: "[[:a, 1] | {:b, 2}]",
             fake_keyword: [[:a, 1], [:b, 2, :c]],
             list: [1, 2, 3],
             improper_list: "[1, 2 | 3]",
             map: %{:hello => "world", "foo" => "bar"},
             function: "&LoggerHandlerKit.Act.metadata_serialization/1",
             anonymous_function: "#Function<" <> _,
             pid: "#PID<" <> _,
             ref: "#Reference<" <> _,
             port: "#Port<" <> _
           } = maybe_encoded

    Jason.encode!(maybe_encoded)
  end

  @tag config: [metadata: [:extra]]
  test "purposefully set context is always exported", %{config: config, handler_ref: ref} do
    PostHog.set_context(config.supervisor_name, %{foo: "bar"})
    Logger.error("Error with metadata", hello: "world")
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(config.supervisor_name)

    assert %{
             event: "$exception",
             properties: %{
               foo: "bar",
               "$exception_list": [
                 %{
                   type: "Logger error (" <> _,
                   value: "Error with metadata",
                   mechanism: %{handled: true, type: "generic"}
                 }
               ]
             }
           } = event
  end

  test "erlang frames in stacktrace", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    {:ok, _pid} = Task.start(fn -> :erlang.system_time(:foo) end)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "ArgumentError",
                     value:
                       "errors were found at the given arguments:\n\n  * 1st argument: invalid time unit\n",
                     stacktrace: %{
                       type: "raw",
                       frames: [_ | _] = frames
                     },
                     mechanism: %{type: "generic", handled: false}
                   }
                 ]
               }
             } = event

      # Crash site (innermost frame) is last in canonical bottom-up order.
      assert %{
               filename: "",
               function: ":erlang.system_time/1",
               in_app: false,
               lineno: nil,
               module: ":erlang",
               platform: "custom",
               lang: "elixir"
             } = List.last(frames)
    else
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "ArgumentError",
                     value:
                       "errors were found at the given arguments:\n\n  * 1st argument: invalid time unit\n",
                     stacktrace: %{
                       type: "raw",
                       frames: [_ | _] = frames
                     },
                     mechanism: %{type: "generic", handled: false}
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "Task terminating"
                   }
                 ]
               }
             } = event

      # Crash site (innermost frame) is last in canonical bottom-up order.
      assert %{
               filename: "",
               function: ":erlang.system_time/1",
               in_app: false,
               lineno: nil,
               module: ":erlang",
               platform: "custom",
               lang: "elixir"
             } = List.last(frames)
    end
  end

  test "anonymous function in stacktrace", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    {:ok, _pid} = Task.start(fn -> Enum.map([:foo], fn :bar -> :ok end) end)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "FunctionClauseError",
                     value:
                       "no function clause matching in anonymous fn/1 in PostHog.HandlerTest.\"test anonymous function in stacktrace\"/1",
                     stacktrace: %{
                       type: "raw",
                       frames: [_ | _] = frames
                     },
                     mechanism: %{type: "generic", handled: false}
                   }
                 ]
               }
             } = event

      # Crash site (innermost frame) is last in canonical bottom-up order.
      assert %{
               function:
                 "anonymous fn/1 in PostHog.HandlerTest.\"test anonymous function in stacktrace\"/1",
               platform: "custom",
               lang: "elixir"
             } = List.last(frames)
    else
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     type: "FunctionClauseError",
                     value:
                       "no function clause matching in anonymous fn/1 in PostHog.HandlerTest.\"test anonymous function in stacktrace\"/1",
                     stacktrace: %{
                       type: "raw",
                       frames: [_ | _] = frames
                     },
                     mechanism: %{type: "generic", handled: false}
                   },
                   %{
                     mechanism: %{handled: true, type: "generic"},
                     type: "Task terminating"
                   }
                 ]
               }
             } = event

      # Crash site (innermost frame) is last in canonical bottom-up order.
      assert %{
               function:
                 "anonymous fn/1 in PostHog.HandlerTest.\"test anonymous function in stacktrace\"/1",
               platform: "custom",
               lang: "elixir"
             } = List.last(frames)
    end
  end

  @tag config: [in_app_otp_apps: [:logger_handler_kit]]
  test "marks in_app frames as such", %{
    handler_ref: ref,
    config: %{supervisor_name: supervisor_name}
  } do
    LoggerHandlerKit.Act.task_error(:exception)
    LoggerHandlerKit.Assert.assert_logged(ref)

    assert [event] = all_captured(supervisor_name)

    if pre_19?() do
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           in_app: false,
                           module: "Task.Supervised"
                         },
                         %{
                           in_app: true,
                           module: "LoggerHandlerKit.Act"
                         }
                       ]
                     }
                   }
                 ]
               }
             } = event
    else
      assert %{
               event: "$exception",
               properties: %{
                 "$exception_list": [
                   %{
                     stacktrace: %{
                       type: "raw",
                       frames: [
                         %{
                           in_app: false,
                           module: "Task.Supervised"
                         },
                         %{
                           in_app: true,
                           module: "LoggerHandlerKit.Act"
                         }
                       ]
                     }
                   },
                   _
                 ]
               }
             } = event
    end
  end
end
