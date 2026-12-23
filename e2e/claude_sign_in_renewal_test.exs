defmodule Tightbeam.E2E.ClaudeSignInRenewalTest do
  # Sign-in renewal is part of every harness adapter. Claude's adapter renews an
  # idle Claude subscription sign-in through Claude's own CLI, run as the login
  # home's account writer, once the login file it rewrites on each renewal is
  # old enough. A sign-in it renews works, so a rejected mark recorded against
  # that same sign-in on its provider account is cleared, with no new sign-in.
  # A sign-in Claude could not renew keeps its mark.
  #
  # Everything Tightbeam does is real, and so is Claude Code's renewal: the real
  # CLI renews an expired placeholder login in a home it has used before. Only
  # claude.ai is stood in for: a wrapper named `claude` answers `auth login` by
  # writing a placeholder login, and runs the commands Tightbeam uses to check
  # and renew a login next to `sandbox/claude_sign_in_service.py`, which answers
  # as Claude's sign-in service. The sandbox cannot reach claude.ai.
  #
  # On macOS Claude saves its login in the Keychain when it can, and in a file
  # when it cannot. The file tests give Claude a `security` that answers as a
  # locked Keychain does, because the real one waits on a dialog in a home with
  # no Keychain when someone is logged in to the desktop. The Keychain tests give
  # Claude and Tightbeam the real one, pointed at a Keychain file of the
  # sandbox's own: a run started by a background service has no user session, so
  # it has no default Keychain. No test touches the user's Keychain.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E
  alias Tightbeam.E2E.Sandbox

  @tag stands_in: "claude.ai (its browser sign-in and the service that renews a login)"
  test "an idle Claude sign-in is renewed and its rejected mark cleared", context do
    renew_idle_sign_in(context, true)
  end

  # The default installation. The renewal still runs as the login home's
  # account writer, so a Claude running there, or starting, never shares it.
  @tag stands_in: "claude.ai (its browser sign-in and the service that renews a login)"
  test "an idle Claude sign-in is renewed without provider accounts", context do
    renew_idle_sign_in(context, false)
  end

  # Claude blanks its login file when the renewal is refused, which moves the
  # file's date just as a renewal does.
  @tag stands_in: "claude.ai (its browser sign-in and the service that renews a login)"
  test "an idle Claude sign-in whose renewal is refused keeps its rejected mark", context do
    renew_idle_sign_in(context, true, :refused)
  end

  if :os.type() == {:unix, :darwin} do
    # The renewal moves the login into the Keychain and removes its file.
    @tag stands_in: "claude.ai (its browser sign-in and the service that renews a login)"
    test "an idle Claude sign-in renewed into the Keychain counts as renewed", context do
      renew_idle_sign_in(context, true, :renewed_to_keychain)
    end

    # A sign-in from before login homes sits in the Claude home itself, and no
    # record names it. It must still count as signed in once its file is gone.
    @tag stands_in: "claude.ai (its browser sign-in and the service that renews a login)"
    test "an idle Claude sign-in in the shared home renewed into the Keychain stays signed in",
         context do
      renew_idle_sign_in(context, true, :renewed_to_keychain, :shared_home)
    end
  end

  defp renew_idle_sign_in(context, accounts?, answer \\ :renewed, signed_in \\ :login_home) do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    user = ctx.client.user_id
    claude_home = Path.join([ctx.base_dir, "homes", E2E.machine(), "claude"])

    real = System.find_executable("claude") || flunk("no claude CLI on PATH")
    stand_in_dir = Path.join(ctx.sandbox.dir, "claude-stand-in")
    wrapper = write_stand_in!(stand_in_dir, real, answer)
    if answer == :renewed_to_keychain, do: create_keychain!(stand_in_dir)
    path = stand_in_dir <> ":" <> System.get_env("PATH", "")

    # A fresh Claude sign-in, with renewal on. One in the shared home is there
    # before the gateway starts; the other is made with `onboard` below.
    unseed = fn ->
      File.rm_rf!(Path.join(claude_home, ".credentials.json"))
      File.rm_rf!(Path.join([claude_home, ".tightbeam", "credential.json"]))

      if signed_in == :shared_home do
        File.cp!(
          Path.join(stand_in_dir, "login.json"),
          Path.join(claude_home, ".credentials.json")
        )

        File.write!(Path.join(claude_home, ".claude.json"), ~s({"hasCompletedOnboarding":true}))

        # The sandbox's template signs Claude in with an API key.
        sql!(ctx, """
        UPDATE provider_accounts SET kind='subscription'
        WHERE harness='claude' AND slot='shared' AND host='#{E2E.machine()}';
        """)
      end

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

    login =
      if signed_in == :shared_home,
        do: Path.join(claude_home, ".credentials.json"),
        else: onboard!(ctx, user, claude_home)

    assert File.regular?(Path.join(Path.dirname(login), ".claude.json")),
           "the sign-in did not leave a home Claude has used"

    # While the gateway is stopped: the login was last renewed nine hours ago
    # and has expired, and with provider accounts its sign-in carries a rejected
    # mark.
    age_and_reject = fn ->
      File.write!(login, placeholder_login(System.os_time(:second) - 3600))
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

    assert_outcome(ctx, login, accounts?, answer)

    assert File.read!(Path.join(stand_in_dir, "requests.log")) =~ "POST /v1/oauth/token"

    # The writer lease was settled, so Claude starts in the same home.
    if answer in [:renewed, :renewed_to_keychain] do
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
    end

    assert_rows(ctx, rows)
  end

  defp onboard!(ctx, user, claude_home) do
    {out, code} = run_cli(ctx, ["onboard", "anthropic", "--as-user", user])
    File.write!(Path.join(ctx.sandbox.dir, "onboard.txt"), out)
    assert code == 0, "onboard anthropic exited #{code}: #{out}"

    [login] =
      Path.wildcard(
        Path.join([claude_home, ".tightbeam", "login-homes", "*", ".credentials.json"]),
        match_dot: true
      )

    login
  end

  defp assert_outcome(ctx, login, accounts?, :renewed) do
    assert_renewed(ctx, accounts?)

    assert %{"claudeAiOauth" => %{"accessToken" => "e2e-renewed"}} =
             login |> File.read!() |> JSON.decode!()
  end

  defp assert_outcome(ctx, login, accounts?, :renewed_to_keychain) do
    assert_renewed(ctx, accounts?)
    refute File.exists?(login)

    # A restarted gateway still knows when the login is next due.
    set_log_aside = fn ->
      File.rename!(ctx.gateway.log_path, ctx.gateway.log_path <> ".renewal")
      :ok
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, set_log_aside)
    log = sandbox.gateway.log_path

    next_due = ~r/sign-in renewal for claude on #{E2E.machine()}: next due in (\d+) minutes/

    assert await(fn -> File.read!(log) =~ next_due end),
           "Claude's sign-in was not found in the Keychain:\n" <> File.read!(log)

    # Eight hours after the renewal just made.
    [_, minutes] = Regex.run(next_due, File.read!(log))
    assert String.to_integer(minutes) in 465..480
  end

  defp assert_outcome(ctx, _login, _accounts?, :refused) do
    not_renewed =
      "sign-in renewal for claude on #{E2E.machine()} did not renew it: " <>
        "claude_sign_in_renewal_failed exit 1"

    assert await(fn -> File.read!(ctx.gateway.log_path) =~ not_renewed end),
           "the refused renewal was not logged:\n" <> File.read!(ctx.gateway.log_path)

    log = File.read!(ctx.gateway.log_path)
    assert log =~ "Claude renewal: signed out"
    refute log =~ renewed_line()
    assert login_state(ctx) == ["needs_sign_in", "rejected_by_provider"]
  end

  defp assert_renewed(ctx, accounts?) do
    assert await(fn -> File.read!(ctx.gateway.log_path) =~ renewed_line() end),
           "Claude's sign-in was not renewed:\n" <> File.read!(ctx.gateway.log_path)

    if accounts? do
      assert await(fn -> login_state(ctx) == ["signed_in", "ok"] end),
             "the rejected mark was not cleared: #{inspect(login_state(ctx))}"
    end
  end

  # A real Keychain holding only the placeholder login, which goes with the
  # sandbox, and a `security` that runs each command on it. Claude saves a login
  # with `security -i`, which reads its command from stdin.
  defp create_keychain!(dir) do
    keychain = Path.join(dir, "e2e.keychain-db")

    for args <- [
          ["create-keychain", "-p", "e2e", keychain],
          ["set-keychain-settings", keychain]
        ] do
      {out, code} = System.cmd("/usr/bin/security", args, stderr_to_stdout: true)
      assert code == 0, "security #{hd(args)} failed: #{out}"
    end

    security = Path.join(dir, "security")

    File.write!(security, """
    #!/bin/sh
    if [ "$1" = -i ]; then
      sed '/^add-generic-password/ s#$# "#{keychain}"#' | /usr/bin/security -i
      exit
    fi
    exec /usr/bin/security "$@" '#{keychain}'
    """)

    File.chmod!(security, 0o755)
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

  # Placeholder login bytes only.
  defp placeholder_login(expires_at) do
    JSON.encode!(%{
      claudeAiOauth: %{
        accessToken: "e2e-placeholder",
        refreshToken: "e2e-placeholder",
        expiresAt: expires_at * 1000,
        scopes: ["user:inference", "user:profile"],
        subscriptionType: "max"
      }
    })
  end

  # A session launch speaks stream-json; every other command Tightbeam runs is
  # one that checks or renews the login, so it gets the sign-in service.
  defp write_stand_in!(dir, real, answer) do
    File.mkdir_p!(dir)
    path = Path.join(dir, "claude")
    service = Path.expand("sandbox/claude_sign_in_service.py", __DIR__)
    refuse = if answer == :refused, do: "--refuse"

    File.write!(
      Path.join(dir, "login.json"),
      placeholder_login(System.os_time(:second) + 28_800)
    )

    # Claude finds `security` on PATH. It exits 36 for a locked Keychain.
    if answer != :renewed_to_keychain do
      security = Path.join(dir, "security")
      File.write!(security, "#!/bin/sh\nexit 36\n")
      File.chmod!(security, 0o755)
    end

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = auth ] && [ "$2" = login ]; then
      umask 077
      mkdir -p "$CLAUDE_CONFIG_DIR"
      cat '#{dir}/login.json' > "$CLAUDE_CONFIG_DIR/.credentials.json"
      printf '%s\\n' '{"hasCompletedOnboarding":true}' > "$CLAUDE_CONFIG_DIR/.claude.json"
      echo "Login successful."
      exit 0
    fi
    if [ "$1" = auth ] && [ "$2" = status ] && [ "$3" = --json ]; then
      printf '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","configDirectory":"%s"}\\n' "$CLAUDE_CONFIG_DIR"
      exit 0
    fi
    case " $* " in
      *stream-json*) exec '#{real}' "$@" ;;
    esac
    export PATH='#{dir}':"$PATH"
    exec python3 -I '#{service}' --log '#{dir}/requests.log' #{refuse} -- '#{real}' "$@"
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
