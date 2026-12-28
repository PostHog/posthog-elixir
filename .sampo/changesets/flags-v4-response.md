---
hex/posthog: minor
---

Evaluate flags with `/flags?v=4` and read each flag's typed value. The typed value, reason and rule metadata stay internal for now: this release adds no public functions, and existing getters and `$feature_flag_called` events keep the same shape. A number or object value reads as `true`, with the value as its payload. Servers that still send the older response keep working. `PostHog.FeatureFlags.flags/2` and `flags_for/2` return the raw response, so they still request `v=2`.

Two results can differ. The `reason` of a config version 2 flag is the one the server sends at `v=4`. A `v=4` flag with a field of the wrong JSON type fails only that flag: `get_flag/2` returns `false` for it and reports `evaluation_failed`.
