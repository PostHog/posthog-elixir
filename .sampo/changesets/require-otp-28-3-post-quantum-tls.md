---
hex/posthog: minor
---

Require Erlang/OTP 28.3 or later and Elixir 1.18.4 or later, so every app runs on an `:ssl` that supports the post-quantum hybrid TLS key exchange `x25519mlkem768`, which PostHog's hosts accept. Compiling the SDK on an older OTP now fails with a message naming the minimum. OTP 29 or later prefers `x25519mlkem768` by default. OTP 28.3 or later offers it after the classical groups. To prefer it there, put it first in your config, which PostHog reads when it starts: `config :req, default_options: [connect_options: [transport_opts: [supported_groups: [:x25519mlkem768, :x25519, :secp256r1]]]]`. Either way it needs OTP built against OpenSSL 3.5 or later.

Email attachment uploads now use the same TLS key exchange groups as PostHog's other requests. Uploads still ignore your app's other `Req.default_options`.
