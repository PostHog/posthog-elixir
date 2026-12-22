---
hex/posthog: patch
---

Error tracking no longer sends the state and messages of a crashed process by default, because they can hold credentials. `genserver_state`, `genserver_last_message`, `gen_statem_state`, `gen_statem_queue` and `gen_statem_postponed` are now sent only when listed in the `:metadata` option or with `metadata: :all`. The text of an OTP crash report is cut to its first line unless `metadata: :all` is set, so task arguments, the process dictionary and the mailbox are no longer sent either. The exception type, message and stack trace are unchanged.
