---
hex/posthog: minor
---

`feature_flags_poll_interval_ms` now raises values below 5000, including negative values, to 5000 with a warning, and accepts `0` or `nil` to disable automatic flag definition polling. Definitions still load once at startup.

When polling is disabled, a warning at startup says that definitions refresh only through `PostHog.FeatureFlags.reload_feature_flags/1`. If the first load fails, flag reads retry it in the background with a backoff that starts at 5 seconds, doubles after each failure, and caps at 60 seconds, until a load succeeds. After a quota-limited response, a retry also waits for the quota backoff when it is longer.

Add `PostHog.FeatureFlags.reload_feature_flags/1`, which fetches fresh local evaluation flag definitions now and waits until local evaluation uses them. It returns `:ok`, or `{:error, %PostHog.Error{}}` when the refresh fails or local evaluation is not running. Use it to refresh definitions when automatic polling is disabled.

**Breaking changes:**

- `feature_flags_poll_interval_ms: 0`, `nil`, or a negative value used to fail configuration validation. `0` and `nil` now disable automatic polling, and a negative value is raised to 5000.
- A value from 1 to 4999 used to poll at that rate. It now polls every 5000 ms and logs a warning. Code that used a short interval to pick up new definitions quickly, such as a test suite, can call `PostHog.FeatureFlags.reload_feature_flags/1` instead.
