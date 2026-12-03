defmodule PostHog.Application do
  @moduledoc false

  use Application

  # ssl 11.5 (OTP 28.3) is the first to support the post-quantum hybrid x25519mlkem768 for TLS 1.3.
  # System.otp_release/0 only reports the major, so the minor floor is checked through ssl itself.
  :ok = Application.ensure_loaded(:ssl)
  ssl_vsn = to_string(Application.spec(:ssl, :vsn))

  if Enum.map(String.split(ssl_vsn, "."), &String.to_integer/1) < [11, 5] do
    raise "posthog requires Erlang/OTP 28.3 or later (ssl 11.5+) for post-quantum TLS key " <>
            "exchange, found OTP #{System.otp_release()} with ssl #{ssl_vsn}"
  end

  def start(_type, _args) do
    {conv_config, supervisor_config} = PostHog.Config.read!()

    children =
      if conv_config.enable do
        if conv_config.enable_error_tracking and supervisor_config.enabled do
          :logger.add_handler(:posthog, PostHog.Handler, %{config: supervisor_config})
        end

        [{PostHog.Supervisor, supervisor_config}]
      else
        []
      end

    ownership_children =
      if conv_config.test_mode do
        [{NimbleOwnership, name: PostHog.Ownership}]
      else
        []
      end

    Supervisor.start_link(children ++ ownership_children,
      strategy: :one_for_one,
      name: __MODULE__
    )
  end
end
