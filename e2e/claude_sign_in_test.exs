defmodule Tightbeam.E2E.ClaudeSubscriptionSignInTest do
  # A fresh install signed in with a Claude subscription can place its first
  # Claude session. The sign-in banks Claude Code's own login in the home the
  # sign-in committed (under `.tightbeam/login-homes/`), not at the Claude home
  # root, so placement readiness must look where the sign-in put it.
  #
  # Everything Tightbeam does is real: the packaged CLI's `onboard anthropic`
  # ceremony, the gateway's sign-in lease, its native-login check and commit,
  # and the placement readiness check of `spawn`. Only claude.ai's browser
  # sign-in is stood in for: a wrapper around the real `claude` CLI answers
  # `auth login` by writing a placeholder login into CLAUDE_CONFIG_DIR, as
  # Claude Code does, and `auth status` by reporting it. Every other command
  # goes to the real CLI.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["claude"]

  alias Tightbeam.E2E
  alias Tightbeam.E2E.Sandbox

  @tag stands_in: "claude.ai's browser sign-in (the claude CLI's auth login and auth status)"
  test "subscription sign-in, then readiness, then the first session places", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    user = ctx.client.user_id
    claude_home = Path.join([ctx.base_dir, "homes", E2E.machine(), "claude"])

    # A fresh install: no Anthropic credential. The scripted template seeds a
    # placeholder one, so remove it while the gateway is stopped.
    unseed = fn ->
      File.rm_rf!(Path.join(claude_home, ".credentials.json"))
      File.rm_rf!(Path.join([claude_home, ".tightbeam", "credential.json"]))
      :ok
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, unseed)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    real = System.find_executable("claude") || flunk("no claude CLI on PATH")
    wrapper = write_sign_in_stand_in!(ctx.sandbox.dir, real)

    {:ok, _} =
      cli(ctx, [
        "host-env-set",
        "--host",
        E2E.machine(),
        "--harness",
        "claude",
        "CLAUDE_CODE_EXECUTABLE=#{wrapper}",
        "--as-user",
        user
      ])

    # Before sign-in, placement refuses for the missing credential.
    {before_out, before_code} = run_cli(ctx, spawn_args("e2e:before-sign-in", user))

    assert before_code != 0 and before_out =~ "no credential for anthropic",
           "spawn before sign-in exited #{before_code}: #{before_out}"

    {onboard_out, onboard_code} = run_cli(ctx, ["onboard", "anthropic", "--as-user", user])
    File.write!(Path.join(ctx.sandbox.dir, "onboard.txt"), onboard_out)
    assert onboard_code == 0, "onboard anthropic exited #{onboard_code}: #{onboard_out}"

    # The layout this test exists for: the login sits in the committed
    # sign-in home, and nothing is projected to the Claude home root.
    epochs = Path.wildcard(Path.join([claude_home, ".tightbeam", "login-homes", "*"]))

    assert Enum.any?(epochs, &File.regular?(Path.join(&1, ".credentials.json"))),
           "no login under #{claude_home}/.tightbeam/login-homes: #{inspect(epochs)}"

    refute File.exists?(Path.join(claude_home, ".credentials.json"))

    {out, code} = run_cli(ctx, spawn_args("e2e:first-use", user), false)
    File.write!(Path.join(ctx.sandbox.dir, "first-spawn.txt"), out)

    assert code == 0,
           "the first Claude session after a subscription sign-in was refused " <>
             "(exit #{code}): #{out}"

    refute out =~ "host_unready"
    assert %{} = spawned = JSON.decode!(out)
    assert is_binary(spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])),
           "spawn returned no session: #{out}"

    assert_rows(ctx, rows)
  end

  defp spawn_args(name, user) do
    [
      "spawn",
      "--display",
      "Claude sign-in first use",
      "--name",
      name,
      "--harness",
      "claude",
      "--key",
      "#{name}-#{System.unique_integer([:positive])}",
      "--as-user",
      user
    ]
  end

  # Placeholder login bytes only; the sandbox cannot reach a provider.
  defp write_sign_in_stand_in!(dir, real) do
    path = Path.join(dir, "claude-sign-in-stand-in")

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = auth ] && [ "$2" = login ]; then
      umask 077
      mkdir -p "$CLAUDE_CONFIG_DIR"
      printf '%s' '{"claudeAiOauth":{"accessToken":"e2e-placeholder","refreshToken":"e2e-placeholder","expiresAt":4102444800000,"scopes":["user:inference"],"subscriptionType":"max"}}' \\
        > "$CLAUDE_CONFIG_DIR/.credentials.json"
      echo "Login successful."
      exit 0
    fi
    if [ "$1" = auth ] && [ "$2" = status ]; then
      printf '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","configDirectory":"%s"}\\n' "$CLAUDE_CONFIG_DIR"
      exit 0
    fi
    exec '#{real}' "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp run_cli(ctx, args, merge_stderr \\ true) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
      cd: ctx.sandbox.dir,
      stderr_to_stdout: merge_stderr,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
      ]
    )
  end

  defp cli(ctx, args) do
    {out, code} = run_cli(ctx, args)
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    {:ok, out}
  end
end
