---
hex/posthog: minor
---

`$current_url` no longer includes the query string. This applies to the context `PostHog.Integrations.Plug` sets and to `$exception` events the logger handler captures from Plug or Phoenix request crashes, even without the plug. Query strings can carry values such as reset tokens or email addresses. To keep a specific query parameter, add it to the context yourself with `PostHog.set_context/1`. An `OPTIONS *` request no longer fails in the plug; `$current_url` is left out for it.
