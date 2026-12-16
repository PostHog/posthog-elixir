---
hex/posthog: minor
---

`feature_flags_poll_interval_ms` now raises values below 5000, including negative values, to 5000 with a warning, and accepts `0` or `nil` to disable automatic flag definition polling. Definitions still load once at startup.
