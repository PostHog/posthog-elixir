---
hex/posthog: patch
---

Require mint 1.10.2 or later, the HTTP client underneath Req and Finch. Older versions have known security issues where a malicious server can exhaust memory or make a response parse differently than intended. Req is unchanged, and mint is shared with the rest of your app, so this also covers your app's other Req and Finch requests. If your lock file pins an older mint, compiling fails with a requirement mismatch. Run `mix deps.update mint` instead of setting `override: true`.
