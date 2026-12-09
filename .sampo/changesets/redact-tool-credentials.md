---
hex/posthog: patch
---

Replace tool credentials with `[REDACTED]` in the `$ai_tools` that Req LLM analytics captures: the `headers` and `authorization` of MCP tools, and the API keys, auth configs and headers inside Gemini tool configs. Function declarations, other tool fields and the request itself are unchanged.
