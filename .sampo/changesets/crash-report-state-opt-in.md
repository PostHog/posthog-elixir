---
hex/posthog: minor
---

**Breaking change:** Error Tracking no longer sends the state and messages of a crashed process by default, because they can hold credentials.

- The properties `genserver_state`, `genserver_last_message`, `gen_statem_state`, `gen_statem_queue` and `gen_statem_postponed` are now sent only when listed in the `:metadata` option, or with `metadata: :all`.
- The text of an OTP crash report is cut to its first line, for example `GenServer #PID<0.1.0> terminating`. Task arguments, the process dictionary and the mailbox are no longer sent. The full text is sent only with `metadata: :all`. Existing issues for Task crashes may be grouped into a new issue once after upgrading, because this text is part of their fingerprint.
- An exit reason no longer prints call arguments or a bad return value, which can hold messages and the process state. `exited in: GenServer.call(pid, message, 5000)` becomes `exited in: GenServer.call/3`, or `exited in: GenServer.call(MyApp.Worker, ...)` when the server is called by an atom name. Arguments in the stack trace of a nested exit become an arity, and `bad return value: {...}` becomes `bad return value`. The same applies to `bad call`, `bad cast` and the `gen_statem` reasons such as `bad_return_from_state_function`, which keep only their tag. The `supervisor` reasons `bad_return`, `bad_start_spec` and `start_spec` no longer print the returned value or the child specification. The exit reason is trimmed the same way in a supervisor report and in the log text of web servers such as Bandit and Cowboy. Existing issues for these exits may be grouped into a new issue once after upgrading. The full reason is sent only with `metadata: :all`.
- On Elixir 1.19+, the log text of web servers no longer prints the arguments of a stack frame. A `FunctionClauseError` or `UndefinedFunctionError` in a request printed the whole `Plug.Conn` there, including its headers and cookies. The arguments become an arity.
- Without the Elixir Logger translator (`translators: []`), a crash or supervisor report is sent as its name only.
- A supervisor report no longer includes the `Start Call:` line and the lines after it, because the line prints the child's start arguments. On Elixir 1.18, where the report arrives as text, it is cut before the exit reason too. The full report is sent only with `metadata: :all`.
- The type, message and stack trace of an exception are unchanged. A message that prints the state, such as a `MatchError`, is still sent, and so is a custom exit reason such as `exit({:failed, term})`.

To get the properties back, list the ones you need:

```elixir
config :posthog,
  metadata: [
    :genserver_state,
    :genserver_last_message,
    :gen_statem_state,
    :gen_statem_queue,
    :gen_statem_postponed
  ]
```

To restore the previous behavior in full, including the crash report text, set `metadata: :all`. This also sends every other Logger metadata key.
