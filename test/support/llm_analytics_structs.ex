defmodule PostHog.Test.LLMAnalyticsStructs.McpToolConfig do
  @moduledoc false
  @derive Jason.Encoder
  defstruct [:type, :server_label, :authorization]
end

defmodule PostHog.Test.LLMAnalyticsStructs.McpServer do
  @moduledoc false
  @derive Jason.Encoder
  defstruct [:name, :headers]
end
