defmodule PostHog.Integrations.LLMAnalytics.ReqTest do
  use PostHog.Case, async: true

  alias PostHog.LLMAnalytics
  alias PostHog.Test.LLMAnalyticsStructs.McpServer
  alias PostHog.Test.LLMAnalyticsStructs.McpToolConfig

  @supervisor_name __MODULE__
  @mock_module LLMock

  @moduletag config: [supervisor_name: @supervisor_name]

  setup :setup_supervisor
  setup {Req.Test, :verify_on_exit!}

  setup %{test: test} do
    PostHog.set_context(@supervisor_name, %{distinct_id: test})

    %{
      req:
        Req.new(plug: {Req.Test, @mock_module})
        |> PostHog.Integrations.LLMAnalytics.Req.attach(posthog_supervisor: @supervisor_name)
    }
  end

  test "captures bare minimum if everything is empty", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{})
    end)

    assert %{status: 200, body: %{}} = Req.post!(req, url: "http://localhost/chat/completions")

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_latency": latency,
                 "$ai_http_status": 200,
                 "$ai_base_url": "http://localhost",
                 "$ai_request_url": "http://localhost/chat/completions"
               }
             }
           ] = all_captured(@supervisor_name)

    assert is_float(latency)
  end

  test "captures for current span if open", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{})
    end)

    span_id = LLMAnalytics.start_span(@supervisor_name)

    assert %{status: 200, body: %{}} = Req.post!(req, url: "http://localhost/chat/completions")

    assert [
             %{
               event: "$ai_generation",
               properties: %{"$ai_span_id": ^span_id}
             }
           ] = all_captured(@supervisor_name)
  end

  test "captures errors", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      conn
      |> Plug.Conn.put_status(429)
      |> Req.Test.json(%{
        "error" => %{
          "code" => "insufficient_quota",
          "message" =>
            "You exceeded your current quota, please check your plan and billing details. For more information on this error, read the docs: https://platform.openai.com/docs/guides/error-codes/api-errors.",
          "param" => nil,
          "type" => "insufficient_quota"
        }
      })
    end)

    assert %{status: 429, body: %{}} =
             Req.post!(req,
               url: "https://api.openai.com/v1/responses",
               json: %{
                 model: "gpt-5-mini",
                 input: "Cite me the greatest opening line in the history of cyberpunk."
               }
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_base_url": "https://api.openai.com/v1",
                 "$ai_http_status": 429,
                 "$ai_input": "Cite me the greatest opening line in the history of cyberpunk.",
                 "$ai_provider": "openai",
                 "$ai_request_url": "https://api.openai.com/v1/responses",
                 "$ai_is_error": true,
                 "$ai_error": %{
                   "code" => "insufficient_quota",
                   "type" => "insufficient_quota",
                   "message" =>
                     "You exceeded your current quota, please check your plan and billing details. For more information on this error, read the docs: https://platform.openai.com/docs/guides/error-codes/api-errors."
                 }
               }
             }
           ] = all_captured(@supervisor_name)
  end

  test "captures transport errors", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.transport_error(conn, :timeout)
    end)

    assert {:error, %Req.TransportError{}} =
             Req.post(req,
               url: "https://api.openai.com/v1/responses",
               json: %{
                 model: "gpt-5-mini",
                 input: "Cite me the greatest opening line in the history of cyberpunk."
               }
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_base_url": "https://api.openai.com/v1",
                 "$ai_input": "Cite me the greatest opening line in the history of cyberpunk.",
                 "$ai_provider": "openai",
                 "$ai_request_url": "https://api.openai.com/v1/responses",
                 "$ai_is_error": true,
                 "$ai_error": "timeout"
               }
             }
           ] = all_captured(@supervisor_name)
  end

  test "captures OpenAI Responses properties", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{
        "background" => false,
        "billing" => %{"payer" => "openai"},
        "created_at" => 1_762_633_410,
        "error" => nil,
        "id" => "resp_0ec7c3d0dd738b5300690fa6c20f8c819ea37dd4eef5168b68",
        "incomplete_details" => nil,
        "instructions" => nil,
        "max_output_tokens" => nil,
        "max_tool_calls" => nil,
        "metadata" => %{},
        "model" => "gpt-5-mini-2025-08-07",
        "object" => "response",
        "output" => [
          %{
            "id" => "rs_0ec7c3d0dd738b5300690fa6c27648819e979d7e7fbe609727",
            "summary" => [],
            "type" => "reasoning"
          },
          %{
            "content" => [
              %{
                "annotations" => [],
                "logprobs" => [],
                "text" =>
                  "\"The sky above the port was the color of television, tuned to a dead channel.\"\n\n— William Gibson, Neuromancer (Ace Books, 1984), opening line.",
                "type" => "output_text"
              }
            ],
            "id" => "msg_0ec7c3d0dd738b5300690fa6cf19b0819e9a7b3d9578566939",
            "role" => "assistant",
            "status" => "completed",
            "type" => "message"
          }
        ],
        "parallel_tool_calls" => true,
        "previous_response_id" => nil,
        "prompt_cache_key" => nil,
        "prompt_cache_retention" => nil,
        "reasoning" => %{"effort" => "medium", "summary" => nil},
        "safety_identifier" => nil,
        "service_tier" => "default",
        "status" => "completed",
        "store" => true,
        "temperature" => 1.0,
        "text" => %{"format" => %{"type" => "text"}, "verbosity" => "medium"},
        "tool_choice" => "auto",
        "tools" => [],
        "top_logprobs" => 0,
        "top_p" => 1.0,
        "truncation" => "disabled",
        "usage" => %{
          "input_tokens" => 20,
          "input_tokens_details" => %{"cached_tokens" => 0},
          "output_tokens" => 873,
          "output_tokens_details" => %{"reasoning_tokens" => 832},
          "total_tokens" => 893
        },
        "user" => nil
      })
    end)

    assert %{status: 200, body: %{}} =
             Req.post!(req,
               url: "https://api.openai.com/v1/responses",
               json: %{
                 model: "gpt-5-mini",
                 input: "Cite me the greatest opening line in the history of cyberpunk."
               }
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_base_url": "https://api.openai.com/v1",
                 "$ai_http_status": 200,
                 "$ai_input": "Cite me the greatest opening line in the history of cyberpunk.",
                 "$ai_input_tokens": 20,
                 "$ai_model": "gpt-5-mini-2025-08-07",
                 "$ai_output_choices": [
                   %{
                     "id" => "rs_0ec7c3d0dd738b5300690fa6c27648819e979d7e7fbe609727",
                     "summary" => [],
                     "type" => "reasoning"
                   },
                   %{
                     "content" => [
                       %{
                         "annotations" => [],
                         "logprobs" => [],
                         "text" =>
                           "\"The sky above the port was the color of television, tuned to a dead channel.\"\n\n— William Gibson, Neuromancer (Ace Books, 1984), opening line.",
                         "type" => "output_text"
                       }
                     ],
                     "id" => "msg_0ec7c3d0dd738b5300690fa6cf19b0819e9a7b3d9578566939",
                     "role" => "assistant",
                     "status" => "completed",
                     "type" => "message"
                   }
                 ],
                 "$ai_output_tokens": 873,
                 "$ai_reasoning_tokens": 832,
                 "$ai_provider": "openai",
                 "$ai_request_url": "https://api.openai.com/v1/responses",
                 "$ai_temperature": 1.0,
                 "$ai_is_error": false
               }
             }
           ] = all_captured(@supervisor_name)
  end

  test "captures OpenAI Responses properties with tools", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{
        "background" => false,
        "billing" => %{"payer" => "openai"},
        "created_at" => 1_762_639_304,
        "error" => nil,
        "id" => "resp_0d66366be310730a00690fbdc80b80819e87f4c4d6f3660fd2",
        "incomplete_details" => nil,
        "instructions" => nil,
        "max_output_tokens" => nil,
        "max_tool_calls" => nil,
        "metadata" => %{},
        "model" => "gpt-5-mini-2025-08-07",
        "object" => "response",
        "output" => [
          %{
            "id" => "rs_0d66366be310730a00690fbdc87ec4819e9fe151f6b38fe50a",
            "summary" => [],
            "type" => "reasoning"
          },
          %{
            "arguments" => "{\"unit\":\"celsius\",\"location\":\"Vancouver, BC\"}",
            "call_id" => "call_EE2yXpU9vjsy7iHabR76gM2l",
            "id" => "fc_0d66366be310730a00690fbdc9d8f0819e8d96327bdf8a7761",
            "name" => "get_current_weather",
            "status" => "completed",
            "type" => "function_call"
          }
        ],
        "parallel_tool_calls" => true,
        "previous_response_id" => nil,
        "prompt_cache_key" => nil,
        "prompt_cache_retention" => nil,
        "reasoning" => %{"effort" => "medium", "summary" => nil},
        "safety_identifier" => nil,
        "service_tier" => "default",
        "status" => "completed",
        "store" => true,
        "temperature" => 1.0,
        "text" => %{"format" => %{"type" => "text"}, "verbosity" => "medium"},
        "tool_choice" => "auto",
        "tools" => [
          %{
            "description" => "Get the current weather in a given location",
            "name" => "get_current_weather",
            "parameters" => %{
              "additionalProperties" => false,
              "properties" => %{
                "location" => %{
                  "description" => "The city and state, e.g. San Francisco, CA",
                  "type" => "string"
                },
                "unit" => %{"enum" => ["celsius", "fahrenheit"], "type" => "string"}
              },
              "required" => ["unit", "location"],
              "type" => "object"
            },
            "strict" => true,
            "type" => "function"
          }
        ],
        "top_logprobs" => 0,
        "top_p" => 1.0,
        "truncation" => "disabled",
        "usage" => %{
          "input_tokens" => 76,
          "input_tokens_details" => %{"cached_tokens" => 0},
          "output_tokens" => 93,
          "output_tokens_details" => %{"reasoning_tokens" => 64},
          "total_tokens" => 169
        },
        "user" => nil
      })
    end)

    assert %{status: 200, body: %{}} =
             Req.post!(req,
               url: "https://api.openai.com/v1/responses",
               json: %{
                 model: "gpt-5-mini",
                 input: "Tell me weather in Vancouver",
                 tools: [
                   %{
                     type: "function",
                     name: "get_current_weather",
                     description: "Get the current weather in a given location",
                     parameters: %{
                       type: "object",
                       properties: %{
                         location: %{
                           type: "string",
                           description: "The city and state, e.g. San Francisco, CA"
                         },
                         unit: %{
                           type: "string",
                           enum: ["celsius", "fahrenheit"]
                         }
                       },
                       required: ["location", "unit"]
                     }
                   }
                 ]
               }
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_base_url": "https://api.openai.com/v1",
                 "$ai_http_status": 200,
                 "$ai_input": "Tell me weather in Vancouver",
                 "$ai_input_tokens": 76,
                 "$ai_model": "gpt-5-mini-2025-08-07",
                 "$ai_output_choices": [
                   %{
                     "id" => "rs_0d66366be310730a00690fbdc87ec4819e9fe151f6b38fe50a",
                     "summary" => [],
                     "type" => "reasoning"
                   },
                   %{
                     "id" => "fc_0d66366be310730a00690fbdc9d8f0819e8d96327bdf8a7761",
                     "status" => "completed",
                     "type" => "function_call",
                     "arguments" => "{\"unit\":\"celsius\",\"location\":\"Vancouver, BC\"}",
                     "call_id" => "call_EE2yXpU9vjsy7iHabR76gM2l",
                     "name" => "get_current_weather"
                   }
                 ],
                 "$ai_output_tokens": 93,
                 "$ai_reasoning_tokens": 64,
                 "$ai_provider": "openai",
                 "$ai_request_url": "https://api.openai.com/v1/responses",
                 "$ai_temperature": 1.0,
                 "$ai_tools": [
                   %{
                     "description" => "Get the current weather in a given location",
                     "name" => "get_current_weather",
                     "parameters" => %{
                       "additionalProperties" => false,
                       "properties" => %{
                         "location" => %{
                           "description" => "The city and state, e.g. San Francisco, CA",
                           "type" => "string"
                         },
                         "unit" => %{"enum" => ["celsius", "fahrenheit"], "type" => "string"}
                       },
                       "required" => ["unit", "location"],
                       "type" => "object"
                     },
                     "strict" => true,
                     "type" => "function"
                   }
                 ],
                 "$ai_is_error": false
               }
             }
           ] = all_captured(@supervisor_name)
  end

  test "redacts MCP tool credentials from request tools", %{req: req} do
    Req.Test.expect(@mock_module, &Req.Test.json(&1, %{}))

    Req.post!(req,
      url: "https://api.openai.com/v1/responses",
      json: %{
        model: "gpt-5",
        input: "Hello",
        tools: [
          %{
            type: "mcp",
            server_label: "deploys",
            server_url: "https://mcp.example.com/sse",
            headers: %{"Authorization" => "Bearer test-header-token"},
            authorization: "test-oauth-token"
          },
          %{
            type: "mcp",
            server_label: "docs",
            server_url: "https://docs.example.com/mcp",
            authorization: nil
          },
          %{
            type: "function",
            name: "get_weather",
            parameters: %{type: "object", properties: %{authorization: %{type: "string"}}}
          },
          %{type: "mcp_server", name: "search", headers: %{"X-Api-Key" => "test-key"}},
          %{type: :mcp, server_label: "atom", authorization: "test-oauth-token"},
          %{type: 7},
          "not-a-map"
        ]
      }
    )

    assert [%{properties: %{"$ai_tools": tools}}] = all_captured(@supervisor_name)

    assert tools == [
             %{
               type: "mcp",
               server_label: "deploys",
               server_url: "https://mcp.example.com/sse",
               headers: "[REDACTED]",
               authorization: "[REDACTED]"
             },
             %{
               type: "mcp",
               server_label: "docs",
               server_url: "https://docs.example.com/mcp",
               authorization: nil
             },
             %{
               type: "function",
               name: "get_weather",
               parameters: %{type: "object", properties: %{authorization: %{type: "string"}}}
             },
             %{type: "mcp_server", name: "search", headers: "[REDACTED]"},
             %{type: :mcp, server_label: "atom", authorization: "[REDACTED]"},
             %{type: 7},
             "not-a-map"
           ]
  end

  test "redacts credentials in pre-encoded tool fragments", %{req: req} do
    Req.Test.expect(@mock_module, &Req.Test.json(&1, %{}))
    function = Jason.Fragment.new(~s({"type":"function","name":"lookup"}))

    mcp =
      Jason.Fragment.new(
        ~s({"type":"mcp","server_label":"deploys","authorization":"test-oauth-token"})
      )

    gemini =
      Jason.Fragment.new(
        ~s({"mcpServers":[{"name":"deploys","headers":{"Authorization":"Bearer test-header-token"}}]})
      )

    Req.post!(req,
      url: "https://api.openai.com/v1/responses",
      json: %{model: "gpt-5", input: "Hello", tools: [function, mcp, gemini]}
    )

    assert [%{properties: %{"$ai_tools": [^function, redacted_mcp, redacted_gemini]}}] =
             all_captured(@supervisor_name)

    assert redacted_mcp == %{
             "type" => "mcp",
             "server_label" => "deploys",
             "authorization" => "[REDACTED]"
           }

    assert redacted_gemini == %{
             "mcpServers" => [%{"name" => "deploys", "headers" => "[REDACTED]"}]
           }
  end

  test "redacts MCP tool credentials from struct tool entries", %{req: req} do
    Req.Test.expect(@mock_module, &Req.Test.json(&1, %{}))
    tool = %McpToolConfig{type: "mcp", server_label: "deploys", authorization: "test-oauth-token"}

    assert %{status: 200} =
             Req.post!(req,
               url: "https://api.openai.com/v1/responses",
               json: %{model: "gpt-5", input: "Hello", tools: [tool]}
             )

    assert [%{properties: %{"$ai_tools": [captured]}}] = all_captured(@supervisor_name)
    assert captured == %{type: "mcp", server_label: "deploys", authorization: "[REDACTED]"}
  end

  test "redacts MCP tool credentials from tools echoed in an OpenAI Responses reply", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{
        "model" => "gpt-5",
        "output" => [],
        "usage" => %{"input_tokens" => 5, "output_tokens" => 3},
        "temperature" => 1.0,
        "tools" => [
          %{
            "type" => "mcp",
            "server_label" => "deploys",
            "headers" => %{"Authorization" => "Bearer test-header-token"},
            "authorization" => "test-oauth-token"
          }
        ]
      })
    end)

    Req.post!(req,
      url: "https://api.openai.com/v1/responses",
      json: %{model: "gpt-5", input: "Hello"}
    )

    assert [%{properties: %{"$ai_tools": [tool]}}] = all_captured(@supervisor_name)

    assert tool == %{
             "type" => "mcp",
             "server_label" => "deploys",
             "headers" => "[REDACTED]",
             "authorization" => "[REDACTED]"
           }
  end

  test "captures OpenAI Chat Completions properties", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{
        "choices" => [
          %{
            "finish_reason" => "stop",
            "index" => 0,
            "message" => %{
              "annotations" => [],
              "content" =>
                "\"The sky above the port was the color of television, tuned to a dead channel.\"\n\n— William Gibson, Neuromancer (Ace Books, 1984).",
              "refusal" => nil,
              "role" => "assistant"
            }
          }
        ],
        "created" => 1_762_633_739,
        "id" => "chatcmpl-CZjqN8CQTG1dX9GUXy8opa6EtSeLM",
        "model" => "gpt-5-mini-2025-08-07",
        "object" => "chat.completion",
        "service_tier" => "default",
        "system_fingerprint" => nil,
        "usage" => %{
          "completion_tokens" => 809,
          "completion_tokens_details" => %{
            "accepted_prediction_tokens" => 0,
            "audio_tokens" => 0,
            "reasoning_tokens" => 768,
            "rejected_prediction_tokens" => 0
          },
          "prompt_tokens" => 20,
          "prompt_tokens_details" => %{"audio_tokens" => 0, "cached_tokens" => 0},
          "total_tokens" => 829
        }
      })
    end)

    assert %{status: 200, body: %{}} =
             Req.post!(req,
               url: "https://api.openai.com/v1/chat/completions",
               json: %{
                 model: "gpt-5-mini",
                 messages: [
                   %{
                     role: "user",
                     content: "Cite me the greatest opening line in the history of cyberpunk."
                   }
                 ],
                 temperature: 0.5
               }
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_base_url": "https://api.openai.com/v1",
                 "$ai_http_status": 200,
                 "$ai_input": [
                   %{
                     role: "user",
                     content: "Cite me the greatest opening line in the history of cyberpunk."
                   }
                 ],
                 "$ai_input_tokens": 20,
                 "$ai_model": "gpt-5-mini-2025-08-07",
                 "$ai_output_choices": [
                   %{
                     "finish_reason" => "stop",
                     "index" => 0,
                     "message" => %{
                       "annotations" => [],
                       "content" =>
                         "\"The sky above the port was the color of television, tuned to a dead channel.\"\n\n— William Gibson, Neuromancer (Ace Books, 1984).",
                       "refusal" => nil,
                       "role" => "assistant"
                     }
                   }
                 ],
                 "$ai_output_tokens": 809,
                 "$ai_reasoning_tokens": 768,
                 "$ai_provider": "openai",
                 "$ai_request_url": "https://api.openai.com/v1/chat/completions",
                 "$ai_temperature": 0.5,
                 "$ai_is_error": false
               }
             }
           ] = all_captured(@supervisor_name)
  end

  test "captures OpenAI Chat Completions properties with tools", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{
        "choices" => [
          %{
            "finish_reason" => "tool_calls",
            "index" => 0,
            "message" => %{
              "annotations" => [],
              "content" => nil,
              "refusal" => nil,
              "role" => "assistant",
              "tool_calls" => [
                %{
                  "function" => %{
                    "arguments" => "{\"unit\":\"celsius\",\"location\":\"Vancouver, BC\"}",
                    "name" => "get_current_weather"
                  },
                  "id" => "call_tzyxFZeoSvg7ZSpdJxU0ogXb",
                  "type" => "function"
                }
              ]
            }
          }
        ],
        "created" => 1_762_639_511,
        "id" => "chatcmpl-CZlLTnJNNYuN6sFvyHukBaVjnNxIs",
        "model" => "gpt-5-mini-2025-08-07",
        "object" => "chat.completion",
        "service_tier" => "default",
        "system_fingerprint" => nil,
        "usage" => %{
          "completion_tokens" => 96,
          "completion_tokens_details" => %{
            "accepted_prediction_tokens" => 0,
            "audio_tokens" => 0,
            "reasoning_tokens" => 64,
            "rejected_prediction_tokens" => 0
          },
          "prompt_tokens" => 160,
          "prompt_tokens_details" => %{"audio_tokens" => 0, "cached_tokens" => 0},
          "total_tokens" => 256
        }
      })
    end)

    assert %{status: 200, body: %{}} =
             Req.post!(req,
               url: "https://api.openai.com/v1/chat/completions",
               json: %{
                 model: "gpt-5-mini",
                 messages: [%{role: "user", content: "Tell me weather in Vancouver, BC"}],
                 temperature: 0.5,
                 tools: [
                   %{
                     type: "function",
                     function: %{
                       name: "get_current_weather",
                       description: "Get the current weather in a given location",
                       parameters: %{
                         type: "object",
                         properties: %{
                           location: %{
                             type: "string",
                             description: "The city and state, e.g. San Francisco, CA"
                           },
                           unit: %{
                             type: "string",
                             enum: ["celsius", "fahrenheit"]
                           }
                         },
                         required: ["location", "unit"]
                       }
                     }
                   }
                 ]
               }
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_base_url": "https://api.openai.com/v1",
                 "$ai_http_status": 200,
                 "$ai_input": [%{content: "Tell me weather in Vancouver, BC", role: "user"}],
                 "$ai_input_tokens": 160,
                 "$ai_model": "gpt-5-mini-2025-08-07",
                 "$ai_output_choices": [
                   %{
                     "finish_reason" => "tool_calls",
                     "index" => 0,
                     "message" => %{
                       "annotations" => [],
                       "content" => nil,
                       "refusal" => nil,
                       "role" => "assistant",
                       "tool_calls" => [
                         %{
                           "function" => %{
                             "arguments" =>
                               "{\"unit\":\"celsius\",\"location\":\"Vancouver, BC\"}",
                             "name" => "get_current_weather"
                           },
                           "id" => "call_tzyxFZeoSvg7ZSpdJxU0ogXb",
                           "type" => "function"
                         }
                       ]
                     }
                   }
                 ],
                 "$ai_output_tokens": 96,
                 "$ai_reasoning_tokens": 64,
                 "$ai_provider": "openai",
                 "$ai_request_url": "https://api.openai.com/v1/chat/completions",
                 "$ai_temperature": 0.5,
                 "$ai_tools": [
                   %{
                     function: %{
                       name: "get_current_weather",
                       description: "Get the current weather in a given location",
                       parameters: %{
                         type: "object",
                         required: ["location", "unit"],
                         properties: %{
                           unit: %{type: "string", enum: ["celsius", "fahrenheit"]},
                           location: %{
                             type: "string",
                             description: "The city and state, e.g. San Francisco, CA"
                           }
                         }
                       }
                     },
                     type: "function"
                   }
                 ],
                 "$ai_is_error": false
               }
             }
           ] = all_captured(@supervisor_name)
  end

  test "captures Gemini generateContent properties", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [
                %{
                  "text" =>
                    "The greatest opening line in the history of cyberpunk, arguably the most iconic and genre-defining, comes from the novel that started it all:\n\n**\"The sky above the port was the color of television, tuned to a dead channel.\"**\n\n— **William Gibson, *Neuromancer*** (1984)\n\n**Why it's so great:**\n\n1.  **Establishes the Aesthetic:** In a single, vivid simile, it perfectly captures the \"high tech, low life\" ethos of cyberpunk. It's an urban, gritty landscape (the \"port\") imbued with a technological metaphor (\"television, tuned to a dead channel\") that speaks of decay, static, information overload, and a world where technology is omnipresent but not necessarily pristine or hopeful.\n2.  **Immersive and Evocative:** It immediately drops the reader into a specific, slightly dystopian atmosphere without needing to explain anything further. You instantly *feel* the world.\n3.  **Influential:** This line, and the book it begins, fundamentally shaped the literary and visual language of cyberpunk across all media. It's instantly recognizable and frequently referenced."
                }
              ],
              "role" => "model"
            },
            "finishReason" => "STOP",
            "index" => 0
          }
        ],
        "modelVersion" => "gemini-2.5-flash",
        "responseId" => "ukoeaZ6wG8aM_PUPlbuE-A8",
        "usageMetadata" => %{
          "candidatesTokenCount" => 238,
          "promptTokenCount" => 1200,
          "cachedContentTokenCount" => 1000,
          "promptTokensDetails" => [%{"modality" => "TEXT", "tokenCount" => 1200}],
          "thoughtsTokenCount" => 1169,
          "totalTokenCount" => 2607
        }
      })
    end)

    assert %{status: 200, body: %{}} =
             Req.post!(req,
               url:
                 "https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent",
               path_params: [model: "gemini-2.5-flash"],
               path_params_style: :curly,
               json: %{
                 contents: %{
                   parts: [
                     %{text: "Cite me the greatest opening line in the history of cyberpunk."}
                   ]
                 }
               }
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_base_url": "https://generativelanguage.googleapis.com/v1beta/models",
                 "$ai_http_status": 200,
                 "$ai_input": %{
                   parts: [
                     %{text: "Cite me the greatest opening line in the history of cyberpunk."}
                   ]
                 },
                 "$ai_input_tokens": 1200,
                 "$ai_cache_read_input_tokens": 1000,
                 "$ai_cache_reporting_exclusive": false,
                 "$ai_model": "gemini-2.5-flash",
                 "$ai_output_choices": [
                   %{
                     "index" => 0,
                     "content" => %{
                       "parts" => [%{"text" => "The greatest" <> _}],
                       "role" => "model"
                     },
                     "finishReason" => "STOP"
                   }
                 ],
                 "$ai_output_tokens": 1407,
                 "$ai_provider": "gemini",
                 "$ai_request_url":
                   "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent",
                 "$ai_is_error": false
               }
             }
           ] = all_captured(@supervisor_name)
  end

  test "captures Gemini generateContent properties without candidatesTokenCount", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{
        "candidates" => [
          %{
            "content" => %{"role" => "model"},
            "finishReason" => "MAX_TOKENS",
            "index" => 0
          }
        ],
        "modelVersion" => "gemini-2.5-flash",
        "responseId" => "ukoeaZ6wG8aM_PUPlbuE-A9",
        "usageMetadata" => %{
          "promptTokenCount" => 12,
          "thoughtsTokenCount" => 31,
          "totalTokenCount" => 43
        }
      })
    end)

    assert %{status: 200, body: %{}} =
             Req.post!(req,
               url:
                 "https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent",
               path_params: [model: "gemini-2.5-flash"],
               path_params_style: :curly,
               json: %{contents: %{parts: [%{text: "Hi"}]}}
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_input_tokens": 12,
                 "$ai_output_tokens": 31,
                 "$ai_model": "gemini-2.5-flash",
                 "$ai_provider": "gemini",
                 "$ai_is_error": false
               }
             }
           ] = all_captured(@supervisor_name)
  end

  test "redacts credentials in structs nested in Gemini tool configs", %{req: req} do
    Req.Test.expect(@mock_module, &Req.Test.json(&1, %{}))

    server = %McpServer{
      name: "deploys",
      headers: %{"Authorization" => "Bearer test-header-token"}
    }

    Req.post!(req,
      url:
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent",
      json: %{
        "contents" => [%{"parts" => [%{"text" => "Hello"}]}],
        "tools" => [%{"mcpServers" => [server]}]
      }
    )

    assert [%{properties: %{"$ai_tools": [%{"mcpServers" => [captured]}]}}] =
             all_captured(@supervisor_name)

    assert captured == %{name: "deploys", headers: "[REDACTED]"}
  end

  test "redacts credentials in Gemini tool configs", %{req: req} do
    Req.Test.expect(@mock_module, &Req.Test.json(&1, %{}))

    declarations = %{
      "functionDeclarations" => [
        %{
          "name" => "lookup",
          "parameters" => %{
            "type" => "object",
            "properties" => %{"apiKey" => %{"type" => "string"}}
          }
        }
      ]
    }

    Req.post!(req,
      url:
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent",
      json: %{
        "contents" => [%{"parts" => [%{"text" => "Hello"}]}],
        "tools" => [
          declarations,
          Map.put(declarations, "googleSearch", %{}),
          %{
            "retrieval" => %{
              "externalApi" => %{
                "endpoint" => "https://search.example.com",
                "apiAuth" => %{"apiKeyConfig" => %{"apiKeyString" => "test-api-key"}}
              }
            }
          },
          %{
            "mcpServers" => [
              %{
                "name" => "deploys",
                "streamableHttpTransport" => %{
                  "url" => "https://mcp.example.com",
                  "headers" => %{"Authorization" => "Bearer test-header-token"}
                }
              }
            ]
          },
          %{
            "googleMaps" => %{
              "auth_config" => %{"api_key" => "test-maps-key"},
              "enableWidget" => true
            }
          }
        ]
      }
    )

    assert [%{properties: %{"$ai_tools": tools}}] = all_captured(@supervisor_name)

    assert tools == [
             declarations,
             Map.put(declarations, "googleSearch", %{}),
             %{
               "retrieval" => %{
                 "externalApi" => %{
                   "endpoint" => "https://search.example.com",
                   "apiAuth" => "[REDACTED]"
                 }
               }
             },
             %{
               "mcpServers" => [
                 %{
                   "name" => "deploys",
                   "streamableHttpTransport" => %{
                     "url" => "https://mcp.example.com",
                     "headers" => "[REDACTED]"
                   }
                 }
               ]
             },
             %{"googleMaps" => %{"auth_config" => "[REDACTED]", "enableWidget" => true}}
           ]
  end

  test "captures Gemini generateContent properties with tools", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{
        "candidates" => [
          %{
            "content" => %{
              "parts" => [
                %{
                  "functionCall" => %{
                    "args" => %{"location" => "Vancouver, BC", "unit" => "celsius"},
                    "name" => "get_current_weather"
                  },
                  "thoughtSignature" => "foo"
                }
              ],
              "role" => "model"
            },
            "finishMessage" => "Model generated function call(s).",
            "finishReason" => "STOP",
            "index" => 0
          }
        ],
        "modelVersion" => "gemini-2.5-flash",
        "responseId" => "mkweacCdFKDP_uMPz7f2CQ",
        "usageMetadata" => %{
          "candidatesTokenCount" => 25,
          "promptTokenCount" => 82,
          "promptTokensDetails" => [%{"modality" => "TEXT", "tokenCount" => 82}],
          "thoughtsTokenCount" => 206,
          "totalTokenCount" => 313
        }
      })
    end)

    assert %{status: 200, body: %{}} =
             Req.post!(req,
               url:
                 "https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent",
               path_params: [model: "gemini-2.5-flash"],
               path_params_style: :curly,
               json: %{
                 contents: %{
                   parts: [
                     %{text: "Tell me weather in Vancouver, BC. Celsius."}
                   ]
                 },
                 tools: [
                   %{
                     functionDeclarations: [
                       %{
                         name: "get_current_weather",
                         description: "Get the current weather in a given location",
                         parameters: %{
                           type: "object",
                           properties: %{
                             location: %{
                               type: "string",
                               description: "The city and state, e.g. San Francisco, CA"
                             },
                             unit: %{
                               type: "string",
                               enum: ["celsius", "fahrenheit"]
                             }
                           },
                           required: ["location", "unit"]
                         }
                       }
                     ]
                   }
                 ]
               }
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_base_url": "https://generativelanguage.googleapis.com/v1beta/models",
                 "$ai_http_status": 200,
                 "$ai_input": %{parts: [%{text: "Tell me weather in Vancouver, BC. Celsius."}]},
                 "$ai_input_tokens": 82,
                 "$ai_model": "gemini-2.5-flash",
                 "$ai_output_choices": [
                   %{
                     "index" => 0,
                     "content" => %{
                       "parts" => [
                         %{
                           "functionCall" => %{
                             "args" => %{"location" => "Vancouver, BC", "unit" => "celsius"},
                             "name" => "get_current_weather"
                           },
                           "thoughtSignature" => "foo"
                         }
                       ],
                       "role" => "model"
                     },
                     "finishMessage" => "Model generated function call(s).",
                     "finishReason" => "STOP"
                   }
                 ],
                 "$ai_output_tokens": 231,
                 "$ai_provider": "gemini",
                 "$ai_request_url":
                   "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent",
                 "$ai_tools": [
                   %{
                     functionDeclarations: [
                       %{
                         name: "get_current_weather",
                         description: "Get the current weather in a given location",
                         parameters: %{
                           type: "object",
                           required: ["location", "unit"],
                           properties: %{
                             unit: %{type: "string", enum: ["celsius", "fahrenheit"]},
                             location: %{
                               type: "string",
                               description: "The city and state, e.g. San Francisco, CA"
                             }
                           }
                         }
                       }
                     ]
                   }
                 ],
                 "$ai_is_error": false
               }
             }
           ] = all_captured(@supervisor_name)
  end

  for {name, extra, input_tokens, output_tokens} <- [
        {"URL context", %{"urlContextMetadata" => %{"urlMetadata" => []}}, 90, 25},
        {"Google Search", %{"groundingMetadata" => %{"webSearchQueries" => ["q"]}}, 12, 25}
      ] do
    test "captures Gemini toolUsePromptTokenCount for #{name}", %{req: req} do
      extra = unquote(Macro.escape(extra))

      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "candidates" => [
            Map.merge(
              %{
                "content" => %{"parts" => [%{"text" => "ok"}], "role" => "model"},
                "finishReason" => "STOP",
                "index" => 0
              },
              extra
            )
          ],
          "modelVersion" => "gemini-2.5-flash",
          "usageMetadata" => %{
            "candidatesTokenCount" => 25,
            "promptTokenCount" => 12,
            "toolUsePromptTokenCount" => 78,
            "totalTokenCount" => 115
          }
        })
      end)

      assert %{status: 200} =
               Req.post!(req,
                 url:
                   "https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent",
                 path_params: [model: "gemini-2.5-flash"],
                 path_params_style: :curly,
                 json: %{contents: %{parts: [%{text: "hi"}]}}
               )

      expected_input = unquote(input_tokens)
      expected_output = unquote(output_tokens)

      assert [
               %{
                 event: "$ai_generation",
                 properties: %{
                   "$ai_input_tokens": ^expected_input,
                   "$ai_output_tokens": ^expected_output
                 }
               }
             ] = all_captured(@supervisor_name)
    end
  end

  test "captures Anthropic create message properties", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{
        "content" => [
          %{
            "text" =>
              "I'd argue for this one from **William Gibson's \"Neuromancer\" (1984)**:\n\n\"The sky above the port was the color of television, tuned to a dead channel.\"\n\nIt's often cited as one of the greatest opening lines in science fiction period. It's evocative, immediately establishes a gritty aesthetic, and perfectly captures that cyberpunk blend of high-tech futurity meeting urban decay. The image is both poetic and oddly mundane—comparing something vast to the banal experience of dead air on a TV screen.\n\nThat said, honorable mentions go to:\n- **Bruce Sterling's \"Schismatrix\"** for its ambitious far-future worldbuilding\n- **Pat Cadigan's work** for her psychological approach to cyberspace\n\nBut Gibson's opening has become almost archetypal—it defined what cyberpunk *feels* like for generations of readers and writers who followed.",
            "type" => "text"
          }
        ],
        "id" => "msg_01USjdBRtDVTcZCcVQMdtAnW",
        "model" => "claude-haiku-4-5-20251001",
        "role" => "assistant",
        "stop_reason" => "end_turn",
        "stop_sequence" => nil,
        "type" => "message",
        "usage" => %{
          "cache_creation" => %{
            "ephemeral_1h_input_tokens" => 0,
            "ephemeral_5m_input_tokens" => 0
          },
          "cache_creation_input_tokens" => 0,
          "cache_read_input_tokens" => 0,
          "inference_geo" => "not_available",
          "input_tokens" => 22,
          "output_tokens" => 205,
          "service_tier" => "standard"
        }
      })
    end)

    assert %{status: 200, body: %{}} =
             Req.post!(req,
               url: "https://api.anthropic.com/v1/messages",
               headers: [
                 {"x-api-key", Application.get_env(:posthog, :anthropic_key)},
                 {"anthropic-version", "2023-06-01"}
               ],
               json: %{
                 messages: [
                   %{
                     role: :user,
                     content: "Cite me the greatest opening line in the history of cyberpunk."
                   }
                 ],
                 max_tokens: 1024,
                 model: "claude-haiku-4-5"
               }
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_base_url": "https://api.anthropic.com/v1/messages",
                 "$ai_http_status": 200,
                 "$ai_input": [
                   %{
                     role: :user,
                     content: "Cite me the greatest opening line in the history of cyberpunk."
                   }
                 ],
                 "$ai_input_tokens": 22,
                 "$ai_model": "claude-haiku-4-5-20251001",
                 "$ai_output_choices": [
                   %{
                     "text" =>
                       "I'd argue for this one from **William Gibson's \"Neuromancer\" (1984)**:\n\n\"The sky above the port was the color of television, tuned to a dead channel.\"\n\nIt's often cited as one of the greatest opening lines in science fiction period. It's evocative, immediately establishes a gritty aesthetic, and perfectly captures that cyberpunk blend of high-tech futurity meeting urban decay. The image is both poetic and oddly mundane—comparing something vast to the banal experience of dead air on a TV screen.\n\nThat said, honorable mentions go to:\n- **Bruce Sterling's \"Schismatrix\"** for its ambitious far-future worldbuilding\n- **Pat Cadigan's work** for her psychological approach to cyberspace\n\nBut Gibson's opening has become almost archetypal—it defined what cyberpunk *feels* like for generations of readers and writers who followed.",
                     "type" => "text"
                   }
                 ],
                 "$ai_output_tokens": 205,
                 "$ai_provider": "anthropic",
                 "$ai_request_url": "https://api.anthropic.com/v1/messages",
                 "$ai_is_error": false
               }
             }
           ] = all_captured(@supervisor_name)
  end

  test "captures Anthropic with tools", %{req: req} do
    Req.Test.expect(@mock_module, fn conn ->
      Req.Test.json(conn, %{
        "content" => [
          %{
            "id" => "toolu_01TB42J8UvzAYvRwaQC4xT2R",
            "input" => %{"location" => "Vancouver, BC", "unit" => "celsius"},
            "name" => "get_current_weather",
            "type" => "tool_use"
          }
        ],
        "id" => "msg_012zLWPheFNRzjaGeMSr35u9",
        "model" => "claude-haiku-4-5-20251001",
        "role" => "assistant",
        "stop_reason" => "tool_use",
        "stop_sequence" => nil,
        "type" => "message",
        "usage" => %{
          "cache_creation" => %{
            "ephemeral_1h_input_tokens" => 0,
            "ephemeral_5m_input_tokens" => 0
          },
          "cache_creation_input_tokens" => 0,
          "cache_read_input_tokens" => 0,
          "inference_geo" => "not_available",
          "input_tokens" => 613,
          "output_tokens" => 75,
          "service_tier" => "standard"
        }
      })
    end)

    assert %{status: 200, body: %{}} =
             Req.post!(req,
               url: "https://api.anthropic.com/v1/messages",
               headers: [
                 {"x-api-key", Application.get_env(:posthog, :anthropic_key)},
                 {"anthropic-version", "2023-06-01"}
               ],
               json: %{
                 messages: [%{role: :user, content: "Tell me weather in Vancouver, BC. Celsius."}],
                 max_tokens: 1024,
                 model: "claude-haiku-4-5",
                 tools: [
                   %{
                     name: "get_current_weather",
                     description: "Get the current weather in a given location",
                     input_schema: %{
                       type: "object",
                       properties: %{
                         location: %{
                           type: "string",
                           description: "The city and state, e.g. San Francisco, CA"
                         },
                         unit: %{
                           type: "string",
                           enum: ["celsius", "fahrenheit"]
                         }
                       },
                       required: ["location", "unit"]
                     }
                   }
                 ]
               }
             )

    assert [
             %{
               event: "$ai_generation",
               properties: %{
                 "$ai_base_url": "https://api.anthropic.com/v1/messages",
                 "$ai_http_status": 200,
                 "$ai_input": [
                   %{role: :user, content: "Tell me weather in Vancouver, BC. Celsius."}
                 ],
                 "$ai_input_tokens": 613,
                 "$ai_model": "claude-haiku-4-5-20251001",
                 "$ai_output_choices": [
                   %{
                     "type" => "tool_use",
                     "id" => "toolu_01TB42J8UvzAYvRwaQC4xT2R",
                     "input" => %{"location" => "Vancouver, BC", "unit" => "celsius"},
                     "name" => "get_current_weather"
                   }
                 ],
                 "$ai_output_tokens": 75,
                 "$ai_provider": "anthropic",
                 "$ai_request_url": "https://api.anthropic.com/v1/messages",
                 "$ai_is_error": false,
                 "$ai_tools": [
                   %{
                     name: "get_current_weather",
                     description: "Get the current weather in a given location",
                     input_schema: %{
                       type: "object",
                       required: ["location", "unit"],
                       properties: %{
                         unit: %{type: "string", enum: ["celsius", "fahrenheit"]},
                         location: %{
                           type: "string",
                           description: "The city and state, e.g. San Francisco, CA"
                         }
                       }
                     }
                   }
                 ]
               }
             }
           ] = all_captured(@supervisor_name)
  end

  describe "cache token usage" do
    test "captures Anthropic cache read and creation tokens", %{req: req} do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "content" => [%{"text" => "hi", "type" => "text"}],
          "model" => "claude-haiku-4-5-20251001",
          "usage" => %{
            "cache_creation_input_tokens" => 30,
            "cache_read_input_tokens" => 40,
            "input_tokens" => 5,
            "output_tokens" => 7
          }
        })
      end)

      Req.post!(req, url: "https://api.anthropic.com/v1/messages", json: %{messages: []})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      assert properties[:"$ai_input_tokens"] == 5
      assert properties[:"$ai_cache_read_input_tokens"] == 40
      assert properties[:"$ai_cache_creation_input_tokens"] == 30
      refute Map.has_key?(properties, :"$ai_cache_reporting_exclusive")
    end

    test "omits cache properties when Anthropic reports zero", %{req: req} do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "content" => [],
          "model" => "claude-haiku-4-5-20251001",
          "usage" => %{
            "cache_creation_input_tokens" => 0,
            "cache_read_input_tokens" => 0,
            "input_tokens" => 5,
            "output_tokens" => 7
          }
        })
      end)

      Req.post!(req, url: "https://api.anthropic.com/v1/messages", json: %{messages: []})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      refute Map.has_key?(properties, :"$ai_cache_read_input_tokens")
      refute Map.has_key?(properties, :"$ai_cache_creation_input_tokens")
    end

    test "captures Anthropic thinking tokens as reasoning tokens", %{req: req} do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "content" => [%{"type" => "thinking", "thinking" => "..."}],
          "model" => "claude-sonnet-4-5",
          "usage" => %{
            "input_tokens" => 5,
            "output_tokens" => 120,
            "output_tokens_details" => %{"thinking_tokens" => 100}
          }
        })
      end)

      Req.post!(req, url: "https://api.anthropic.com/v1/messages", json: %{messages: []})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      assert properties[:"$ai_output_tokens"] == 120
      assert properties[:"$ai_reasoning_tokens"] == 100
    end

    for {label, details} <- [
          {"nil thinking tokens", %{"output_tokens_details" => %{"thinking_tokens" => nil}}},
          {"zero thinking tokens", %{"output_tokens_details" => %{"thinking_tokens" => 0}}},
          {"no output_tokens_details", %{}},
          {"non-map output_tokens_details", %{"output_tokens_details" => "unexpected"}}
        ] do
      @details details
      test "omits reasoning tokens when Anthropic reports #{label}", %{req: req} do
        usage = Map.merge(%{"input_tokens" => 5, "output_tokens" => 7}, @details)

        Req.Test.expect(@mock_module, fn conn ->
          Req.Test.json(conn, %{
            "content" => [],
            "model" => "claude-haiku-4-5-20251001",
            "usage" => usage
          })
        end)

        Req.post!(req, url: "https://api.anthropic.com/v1/messages", json: %{messages: []})

        assert [%{properties: properties}] = all_captured(@supervisor_name)
        assert properties[:"$ai_output_tokens"] == 7
        refute Map.has_key?(properties, :"$ai_reasoning_tokens")
      end
    end

    for {api, body} <- [
          {"Chat Completions",
           %{
             "choices" => [],
             "usage" => %{
               "completion_tokens" => 120,
               "prompt_tokens" => 5,
               "completion_tokens_details" => %{"reasoning_tokens" => 100}
             }
           }},
          {"Responses",
           %{
             "output" => [],
             "tools" => [],
             "temperature" => 1.0,
             "usage" => %{
               "output_tokens" => 120,
               "input_tokens" => 5,
               "output_tokens_details" => %{"reasoning_tokens" => 100}
             }
           }}
        ] do
      @body body
      test "omits reasoning tokens for Gemini models via OpenAI-compatible #{api}", %{req: req} do
        Req.Test.expect(@mock_module, fn conn ->
          Req.Test.json(conn, Map.put(@body, "model", "google/gemini-2.5-flash"))
        end)

        Req.post!(req, url: "https://openrouter.ai/api/v1", json: %{})

        assert [%{properties: properties}] = all_captured(@supervisor_name)
        assert properties[:"$ai_output_tokens"] == 120
        refute Map.has_key?(properties, :"$ai_reasoning_tokens")
      end
    end

    test "captures OpenAI Chat Completions cached tokens", %{req: req} do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "choices" => [],
          "model" => "gpt-5-mini",
          "usage" => %{
            "completion_tokens" => 9,
            "prompt_tokens" => 100,
            "prompt_tokens_details" => %{"cached_tokens" => 64}
          }
        })
      end)

      Req.post!(req, url: "https://api.openai.com/v1/chat/completions", json: %{messages: []})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      assert properties[:"$ai_input_tokens"] == 100
      assert properties[:"$ai_cache_read_input_tokens"] == 64
      assert properties[:"$ai_cache_reporting_exclusive"] == false
    end

    test "flags non-exclusive reporting for claude models via OpenAI-compatible chat", %{req: req} do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "choices" => [],
          "model" => "anthropic/claude-sonnet-4",
          "usage" => %{
            "completion_tokens" => 9,
            "prompt_tokens" => 100,
            "prompt_tokens_details" => %{"cached_tokens" => 64, "cache_write_tokens" => 10}
          }
        })
      end)

      Req.post!(req, url: "https://openrouter.ai/api/v1/chat/completions", json: %{messages: []})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      assert properties[:"$ai_input_tokens"] == 100
      assert properties[:"$ai_cache_read_input_tokens"] == 64
      assert properties[:"$ai_cache_creation_input_tokens"] == 10
      assert properties[:"$ai_cache_reporting_exclusive"] == false
    end

    test "captures OpenAI Responses cached tokens", %{req: req} do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "model" => "gpt-5-mini",
          "output" => [],
          "tools" => [],
          "temperature" => 1.0,
          "usage" => %{
            "input_tokens" => 100,
            "input_tokens_details" => %{"cached_tokens" => 64},
            "output_tokens" => 9
          }
        })
      end)

      Req.post!(req, url: "https://api.openai.com/v1/responses", json: %{input: "hi"})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      assert properties[:"$ai_cache_read_input_tokens"] == 64
      assert properties[:"$ai_cache_reporting_exclusive"] == false
    end

    for cached <- [0, nil] do
      test "omits cache properties for OpenAI Chat Completions with cached_tokens #{inspect(cached)}",
           %{req: req} do
        Req.Test.expect(@mock_module, fn conn ->
          Req.Test.json(conn, %{
            "choices" => [],
            "model" => "gpt-5-mini",
            "usage" => %{
              "completion_tokens" => 9,
              "prompt_tokens" => 100,
              "prompt_tokens_details" => %{"cached_tokens" => unquote(cached)}
            }
          })
        end)

        Req.post!(req, url: "https://api.openai.com/v1/chat/completions", json: %{messages: []})

        assert [%{properties: properties}] = all_captured(@supervisor_name)
        refute Map.has_key?(properties, :"$ai_cache_read_input_tokens")
        refute Map.has_key?(properties, :"$ai_cache_creation_input_tokens")
        refute Map.has_key?(properties, :"$ai_cache_reporting_exclusive")
      end
    end

    test "omits cache properties for OpenAI Responses with zero cached tokens", %{req: req} do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "model" => "gpt-5-mini",
          "output" => [],
          "tools" => [],
          "temperature" => 1.0,
          "usage" => %{
            "input_tokens" => 100,
            "input_tokens_details" => %{"cached_tokens" => 0},
            "output_tokens" => 9
          }
        })
      end)

      Req.post!(req, url: "https://api.openai.com/v1/responses", json: %{input: "hi"})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      refute Map.has_key?(properties, :"$ai_cache_read_input_tokens")
      refute Map.has_key?(properties, :"$ai_cache_creation_input_tokens")
      refute Map.has_key?(properties, :"$ai_cache_reporting_exclusive")
    end

    for {label, details} <- [
          {"zero cached_tokens", %{"cached_tokens" => 0, "cache_write_tokens" => 10}},
          {"absent cached_tokens", %{"cache_write_tokens" => 10}}
        ] do
      test "captures write-only cache usage in Chat Completions with #{label}", %{req: req} do
        Req.Test.expect(@mock_module, fn conn ->
          Req.Test.json(conn, %{
            "choices" => [],
            "model" => "anthropic/claude-sonnet-4",
            "usage" => %{
              "completion_tokens" => 9,
              "prompt_tokens" => 100,
              "prompt_tokens_details" => unquote(Macro.escape(details))
            }
          })
        end)

        Req.post!(req,
          url: "https://openrouter.ai/api/v1/chat/completions",
          json: %{messages: []}
        )

        assert [%{properties: properties}] = all_captured(@supervisor_name)
        refute Map.has_key?(properties, :"$ai_cache_read_input_tokens")
        assert properties[:"$ai_cache_creation_input_tokens"] == 10
        assert properties[:"$ai_cache_reporting_exclusive"] == false
      end

      test "captures write-only cache usage in Responses with #{label}", %{req: req} do
        Req.Test.expect(@mock_module, fn conn ->
          Req.Test.json(conn, %{
            "model" => "anthropic/claude-sonnet-4",
            "output" => [],
            "tools" => [],
            "temperature" => 1.0,
            "usage" => %{
              "input_tokens" => 100,
              "input_tokens_details" => unquote(Macro.escape(details)),
              "output_tokens" => 9
            }
          })
        end)

        Req.post!(req, url: "https://openrouter.ai/api/v1/responses", json: %{input: "hi"})

        assert [%{properties: properties}] = all_captured(@supervisor_name)
        refute Map.has_key?(properties, :"$ai_cache_read_input_tokens")
        assert properties[:"$ai_cache_creation_input_tokens"] == 10
        assert properties[:"$ai_cache_reporting_exclusive"] == false
      end
    end

    test "omits $ai_cache_reporting_exclusive when cache tokens exceed input tokens", %{req: req} do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "choices" => [],
          "model" => "xiaomi/mimo-v2.5",
          "usage" => %{
            "completion_tokens" => 9,
            "prompt_tokens" => 149,
            "prompt_tokens_details" => %{"cached_tokens" => 23_104}
          }
        })
      end)

      Req.post!(req, url: "https://openrouter.ai/api/v1/chat/completions", json: %{messages: []})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      assert properties[:"$ai_input_tokens"] == 149
      assert properties[:"$ai_cache_read_input_tokens"] == 23_104
      refute Map.has_key?(properties, :"$ai_cache_reporting_exclusive")
    end

    test "preserves caller-supplied $ai_cache_reporting_exclusive from span", %{req: req} do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "choices" => [],
          "model" => "custom-model",
          "usage" => %{
            "completion_tokens" => 9,
            "prompt_tokens" => 100,
            "prompt_tokens_details" => %{"cached_tokens" => 64}
          }
        })
      end)

      LLMAnalytics.start_span(@supervisor_name, %{"$ai_cache_reporting_exclusive": true})
      Req.post!(req, url: "https://openrouter.ai/api/v1/chat/completions", json: %{messages: []})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      assert properties[:"$ai_cache_reporting_exclusive"] == true
    end

    test "preserves caller-supplied $ai_cache_reporting_exclusive from context", %{req: req} do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "choices" => [],
          "model" => "custom-model",
          "usage" => %{
            "completion_tokens" => 9,
            "prompt_tokens" => 100,
            "prompt_tokens_details" => %{"cached_tokens" => 64}
          }
        })
      end)

      PostHog.set_context(@supervisor_name, %{"$ai_cache_reporting_exclusive": true})
      Req.post!(req, url: "https://openrouter.ai/api/v1/chat/completions", json: %{messages: []})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      assert properties[:"$ai_cache_reporting_exclusive"] == true
    end

    test "preserves caller-supplied string-key $ai_cache_reporting_exclusive from span", %{
      req: req
    } do
      Req.Test.expect(@mock_module, fn conn ->
        Req.Test.json(conn, %{
          "choices" => [],
          "model" => "custom-model",
          "usage" => %{
            "completion_tokens" => 9,
            "prompt_tokens" => 100,
            "prompt_tokens_details" => %{"cached_tokens" => 64}
          }
        })
      end)

      LLMAnalytics.start_span(@supervisor_name, %{"$ai_cache_reporting_exclusive" => true})
      Req.post!(req, url: "https://openrouter.ai/api/v1/chat/completions", json: %{messages: []})

      assert [%{properties: properties}] = all_captured(@supervisor_name)
      assert properties["$ai_cache_reporting_exclusive"] == true
      refute Map.has_key?(properties, :"$ai_cache_reporting_exclusive")
    end
  end
end
