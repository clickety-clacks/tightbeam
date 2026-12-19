defmodule Tightbeam.E2E.ClaudeSignInRenewalTest do
  # Sign-in renewal is part of every harness adapter. Claude's adapter renews an
  # idle Claude subscription sign-in through Claude's own `claude auth status`,
  # run as the login home's account writer, once the login file it rewrites on
  # each renewal is old enough. A sign-in it renews works, so a rejected mark
  # recorded against that same sign-in on its provider account is cleared,
  # with no new sign-in.
  #
  # Everything Tightbeam does is real: the packaged CLI's `onboard anthropic`
  # ceremony, provider accounts and the account writer lease, the model
  # catalog's renewal pass, `capacity-probe --renew-claude` and the account
  # row. Only Claude's own renewal is stood in for: a wrapper named `claude`
  # answers `auth login` by writing a placeholder login, and `auth status` by
  # rewriting it, as Claude Code does when it renews; every other command goes
  # to the real CLI. The sandbox cannot reach claude.ai.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E
  alias Tightbeam.E2E.Sandbox

  @tag stands_in:
         "Claude Code's own sign-in and renewal (the claude CLI's auth login and auth status)"
  test "an idle Claude sign-in is renewed and its rejected mark cleared", context do
    renew_idle_sign_in(context, true)
  end

  # The default installation. The renewal still runs as the login home's
  # account writer, so a Claude running there, or starting, never shares it.
  @tag stands_in:
         "Claude Code's own sign-in and renewal (the claude CLI's auth login and auth status)"
  test "an idle Claude sign-in is renewed without provider accounts", context do
    renew_idle_sign_in(context, false)
  end

  defp renew_idle_sign_in(context, accounts?) do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    user = ctx.client.user_id
    claude_home = Path.join([ctx.base_dir, "homes", E2E.machine(), "claude"])

    real = System.find_executable("claude") || flunk("no claude CLI on PATH")
    stand_in_dir = Path.join(ctx.sandbox.dir, "claude-stand-in")
    wrapper = write_stand_in!(stand_in_dir, real)
    path = stand_in_dir <> ":" <> System.get_env("PATH", "")

    # A fresh Claude sign-in, with renewal on.
    unseed = fn ->
      File.rm_rf!(Path.join(claude_home, ".credentials.json"))
      File.rm_rf!(Path.join([claude_home, ".tightbeam", "credential.json"]))
      :ok
    end

    env = [
      {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", if(accounts?, do: "1", else: "0")},
      {"TIGHTBEAM_SIGN_IN_RENEWAL", "true"},
      {"PATH", path}
    ]

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, unseed, env)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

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

    {out, code} = run_cli(ctx, ["onboard", "anthropic", "--as-user", user])
    File.write!(Path.join(ctx.sandbox.dir, "onboard.txt"), out)
    assert code == 0, "onboard anthropic exited #{code}: #{out}"

    [login] =
      Path.wildcard(
        Path.join([claude_home, ".tightbeam", "login-homes", "*", ".credentials.json"]),
        match_dot: true
      )

    # While the gateway is stopped: the login was last renewed nine hours ago,
    # and with provider accounts its sign-in carries a rejected mark.
    age_and_reject = fn ->
      File.touch!(login, System.os_time(:second) - 9 * 3600)

      if accounts?,
        do:
          sql!(ctx, """
          UPDATE provider_accounts SET loginState='needs_sign_in', loginReason='rejected_by_provider'
          WHERE harness='claude' AND slot='shared' AND host='#{E2E.machine()}';
          """)

      File.rename!(ctx.gateway.log_path, ctx.gateway.log_path <> ".before-renewal")
      :ok
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, age_and_reject)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    assert await(fn -> File.read!(ctx.gateway.log_path) =~ renewed_line() end),
           "Claude's sign-in was not renewed:\n" <> File.read!(ctx.gateway.log_path)

    assert File.stat!(login, time: :posix).mtime > System.os_time(:second) - 3600

    if accounts? do
      assert await(fn -> login_state(ctx) == ["signed_in", "ok"] end),
             "the rejected mark was not cleared: #{inspect(login_state(ctx))}"
    end

    # The writer lease was settled, so Claude starts in the same home.
    cli(ctx, [
      "spawn",
      "--display",
      "Claude after renewal",
      "--name",
      "e2e:after-renewal",
      "--harness",
      "claude",
      "--key",
      "after-renewal-#{System.unique_integer([:positive])}",
      "--as-user",
      user
    ])

    assert_rows(ctx, rows)
  end

  defp renewed_line, do: "sign-in for claude on #{E2E.machine()} renewed before it expired"

  defp login_state(ctx) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT loginState, loginReason FROM provider_accounts " <>
        "WHERE harness='claude' AND slot='shared' AND host='#{E2E.machine()}'"
    )
    |> case do
      [row] -> [row["loginState"], row["loginReason"]]
      other -> other
    end
  end

  defp await(check, deadline \\ System.monotonic_time(:millisecond) + 180_000) do
    cond do
      check.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(1_000)
        await(check, deadline)
    end
  end

  # Placeholder login bytes only. `auth status` rewrites the login with a new
  # expiry, which is what Claude Code does when it renews an expired login.
  defp write_stand_in!(dir, real) do
    File.mkdir_p!(dir)
    path = Path.join(dir, "claude")

    File.write!(path, """
    #!/bin/sh
    write_login() {
      umask 077
      mkdir -p "$CLAUDE_CONFIG_DIR"
      printf '{"claudeAiOauth":{"accessToken":"e2e-placeholder","refreshToken":"e2e-placeholder","expiresAt":%s000,"scopes":["user:inference"],"subscriptionType":"max"}}' \\
        "$(($(date +%s) + 28800))" > "$CLAUDE_CONFIG_DIR/.credentials.json"
    }
    if [ "$1" = auth ] && [ "$2" = login ]; then
      write_login
      echo "Login successful."
      exit 0
    fi
    if [ "$1" = auth ] && [ "$2" = status ]; then
      write_login
      printf '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","configDirectory":"%s"}\\n' "$CLAUDE_CONFIG_DIR"
      exit 0
    fi
    exec '#{real}' "$@"
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp sql!(ctx, statements) do
    case System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), statements],
           stderr_to_stdout: true
         ) do
      {_out, 0} -> :ok
      {out, code} -> flunk("sqlite3 exited #{code}: #{out}")
    end
  end

  defp run_cli(ctx, args) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
      cd: ctx.sandbox.dir,
      stderr_to_stdout: true,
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
    out
  end
end
