---
hex/posthog: minor
---

`PostHog.Emails.send/2` takes `:headers` and `:tags` on a send with `:template_key`. Headers go on the email itself, and tags come back as `$email_tags` on the email's events.
