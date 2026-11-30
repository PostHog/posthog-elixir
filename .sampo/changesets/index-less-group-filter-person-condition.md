---
hex/posthog: patch
---

Local feature flag evaluation no longer matches a `group` property filter without `group_type_index` in a person-aggregated condition against person properties. The filter is now inconclusive with the `:unsupported_definition` reason, also when its key is listed as known absent, so the flag falls back to remote evaluation.
