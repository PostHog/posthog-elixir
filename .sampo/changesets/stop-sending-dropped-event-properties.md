---
hex/posthog: patch
---

Events no longer include properties PostHog does not store. `PostHog.FeatureFlags.Evaluations.event_properties/1` and `PostHog.FeatureFlags.set_in_context/2` no longer add `$active_feature_flags`, and `$feature_flag_called` events no longer include `$feature_flag_payload`. `$feature/<key>` properties are unchanged, flag payloads are still returned by `PostHog.FeatureFlags.Evaluations.get_flag_payload/2` and on `%PostHog.FeatureFlags.Result{}`, and a value you pass under these names in a capture's properties is sent unchanged.
