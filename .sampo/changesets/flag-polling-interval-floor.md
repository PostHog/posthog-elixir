---
hex/posthog: minor
---

`feature_flags_poll_interval_ms` now raises values below 5000, including negative values, to 5000 with a warning, and accepts `0` or `nil` to disable automatic flag definition polling. Definitions still load once at startup.

Add `PostHog.FeatureFlags.reload_feature_flags/1`, which fetches fresh local evaluation flag definitions now and waits until local evaluation uses them. It returns `:ok`, or `{:error, %PostHog.Error{}}` when the refresh fails or local evaluation is not running. Use it to refresh definitions when automatic polling is disabled.

**Breaking changes:**

- `feature_flags_poll_interval_ms: 0`, `nil`, or a negative value used to fail configuration validation. `0` and `nil` now disable automatic polling, and a negative value is raised to 5000.
- A value from 1 to 4999 used to poll at that rate. It now polls every 5000 ms and logs a warning.
