# posthog

## 2.29.1 — 2026-12-21

### Patch changes

- [39a4b55](https://github.com/posthog/posthog-elixir/commit/39a4b55d5e26989765d14ba3140a26e3932f6099) A flag definition cache provider miss or read failure on a client without a `secret_key` no longer logs that a `secret_key` is required. A miss keeps the current state silently, and a read failure logs only the provider warning. `PostHog.FeatureFlags.reload_feature_flags/1` still returns an error when such a miss leaves no definitions loaded. — Thanks @marandaneto!

## 2.29.0 — 2026-12-18

### Minor changes

- [6bd4338](https://github.com/posthog/posthog-elixir/commit/6bd4338b9078e94312e0a8baddf8b79d57a8928f) `feature_flags_poll_interval_ms` now raises values below 5000, including negative values, to 5000 with a warning, and accepts `0` or `nil` to disable automatic flag definition polling. Definitions still load once at startup.
  
  When polling is disabled, a warning at startup says that definitions refresh only through `PostHog.FeatureFlags.reload_feature_flags/1`. If the first load fails, flag reads retry it in the background with a backoff that starts at 5 seconds, doubles after each failure, and caps at 60 seconds, until a load succeeds. After a quota-limited response, a retry also waits for the quota backoff when it is longer.
  
  Add `PostHog.FeatureFlags.reload_feature_flags/1`, which fetches fresh local evaluation flag definitions now and waits until local evaluation uses them. It returns `:ok`, or `{:error, %PostHog.Error{}}` when the refresh fails or local evaluation is not running. Use it to refresh definitions when automatic polling is disabled.
  
  **Breaking changes:**
  
  - `feature_flags_poll_interval_ms: 0`, `nil`, or a negative value used to fail configuration validation. `0` and `nil` now disable automatic polling, and a negative value is raised to 5000.
  - A value from 1 to 4999 used to poll at that rate. It now polls every 5000 ms and logs a warning. Code that used a short interval to pick up new definitions quickly, such as a test suite, can call `PostHog.FeatureFlags.reload_feature_flags/1` instead. — Thanks @marandaneto!

## 2.28.7 — 2026-12-15

### Patch changes

- [88c5265](https://github.com/posthog/posthog-elixir/commit/88c5265dcc4b4833e8b83517cb43c25f631a0746) Report OpenAI reasoning tokens as `$ai_reasoning_tokens` in Req LLM analytics. — Thanks @pcbeingused33!

## 2.28.6 — 2026-12-14

### Patch changes

- [e4e9fe5](https://github.com/posthog/posthog-elixir/commit/e4e9fe571459eeb88b24e90978c73ba90262e037) Keep the model and token counts in Req LLM analytics when a Gemini response omits `candidatesTokenCount`. — Thanks @pcbeingused33!

## 2.28.5 — 2026-12-14

### Patch changes

- [9c56023](https://github.com/posthog/posthog-elixir/commit/9c56023e0b2adfe308d21cbade52542aa445b7f3) Releases are now published to Hex.pm from GitHub Actions with a Hex workload identity instead of a stored API key. Hex.pm shows the GitHub repository, workflow and actor that published each release. The package itself is unchanged. — Thanks @marandaneto!

## 2.28.4 — 2026-12-10

### Patch changes

- [efc4551](https://github.com/posthog/posthog-elixir/commit/efc455118128675462d2938e878eaadd4eb875dd) The default API client now always sets Req's `compressed: false`. An app-wide `Req.default_options(compressed: true)` no longer makes PostHog requests ask for zstd responses and decode them with the zstd 1.5.7 decoder that OTP 28+ vendors. Request bodies are still gzipped. — Thanks @marandaneto!

## 2.28.3 — 2026-12-09

### Patch changes

- [267a3ce](https://github.com/posthog/posthog-elixir/commit/267a3cedc68d108fe34250592a823a4fbb5df8e2) Replace tool credentials with `[REDACTED]` in the `$ai_tools` that Req LLM analytics captures: the `headers` and `authorization` of MCP tools, and the API keys, auth configs and headers inside Gemini tool configs. Function declarations, other tool fields and the request itself are unchanged. — Thanks @carlos-marchal-ph for your first contribution 🎉!

## 2.28.2 — 2026-12-09

### Patch changes

- [bc504f5](https://github.com/posthog/posthog-elixir/commit/bc504f53f2a85193f5f39f2e61cadc341816c9b7) Require mint 1.10.2 or later, the HTTP client underneath Req and Finch. Older versions have known security issues where a malicious server can exhaust memory or make a response parse differently than intended. Req is unchanged, and mint is shared with the rest of your app, so this also covers your app's other Req and Finch requests. If your lock file pins an older mint, compiling fails with a requirement mismatch. Run `mix deps.update mint` instead of setting `override: true`. — Thanks @marandaneto!

## 2.28.1 — 2026-12-08

### Patch changes

- [c0f7ec9](https://github.com/posthog/posthog-elixir/commit/c0f7ec9cf39dbb49ce9604141d0fac56f35294a9) Report Anthropic thinking tokens as `$ai_reasoning_tokens` in Req LLM analytics. — Thanks @ioannisj!

## 2.28.0 — 2026-12-04

### Minor changes

- [577bcf6](https://github.com/posthog/posthog-elixir/commit/577bcf637f812c6bedf6dff9e3d7ffa875d452a1) Schedule a transactional email with `:scheduled_at` on `PostHog.Emails.send/2`, at most 7 days ahead, on PostHog Cloud. A `NaiveDateTime`, a string without a UTC offset (`invalid_scheduled_at`), or a client whose app host isn't PostHog Cloud (`scheduling_requires_cloud`) returns an error before any request. The SDK rounds a time finer than a millisecond up to the next millisecond and checks that PostHog confirmed it, returning `schedule_not_confirmed` with the email's `:message_id` otherwise, also when PostHog sends the email now while the time is more than 60 seconds ahead of the client's clock. `PostHog.Emails.SendResult` now carries `:status` (`"scheduled"` or `"queued"`) and `:scheduled_at`, `PostHog.Emails.Error` carries `:message_id`, and `PostHog.Emails.get/2` reads `"scheduled"` while a scheduled email waits. — Thanks @Silthus!
- [1ed0a70](https://github.com/posthog/posthog-elixir/commit/1ed0a701cd50a8d193007c4a5f8a370cc93d5cec) Send the same transactional email to many recipients with `PostHog.Emails.batch/2`, one email each, from a template with `:template_data` per recipient or from content in your code. A batch takes at most 100 recipients and goes out in one request. The SDK gives each recipient an idempotency key that every retry reuses, and returns a result per recipient: `"queued"`, `"failed"` or `"unconfirmed"`. After a lost answer, a recipient stays `"unconfirmed"` even when PostHog refuses the retry, so it is resent with the same key and goes out once. A batch PostHog refuses as a whole, such as one too large (`content_too_large`: 413 for too many recipients' data, where smaller batches help, or 400 for shared content past PostHog's limit, where they don't), returns `{:error, %PostHog.Emails.BatchError{}}` with every recipient's result. — Thanks @Silthus!

## 2.27.1 — 2026-12-04

### Patch changes

- [97bb3c3](https://github.com/posthog/posthog-elixir/commit/97bb3c300b50203bdb31b7e73144e5ffe0303cc0) Report Gemini cached prompt tokens in Req LLM analytics while preserving the inclusive input token total. — Thanks @pcbeingused33!

## 2.27.0 — 2026-12-04

### Minor changes

- [32cbbe7](https://github.com/posthog/posthog-elixir/commit/32cbbe7b603f2dbac0f50a69c274c697464c3ab7) Require Erlang/OTP 28.3 or later and Elixir 1.18.4 or later, so every app runs on an `:ssl` that supports the post-quantum hybrid TLS key exchange `x25519mlkem768`, which PostHog's hosts accept. Compiling the SDK on an older OTP now fails with a message naming the minimum. OTP 29 or later prefers `x25519mlkem768` by default. OTP 28.3 or later offers it after the classical groups. To prefer it there for PostHog's requests only, set a custom `api_client_module` that wraps `PostHog.API.Client.client/2` and puts it first with `Req.merge(client, connect_options: [transport_opts: [supported_groups: [:x25519mlkem768, :x25519, :secp256r1]]])`, as the `PostHog.API.Client` docs show. Setting the groups in `config :req, default_options: ...` instead changes TLS for every Req request in your app, and Req then raises `cannot set both :finch and :connect_options` for any request that passes `finch:`. Either way it needs OTP built against OpenSSL 3.5 or later.
  
  Email attachment uploads now use the same TLS key exchange groups as PostHog's other requests. Uploads still ignore your app's other `Req.default_options`. — Thanks @marandaneto!

## 2.26.1 — 2026-12-02

### Patch changes

- [c166cad](https://github.com/posthog/posthog-elixir/commit/c166cadc0631f467d5672cae9bd4b43157b87f6c) Deprecate the `:category` option of `PostHog.Emails.send/2`. Code-sent emails are staying strictly transactional, and the server feature flag for categories on code sends is off. The SDK never sends `:category` to PostHog: a send that sets it returns an `invalid_form` error with the field `category` and sends nothing. That error has no `:status_code`, because no request is made, so code that branched on an HTTP 400 from PostHog should match the `invalid_form` code and the `category` field instead. Send marketing email through a PostHog workflow, where opt-outs apply. Sends that leave `:category` out or set it to `nil` work as before. — Thanks @Silthus!

## 2.26.0 — 2026-12-02

### Minor changes

- [12299d8](https://github.com/posthog/posthog-elixir/commit/12299d884f26e56a3300e36da7dd4d328ca5c4e8) `PostHog.Emails.send/2` takes `:headers` and `:tags` on a send with `:template_key`. Headers go on the email itself, and tags come back as `$email_tags` on the email's events. — Thanks @mayteio for your first contribution 🎉!

## 2.25.1 — 2026-12-02

### Patch changes

- [1c34a16](https://github.com/posthog/posthog-elixir/commit/1c34a16fe0442f2421a8a9b4cfd3e158250dab00) Local feature flag evaluation no longer matches a `group` property filter without `group_type_index` in a person-aggregated condition against person properties. The filter is now inconclusive with the `:unsupported_definition` reason, also when its key is listed as known absent, so the flag falls back to remote evaluation. — Thanks @marandaneto!

## 2.25.0 — 2026-12-02

### Minor changes

- [b2d0085](https://github.com/posthog/posthog-elixir/commit/b2d0085e211ef96b0a01bb516b729faa0c742abe) A send with `:template_key` takes a `:category`: the key of one of the project's message categories, such as `"newsletter"`. A marketing category skips recipients who opted out, fills `{{ unsubscribe_url }}` and adds List-Unsubscribe headers. — Thanks @Silthus!

## 2.24.0 — 2026-11-26

### Minor changes

- [8df258f](https://github.com/posthog/posthog-elixir/commit/8df258fba3233dbc3c8d080df9ce7fd0cf26e86c) Feature flag evaluation accepts `:person_property_keys_known_absent` and `:group_property_keys_known_absent` to list property keys the caller knows are absent. Local evaluation resolves `is_not_set`, `is_set` and the other supported operators on those keys without calling `/flags`, and remote requests send the lists so `/flags` gets the same result. A list longer than 1000 keys returns `{:error, %PostHog.Error{}}` without sending a request. — Thanks @marandaneto!

### Patch changes

- [8df258f](https://github.com/posthog/posthog-elixir/commit/8df258fba3233dbc3c8d080df9ce7fd0cf26e86c) Local evaluation now resolves a group-aggregated flag when its group is not passed, as `/flags` does, instead of falling back to `/flags`. Conditions on that group don't match, so a flag with only those conditions returns `false`. This also applies to a flag that another flag depends on. — Thanks @marandaneto!
- [8df258f](https://github.com/posthog/posthog-elixir/commit/8df258fba3233dbc3c8d080df9ce7fd0cf26e86c) Local evaluation now treats a group key that is not a non-empty string or a number, such as `""`, a boolean, a list or a map, as no group key, as `/flags` does. A flag aggregated on that group type resolves `false` without calling `/flags`, a group condition on it in a person flag is skipped, and such a key no longer buckets the flag or raises when a snapshot is built. — Thanks @marandaneto!
- [05555f5](https://github.com/posthog/posthog-elixir/commit/05555f57c4e3b96e7b1ea2252225636c19dc6b17) Local feature flag evaluation no longer matches filters of an unsupported type, such as `person_metadata`, against caller-supplied properties with the same key. Those filters are now inconclusive with the `:unsupported_definition` reason, and the flag falls back to remote evaluation unless another filter or condition decides it. — Thanks @marandaneto!
- [8df258f](https://github.com/posthog/posthog-elixir/commit/8df258fba3233dbc3c8d080df9ce7fd0cf26e86c) Local evaluation of a group-aggregated flag without a usable group key now skips only the conditions on that group, as `/flags` does. A condition with its own person aggregation still runs and can match, directly or as a dependency. A flag with a holdout above 0% falls back to `/flags` in that case, because only `/flags` can decide the holdout. — Thanks @marandaneto!

## 2.23.5 — 2026-11-25

### Patch changes

- [57bc3b6](https://github.com/posthog/posthog-elixir/commit/57bc3b6663ac534f79255f1317fbbf6806d49f7f) LLM analytics events captured by the Req integration now include `$ai_cache_read_input_tokens` and `$ai_cache_creation_input_tokens` for Anthropic and OpenAI-compatible Chat Completions and Responses APIs (along with `$ai_cache_reporting_exclusive: false` for inclusive OpenAI-shaped responses, when input tokens include the cache tokens), so cached input tokens are priced correctly. — Thanks @marandaneto!
- [57bc3b6](https://github.com/posthog/posthog-elixir/commit/57bc3b6663ac534f79255f1317fbbf6806d49f7f) `PostHog.Sender` no longer crashes with a `FunctionClauseError` when a linked process exits. It ignores normal exits and stops cleanly on abnormal ones, still flushing queued events. — Thanks @marandaneto!

## 2.23.4 — 2026-11-20

### Patch changes

- [d837a95](https://github.com/posthog/posthog-elixir/commit/d837a95f08ac5dce8bebc00da3130af20563e1d4) `evaluate_flags` remembers flag keys that `/flags` returned but local definitions don't have yet, until the next definitions refresh. Later evaluations request those keys directly instead of waiting on another evaluation's in-flight request. — Thanks @marandaneto!

## 2.23.3 — 2026-11-20

### Patch changes

- [c6d3504](https://github.com/posthog/posthog-elixir/commit/c6d350483f54cc5cc3484f5058559f01290d7916) Count Gemini URL context `toolUsePromptTokenCount` as input tokens in captured LLM generations (it was added to output tokens); Google Search retrieval is not billed as input and stays out of the totals. — Thanks @pcbeingused333 for your first contribution 🎉!

## 2.23.2 — 2026-11-18

### Patch changes

- [8516142](https://github.com/posthog/posthog-elixir/commit/8516142f50f5166383ea6da4edc1d67f59fece15) `PostHog.Emails` now sends emails, uploads attachments and reads email status through `/api/messaging/`, which takes the project from the project secret API key, instead of `/api/projects/@current/messaging/`. Needs PostHog Cloud, or a self-hosted PostHog from 2026-11-18 or later. Older self-hosted versions answer these calls with a 404. — Thanks @rafaeelaudibert!

## 2.23.1 — 2026-11-18

### Patch changes

- [c82105e](https://github.com/posthog/posthog-elixir/commit/c82105ecca5889a7f71d476e80772d31a292d691) Coordinate concurrent `evaluate_flags` probes for flags missing from local definitions within each node instead of across the cluster, and cap how long overlapping evaluations wait so a slow `/flags` request no longer queues every other evaluation. — Thanks @marandaneto!

## 2.23.0 — 2026-11-18

### Minor changes

- [5ed434f](https://github.com/posthog/posthog-elixir/commit/5ed434f0e084a0dfffa1ae55dac971b9e366d8d8) `PostHog.FeatureFlags.get_remote_config_payload/2` reads the payload of a remote config feature flag by its key, with no distinct ID. It needs the `secret_key` option. It returns `{:ok, payload}`, or `{:error, exception}` on a failure. — Thanks @ioannisj!

## 2.22.2 — 2026-11-18

### Patch changes

- [e94faf5](https://github.com/posthog/posthog-elixir/commit/e94faf5908db5460d2132296a12fe08bbae6dd7c) Normalize event timestamp overrides from before_send to UTC without losing fractional precision, and send explicit defaults in feature flag requests. — Thanks @marandaneto!

## 2.22.1 — 2026-11-13

### Patch changes

- [e0b9bb6](https://github.com/posthog/posthog-elixir/commit/e0b9bb6e38f5c3c91c1b1815396b2f7f8fd0bb79) Treat failed remote feature flag records as no result, omit their values and payloads, and report evaluation_failed on direct reads. — Thanks @marandaneto!

## 2.22.0 — 2026-11-13

### Minor changes

- [eef3c7f](https://github.com/posthog/posthog-elixir/commit/eef3c7fbbef8ec2b1eee100cba23e294d4ab3084) `PostHog.Emails.send/2` takes `cc`, `bcc` and `attachments` on a send with `template_key`. `cc` and `bcc` are one address or a list. Each attachment is a map with `filename`, `content` (the file's raw bytes) and optionally `content_type` and `content_id`. An email carries at most 10 files and 40 MB after Base64 encoding, about 29 MB of files. The SDK hashes each file, uploads the files PostHog doesn't have yet straight to PostHog's file storage, over https and without the secret key, and then sends the email with references to them. Plain-HTTP uploads are allowed only when `app_host` is plain HTTP, as in local development. If an upload fails, it sends nothing and returns `attachment_upload_failed`. An empty `reply_to`, `cc`, `bcc` or `attachments` list is now left out of the request. — Thanks @Silthus!

## 2.21.0 — 2026-11-12

### Minor changes

- [c16b737](https://github.com/posthog/posthog-elixir/commit/c16b73734c02045bea3e4f9e6833dbd6b2bd26e8) `PostHog.Emails.send/2` takes `:sensitive` and `:tracking` on a send with `template_key`. Pass `sensitive: true` when the email carries login links, reset tokens or codes: PostHog then keeps its links unchanged unless `:tracking` turns clicks on, leaves its subject off engagement events, and keeps its content out of logs. Left out, the email takes the setting of the template made in PostHog whose key matches `template_key`, and is sensitive when no template matches. `:tracking` chooses what PostHog tracks for the email. Left out, PostHog counts opens and captures engagement events, and tracks clicks only when the email isn't sensitive. `true` turns on opens, clicks and engagement events, and `false` turns them all off. A map such as `%{clicks: true}` sets `:opens`, `:clicks` and `:engagement` one by one. `:capture_engagement` is deprecated in favor of `tracking: %{engagement: false}`; it still works, but a send can't set both. The client now sends it only when you set it; PostHog already reads a missing value as on. The SDK sends `:sensitive` and `:tracking` only when you set them, and PostHog's API support for them is rolling out. — Thanks @Silthus!

## 2.20.1 — 2026-11-06

### Patch changes

- [4206af6](https://github.com/posthog/posthog-elixir/commit/4206af6e244d37d5ca26f623688c4ed67084f15b) Suppress local-evaluation definition warnings for client-only flags without changing local evaluation or unresolved reasons. — Thanks @marandaneto!

## 2.20.0 — 2026-11-05

### Minor changes

- [85a2f1f](https://github.com/posthog/posthog-elixir/commit/85a2f1fedfc97afea0633e898da56189f226613b) The new `PostHog.Emails` sends transactional email from your Elixir code and reads each email's delivery status.
  
  ```elixir
  # config/runtime.exs
  config :posthog, api_key: "phc_...", secret_key: "phs_..."
  
  {:ok, %PostHog.Emails.SendResult{id: message_id}} =
    PostHog.Emails.send(
      to: "user@example.com",
      distinct_id: "user_123",
      template_key: "password-reset",
      subject: "Reset your password",
      html: rendered_html
    )
  
  # "delivered", "bounced", ...
  {:ok, %PostHog.Emails.Status{status: status}} = PostHog.Emails.get(message_id)
  ```
  
  You can also send a template made in PostHog by its `template_id`.
  
  You need a project secret API key, the kind that starts with `phs_`. Create one under **Project secret API keys** in your project settings. Set its **Transactional email** scope to Write to send emails, or to Read for a key that only reads statuses. Set it as `secret_key` in your `:posthog` config. Set `app_host` to your PostHog app URL when you self-host PostHog or send through a reverse proxy. The SDK also loads feature flags with this key, so give it **Feature flags: Read** too, or it logs a warning each time it polls.
  
  PostHog records each email's delivery, opens and clicks on the person with that `distinct_id`. It groups every email with the same `template_key`, so you see their metrics and logs in one place. The SDK retries a request that hits a network error, a rate limit or an outage twice by default. Every send carries an idempotency key, so a retry never sends the email twice. Pass your own `idempotency_key`, such as `welcome:user_123`, and your job runner's retries are safe too.
  
  A send with your own content also takes `from`, `reply_to` and `capture_engagement: false`. Set `migrated_from` in your config to tell PostHog which email provider you moved from. A failed call returns `{:error, %PostHog.Emails.Error{}}` with PostHog's `code` and the HTTP `status_code`.
  
  Docs: [Send transactional emails with Elixir](https://posthog.com/docs/workflows/transactional-emails/elixir) and the [transactional email overview](https://posthog.com/docs/workflows/transactional-emails). — Thanks @Silthus for your first contribution 🎉!

## 2.19.0 — 2026-11-04

### Minor changes

- [fef3076](https://github.com/posthog/posthog-elixir/commit/fef30761d1942ac039539a4a4a9d17c070e6d4cc) Report flags that local evaluation could not resolve on `PostHog.FeatureFlags.evaluate_flags/2` snapshots. The new `unresolved_flags` field of `PostHog.FeatureFlags.Evaluations` maps each such flag key to a reason: `:experience_continuity`, `:unsupported_definition`, `:unresolved_dependency` or `:missing_context`. When flag definitions load, log one warning for each flag that local evaluation can never resolve (experience continuity, a static cohort, an unknown operator, a malformed value, a regex that only the server can evaluate, or a missing or circular flag dependency), and log it again only when the definition of that flag changes.
  
  Behaviour changes (these apply to every flag function, including `check/3` and `get_feature_flag_result/4`, not only to `evaluate_flags/2`):
  
  - A condition no longer stops at a filter that only the server can evaluate, such as a static cohort. If another filter in the condition does not match, the condition does not match, and a later condition can resolve the flag locally. Before, such a flag fell back to a remote request, or stayed unresolved with `only_evaluate_locally: true`.
  - An unexpected error in a filter that follows a filter local evaluation can't check now makes only that condition inconclusive, and a later condition can still resolve the flag. Before, the flag fell back to a remote request, or stayed unresolved with `only_evaluate_locally: true`.
  - A condition that depends on a flag that only the server can evaluate, such as a flag with a static cohort, now makes the flag fall back to a remote request, or stay unresolved with `only_evaluate_locally: true`. Before, a later condition could resolve the flag locally to a different value than the server returns. A condition that depends on a flag with experience continuity enabled is still only inconclusive: a later condition can still resolve the flag, and only when none does, the flag falls back to a remote request, or stays unresolved with `only_evaluate_locally: true`.
  - `$feature_flag_called` events from snapshot reads report `local_evaluation_inconclusive` instead of `flag_missing` for flags in `unresolved_flags`. — Thanks @gustavohstrassburger for your first contribution 🎉!

## 2.18.2 — 2026-10-30

### Patch changes

- [747c160](https://github.com/posthog/posthog-elixir/commit/747c160b0ad1e1cf6a6a131a9eac737aef5b47ce) Fix a process leak in feature flag snapshots. Snapshots no longer start a process to track accessed flags, so they need no cleanup and can be used from any process.
  
  Behaviour changes:
  
  - `PostHog.FeatureFlags.Evaluations`'s `accessed_pid` field is deprecated and always `nil`. Remove any `Agent.stop/1` call on it.
  - `PostHog.FeatureFlags.Evaluations.accessed/1` no longer returns keys that were read but are missing from the snapshot. — Thanks @marandaneto!

## 2.18.1 — 2026-10-29

### Patch changes

- [8d9eb85](https://github.com/posthog/posthog-elixir/commit/8d9eb85779a249d77af99d62c31fde5a726f8e7e) Stop the feature flag evaluations access-tracking Agent when the process that created the snapshot exits normally, instead of leaving it running for the life of the node. — Thanks @matthewlehner for your first contribution 🎉!

## 2.18.0 — 2026-10-23

### Minor changes

- [fdeb312](https://github.com/posthog/posthog-elixir/commit/fdeb3127a12cb9503ba0de11416d90a5d71de5a3) Add an optional OpenTelemetry processor that adds session and person IDs to new application spans from the active process context or PostHog header attributes already captured by application instrumentation. — Thanks @pauldambra!

## 2.17.0 — 2026-10-23

### Minor changes

- [9705c66](https://github.com/posthog/posthog-elixir/commit/9705c6669ebc86dd40ff63dfe058bad32703bcd1) Add the active OpenTelemetry trace and span IDs to exception events when the application provides OpenTelemetry. — Thanks @pauldambra for your first contribution 🎉!

## 2.16.4 — 2026-10-23

### Patch changes

- [5c2e74f](https://github.com/posthog/posthog-elixir/commit/5c2e74ff85b91a08246fb86e7fdba71cde70751a) Fall back to remote feature flag evaluation for regex syntax and Unicode semantics that differ from the flags service, and preserve safe invalid-pattern handling. — Thanks @marandaneto!

## 2.16.3 — 2026-10-22

### Patch changes

- [108b005](https://github.com/posthog/posthog-elixir/commit/108b0050769d908794b8d2ad467f41a011324571) Allow shared flag definition cache providers to support local evaluation without a secret key. — Thanks @dustinbyrne!

## 2.16.2 — 2026-10-08

### Patch changes

- [b8c77e0](https://github.com/posthog/posthog-elixir/commit/b8c77e0b9e809760aaa76a97a444cfde731b51eb) Fix `PostHog.Sender` not flushing all events on app termination. — Thanks @markovejnovic for your first contribution 🎉!

## 2.16.1 — 2026-10-07

### Patch changes

- [aea1877](https://github.com/posthog/posthog-elixir/commit/aea187718d11cc7da395715738e5e050f4666821) Refactor regex schemas out of module attributes into private functions to fix Elixir 1.18 `#Reference` macro compilation crash. — Thanks @boxxxie for your first contribution 🎉!

## 2.16.0 — 2026-09-25

### Minor changes

- [e4dbef7](https://github.com/posthog/posthog-elixir/commit/e4dbef75b6374d1f8f9363711a2959d08ef8db91) Add `PostHog.OpenFeature.Provider`, an OpenFeature provider for the Elixir OpenFeature SDK. Add `{:open_feature, "~> 0.1"}` to your dependencies to use it. — Thanks @seanpem for your first contribution 🎉!

### Patch changes

- [a401bd2](https://github.com/posthog/posthog-elixir/commit/a401bd238ef1169df31b7d8d0d3d37ba6b923440) Stop leaking access tracker processes during OpenFeature flag evaluations. — Thanks @marandaneto!

## 2.15.1 — 2026-09-21

### Patch changes

- [a481ed7](https://github.com/posthog/posthog-elixir/commit/a481ed753df59cf2f1be72213a06757584f037c7) Honor the definitions snapshot property_matching_version in local feature flag evaluation and shared definition caches. Missing or version 1 now intentionally matches released service legacy boolean truthiness rather than the former SDK behavior; version 2 uses explicit equality, with recursive truthiness for empty filters. Correct known-null complements and composite equality normalization. — Thanks @marandaneto!

## 2.15.0 — 2026-08-27

### Minor changes

- [c7c03fd](https://github.com/posthog/posthog-elixir/commit/c7c03fdf685eda65914943a9bf3e94f92f2a4b73) Add local feature flag definition polling and evaluation with safe remote fallback. — Thanks @marandaneto!

## 2.14.2 — 2026-08-25

### Patch changes

- [7e14b2a](https://github.com/posthog/posthog-elixir/commit/7e14b2a7d12ac7b9b210a1125bd05d8147366fa3) Return an empty feature flag snapshot without evaluation when feature flag keys are explicitly empty. — Thanks @marandaneto!

## 2.14.1 — 2026-08-12

### Patch changes

- [35087c1](https://github.com/posthog/posthog-elixir/commit/35087c1e24d603d4438aa63d75db8a51cff022ec) Keep gzip-compressed request bodies valid across retries — Thanks @marandaneto!

## 2.14.0 — 2026-07-31

### Minor changes

- [4fed56b](https://github.com/posthog/posthog-elixir/commit/4fed56bd148373502bb23fdd5bbb480afaa2460c) Send minimal `$feature_flag_called` events when the `/flags` response carries the server-controlled `minimalFlagCalledEvents` gate and the evaluated flag reports `has_experiment: false`. Minimal events keep only an allowlisted set of properties (flag identity, evaluation metadata, `$groups`, `$process_person_profile`, `$session_id`, `$lib`, `$lib_version`, `$is_server`); everything else, including context and global properties, is stripped. Experiment-linked flags and responses without the gate keep the full event shape. — Thanks @haacked!

## 2.13.0 — 2026-07-23

### Minor changes

- [d66f174](https://github.com/posthog/posthog-elixir/commit/d66f174c9dc7402a118dd5e88fa8b72d2a7471fe) Emit error tracking stack frames in canonical bottom-up order: `frames[0]` is the outermost entry point and the last frame is the crash site. This aligns the Elixir SDK with the cross-SDK stack frame ordering standard. — Thanks @cat-ph!

## 2.12.1 — 2026-07-22

### Patch changes

- [dbe91ba](https://github.com/posthog/posthog-elixir/commit/dbe91ba52ed6cb7d2ae7923643afa0e1a35d196a) Group captured log messages by logging call site instead of message content. Plain log messages often interpolate dynamic values (ids, URLs, inspected terms), and using the message as the exception type created a separate error tracking issue for every distinct message. The exception type is now `Logger <level> (<Module.function/arity>)` when call-site metadata is available; the full message remains in the exception value. — Thanks @cat-ph!

## 2.12.0 — 2026-07-15

### Minor changes

- [673ec2c](https://github.com/posthog/posthog-elixir/commit/673ec2c1ba6bcbe87d7c617920ac5504d9860344) Add a `$feature_flag_has_experiment` boolean property to `$feature_flag_called` events, sourced from the `has_experiment` field in the `/flags` response metadata. The property is only sent when the server explicitly reports the field; it is omitted when unknown (older deployments). — Thanks @haacked!

## 2.11.1 — 2026-07-08

### Patch changes

- [d1b8ed9](https://github.com/posthog/posthog-elixir/commit/d1b8ed94545cef18facc9708dad063af3f965176) Require Req 0.6.1 or newer to avoid vulnerable 0.5.x and 0.6.0 releases. — Thanks @dustinbyrne!

## 2.11.0 — 2026-07-06

### Minor changes

- [a014220](https://github.com/posthog/posthog-elixir/commit/a014220b9b8d006d7cfe514b14118f0b5b99964e) Add before_send callback support for filtering captured events — Thanks @marandaneto!

## 2.10.3 — 2026-07-02

### Patch changes

- [742e3d8](https://github.com/posthog/posthog-elixir/commit/742e3d8cc4d6ba86d92e252a0380a0d08f13b43b) Add source location stacktrace frames for plain Logger messages. — Thanks @hpouillot!

## 2.10.2 — 2026-06-29

### Patch changes

- [45cba19](https://github.com/posthog/posthog-elixir/commit/45cba19805eac6a4210884ef0d877d9f2c344c3a) Fall back to uncompressed API requests when gzip compression fails — Thanks @marandaneto!

## 2.10.1 — 2026-06-25

### Patch changes

- [4d2af12](https://github.com/posthog/posthog-elixir/commit/4d2af126799158f7cc99e6d760bb0d922562e618) Dedupe feature flag called events by response — Thanks @marandaneto!

## 2.10.0 — 2026-06-16

### Minor changes

- [e086cb7](https://github.com/posthog/posthog-elixir/commit/e086cb7fffe9954e20640160d3eac510d4246c25) Add PostHog.LLMAnalytics.pop_span/1 function for convenient span context handoff between processes — Thanks @martosaur!

## 2.9.2 — 2026-06-12

### Patch changes

- [4aa5504](https://github.com/posthog/posthog-elixir/commit/4aa5504873657c0f25b6ffb402a6bde0ecb39142) relax Req and uuid-v7 version requirements — Thanks @martosaur!

## 2.9.1 — 2026-06-10

### Patch changes

- [31b1d0f](https://github.com/posthog/posthog-elixir/commit/31b1d0f165f69d508273f6ef0dcd1beb0b167f01) Send a `posthog-elixir/<version>` User-Agent header on all API requests so PostHog recognizes the SDK as server-side and includes flags gated to the server runtime in `/flags` responses. — Thanks @haacked!

## 2.9.0 — 2026-06-03

### Minor changes

- [8672156](https://github.com/posthog/posthog-elixir/commit/8672156213693d3865c77b7474f5e44885d8cccb) Add a configurable `$is_server` event property (default `true`) so PostHog can identify server-side events. Set `is_server: false` when using posthog-elixir as a client/CLI so the device OS is attributed normally. — Thanks @turnipdabeets for your first contribution 🎉!

## 2.8.4 — 2026-06-01

### Patch changes

- [5d18b01](https://github.com/posthog/posthog-elixir/commit/5d18b01501516e142b26ab53ef9daff10befea28) Start in disabled/no-op mode instead of raising or sending events when the API key is missing, blank, or the supervisor is unavailable. — Thanks @marandaneto!

## 2.8.3 — 2026-05-28

### Patch changes

- [98f1308](https://github.com/posthog/posthog-elixir/commit/98f130836deb2011735e41400c24dea9bdfc0454) Improve error tracking grouping by always using arity to format stacktrace frames — Thanks @martosaur!

## 2.8.2 — 2026-05-18

### Patch changes

- [b737a36](https://github.com/posthog/posthog-elixir/commit/b737a36b4135aa5863e2b783aad5d77514d89cf4) Improve events batching logic and prevent SDK from sending empty batches — Thanks @martosaur!

## 2.8.1 — 2026-05-05

### Patch changes

- [68baae7](https://github.com/posthog/posthog-elixir/commit/68baae7e67bb5079342ad9d054f266d808a96533) Do not count `get_flag_payload/2` calls as accesses for `only_accessed/1`. — Thanks @dustinbyrne!

## 2.8.0 — 2026-05-01

### Minor changes

- [65d520d](https://github.com/posthog/posthog-elixir/commit/65d520db807194b65f8351f05fafd33b59a003ac) Add `PostHog.FeatureFlags.evaluate_flags/2` and the `PostHog.FeatureFlags.Evaluations` snapshot so a single `/flags` call can power both flag branching and event enrichment for one request:
  
  ```elixir
  {:ok, snapshot} = PostHog.FeatureFlags.evaluate_flags("user-123")
  
  if PostHog.FeatureFlags.Evaluations.enabled?(snapshot, "new-dashboard") do
    render_new_dashboard()
  end
  
  PostHog.FeatureFlags.set_in_context(snapshot)
  PostHog.capture("page_viewed", %{distinct_id: "user-123"})
  ```
  
  The snapshot exposes `enabled?/2`, `get_flag/2`, `get_flag_payload/2`, `only/2`, `only_accessed/1`, `accessed/1`, `keys/1`, and `event_properties/1`. Pass `flag_keys: [...]` to `evaluate_flags/2` to scope the underlying `/flags` request itself. When `distinct_id` cannot be resolved, `evaluate_flags/2` returns an empty snapshot whose accessors are no-ops (matching the cross-SDK behavior).
  
  `$feature_flag_called` events fired from `check/3`, `check!/3`, `get_feature_flag_result/4`, and the new snapshot path now attach `$feature_flag_id`, `$feature_flag_version`, `$feature_flag_reason`, `$feature_flag_request_id`, `$feature_flag_payload`, `$feature/<key>`, and `$feature_flag_error` (combining `errors_while_computing_flags` and, on the snapshot path, `flag_missing`) when the response provides them. JSON-encoded payloads in `/flags` responses are now decoded before being attached to events and the `:payload` field on `%PostHog.FeatureFlags.Result{}`. The struct also gains `:id`, `:version`, `:reason`, `:request_id`, `:evaluated_at`, and `:errors_while_computing`.
  
  `check/3`, `check!/3`, `get_feature_flag_result/4`, and `get_feature_flag_result!/4` are now marked `@deprecated` and emit compile-time warnings pointing at `evaluate_flags/2`. They continue to return the same values; removal is planned for the next major. — Thanks @dmarticus!

## 2.7.1 — 2026-04-30

### Patch changes

- [48baad3](https://github.com/posthog/posthog-elixir/commit/48baad39944c6553e4c94a7f45b8eff432dc9ae4) Default api_host when omitted — Thanks @marandaneto!

## 2.7.0 — 2026-04-29

### Minor changes

- [43cbfcc](https://github.com/posthog/posthog-elixir/commit/43cbfcc7abf83b616d9e8d961946500c355fd160) Populate Plug request context from PostHog tracing headers. — Thanks @dustinbyrne!

## 2.6.1 — 2026-04-21

### Patch changes

- [f3fbed3](https://github.com/posthog/posthog-elixir/commit/f3fbed3af55e29e08df0f16e8f10236b8f8654dc) Trim surrounding whitespace from api_key and api_host config before validation and use — Thanks @marandaneto!

## 2.6.0 — 2026-03-25

### Minor changes

- [8d21cc8](https://github.com/posthog/posthog-elixir/commit/8d21cc87141d60a3cae0c5e4d18e59d1e34dc759) Add source code context to error tracking stack frames, and fix exception value formatting. — Thanks @cat-ph!

## 2.5.0 — 2026-03-02

### Minor changes

- [12bcef3](https://github.com/posthog/posthog-elixir/commit/12bcef3e60b85bcbbc8f829879e4c7717b878a74) Improve Error Tracking for complex errors. If an error has a `crash_reason`, which is common for OTP reports, the SDK will report it as a chain of two exceptions. Additionally, some valuable information, such as process label, genserver state or last message, will be extracted from the report and put into event properties. — Thanks @martosaur!

## 2.4.0 — 2026-02-16

### Minor changes

- [0f1f78e](https://github.com/posthog/posthog-elixir/commit/0f1f78e120a4a2ac6d8d0a25ae233a62082e1d17) This is *technically* a breaking change because we're now always sending data gzip compressed and people might not want that, but this will not break anyone's code so we'll release it as a minor knowing that it's an improvement. It's always been possible to swap the client off, but we weren't documenting how to do that exactly - this is now solved too. — Thanks @rafaeelaudibert!

## 2.3.0 — 2026-02-12

### Minor changes

- [ba2f10a](https://github.com/posthog/posthog-elixir/commit/ba2f10ab54a52455007f39f021cd49d39fd3b580) Implement proper retry behavior for requests. Also respects X-Retry-Later header. — Thanks @rafaeelaudibert!
- [39a304d](https://github.com/posthog/posthog-elixir/commit/39a304d9177b7d2f3b0d2e0d48c45e9bd81e65ac) We've now added a new `get_feature_flag_result` method that can be used to get a full view of your feature flags including the payload rather than simply a boolean/string from the enabled/variant state. — Thanks @rafaeelaudibert!
- [1dc5271](https://github.com/posthog/posthog-elixir/commit/1dc5271bd4e2793628a82071913bdefb9070416e) Add support for Anthropic messages in the LLM analytis module — Thanks @rafaeelaudibert!

## 2.2.0 — 2026-02-05

### Minor changes

- [4069a8e](https://github.com/posthog/posthog-elixir/commit/4069a8e1923b43d1857e1232d3138c992d3f592a) Add LLM Analytics
  
  This release introduces a lightweight LLM analytics toolkit for instrumenting, recording, and analyzing large language model usage across applications that use this repository's SDK. It provides practical observability for teams running LLMs in production and during development. — Thanks @martosaur!
- [5fec2fd](https://github.com/posthog/posthog-elixir/commit/5fec2fd8d60eba21c529cd8c4e0e0f8abc795e0f) Add `uuid` to events on every request to guarantee idempotency in the backend — Thanks @rafaeelaudibert!
- [927c1b4](https://github.com/posthog/posthog-elixir/commit/927c1b41e70ac6677f06525413da23393d34bf5a) New release process via [sampo](https://github.com/bruits/sampo) — Thanks @rafaeelaudibert!

## 2.1.0 - 2025-11-25

- included evaluated_at properties in $feature_flag_called events `7c7ee1e978164809aa28162824f273f6f2bd33f2`

## 2.0.0 - 2025-09-30

### Major Release

`posthog-elixir` was fully reworked. Check [migration guide](MIGRATION.md#v1-v2)
for some tips on how to upgrade.

Huge thanks to community member [@martosaur](https://github.com/martosaur) for contributing this new version.

### What's new

- Elixir v1.17+ required
- Event capture is now offloaded to background workers with automatic batching
- [Context](README.md#context) mechanism for easier property propagation
- [Error Tracking](README.md#error-tracking) support
- New `PostHog.FeatureFlags` module for working with feature flags
- [Test mode](`PostHog.Test`) for easier testing
- Customizable [HTTP client](`PostHog.API.Client`) with Req as the default
- [Plug integration](`PostHog.Integrations.Plug`) for automatically capturing common HTTP properties

## 1.1.0 - 2025-07-01

- Expose `capture/2` `b077aba849126c63f1c7a82b6ad9d21945871a4a`

## 1.0.3 - 2025-06-02

- Fix implementation for structs `2cdc6f578a192fd751ce105018a7f78b7ed8f852`

## 1.0.2 - 2025-04-17

- More small changes to docs `147795c21a58e2308fbd43b571d9ba978c8a8a3b`

## 1.0.1 - 2025-04-17

- Small changes to docs `f3578a7006fb8d6cb19f36e19b1387243a12bd21`

## 1.0.0 - 2025-04-17

### Big Release

`posthog-elixir` is now officially stable and running on v1. There are some breaking changes and some general improvements. Check [MIGRATION.md](./MIGRATION.md#v0-v1) for a guide on how to migrate.

### What's changed

- Elixir v1.14+ is now a requirement
- Feature Flags now return a key called `payload` rather than `value` to better align with the other SDKs
- PostHog now requires you to initialize `Posthog.Application` alongside your supervisor tree. This is required because of our `Cachex` system to properly track your FF usage.
  - We'll also include local evaluation in the near term, which will also require a GenServer, therefore, requiring us to use a Supervisor.
- Added `enabled_capture` configuration option to disable PostHog tracking in development/test environments
- `PostHog.capture` now requires `distinct_id` as a required second argument

## 0.4.4 - 2025-04-14

Fix inconsistent docs for properties - [#13]

## 0.4.3 - 2025-04-14

Improve docs setup - [#12]

## 0.4.2 - 2025-03-27

Allow `atom()` property keys - [#11]

## 0.4.1 - 2025-03-12

Fix feature flags broken implementation - [#10]

## 0.4.0 - 2025-02-11

Documentation + OTP/Elixir version bumps

## 0.3.0 - 2025-01-09

- Initial feature flags implementation (#7)

## 0.2.0 - 2024-05-04

- Allow extra headers (#3)

## 0.1.0 - 2020-06-06

- Initial release
