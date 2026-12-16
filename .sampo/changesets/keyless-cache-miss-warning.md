---
hex/posthog: patch
---

A flag definition cache provider miss or read failure on a client without a `secret_key` no longer logs that a `secret_key` is required. A miss keeps the current state silently, and a read failure logs only the provider warning.
