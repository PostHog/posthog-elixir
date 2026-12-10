---
hex/posthog: patch
---

The default API client now always sets Req's `compressed: false`. An app-wide `Req.default_options(compressed: true)` no longer makes PostHog requests ask for zstd responses and decode them with the zstd 1.5.7 decoder that OTP 28+ vendors. Request bodies are still gzipped.
