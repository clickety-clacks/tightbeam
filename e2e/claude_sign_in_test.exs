defmodule Tightbeam.E2E.ClaudeSubscriptionSignInTest do
  # A fresh install signed in with a Claude subscription can place its first
  # Claude session, and that session answers on the sign-in. The sign-in banks Claude Code's own login in the home the
  # sign-in committed (under `.tightbeam/login-homes/`), not at the Claude home
  # root, so placement readiness must look where the sign-in put it.
  #
  # Everything Tightbeam does is real: the packaged CLI's `onboard anthropic`
  # ceremony, the gateway's sign-in lease, its native-login check and commit,
  # and the placement readiness check of `spawn`. Only claude.ai's browser
  # sign-in is stood in for: a wrapper around the real `claude` CLI answers
  # `auth login` by writing a placeholder login into CLAUDE_CONFIG_DIR, as
  # Claude Code does, and `auth status` by reporting it. Every other command
  # goes to the real CLI. The scripted model server logs the token each request
  # carries, and only the sign-in holds this one, so the answer must have been
  # asked for with it.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{ClaudeKeychain, Sandbox, Scripted}

  @macos? :os.type() == {:unix, :darwin}

  @tag stands_in: "claude.ai's browser sign-in (the claude CLI's auth login and auth status)"
  test "subscription sign-in, then readiness, then the first session answers", context do
    sign_in_then_place(context, :file)
  end

  # On macOS a native sign-in may leave only a Keychain entry scoped to the
  # config directory, with no login file. Sign-in and credential status
  # accept that committed login; placement readiness must too. On macOS Claude
  # itself saves the login in a real Keychain of the sandbox's own, and the
  # session answers on it. Claude Code on Linux keeps a login only in its file,
  # so with no file there is nothing for a turn to use, and the test ends at
  # placement there.
  @tag stands_in: "claude.ai's browser sign-in leaving only a Keychain login (no file)"
  test "a sign-in that leaves no login file still places the first session", context do
    sign_in_then_place(context, :keychain)
  end

  defp sign_in_then_place(context, login) do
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

    real = System.find_executable("claude") || flunk("no claude CLI on PATH")
    dir = Path.join(ctx.sandbox.dir, "claude-stand-in")
    wrapper = write_sign_in_stand_in!(dir, real, login)
    path = {"PATH", dir <> ":" <> System.get_env("PATH", "")}

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, unseed, [path])
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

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

    # The layout this test exists for: the sign-in's login sits in the
    # committed sign-in home (or, for a Keychain login, in no file at all),
    # and nothing is projected to the Claude home root.
    epochs = Path.wildcard(Path.join([claude_home, ".tightbeam", "login-homes", "*"]))
    assert epochs != [], "no sign-in home under #{claude_home}/.tightbeam/login-homes"
    files = Enum.filter(epochs, &File.regular?(Path.join(&1, ".credentials.json")))

    case login do
      :file -> assert files != [], "no login file in #{inspect(epochs)}"
      :keychain -> assert files == [], "unexpected login file in #{inspect(files)}"
    end

    refute File.exists?(Path.join(claude_home, ".credentials.json"))

    {out, code} = run_cli(ctx, spawn_args("e2e:first-use", user), false)
    File.write!(Path.join(ctx.sandbox.dir, "first-spawn.txt"), out)

    assert code == 0,
           "the first Claude session after a subscription sign-in was refused " <>
             "(exit #{code}): #{out}"

    refute out =~ "host_unready"
    assert %{} = spawned = JSON.decode!(out)

    session = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
    assert is_binary(session), "spawn returned no session: #{out}"

    if login == :file or @macos?, do: assert_answers_on(ctx, session, user, token(login))

    assert_rows(ctx, rows)
  end

  defp assert_answers_on(ctx, session, user, token) do
    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [
        %{
          "id" => "first",
          "when" => %{"text" => "ASK-FIRST"},
          "reply" => %{"text" => "DONE-FIRST"}
        }
      ],
      "default" => %{"text" => "OK"}
    })

    {:ok, _} =
      cli(
        ctx,
        ["wake", "--session", session, "--prompt", "Please answer ASK-FIRST", "--as-user", user]
      )

    assert await(fn -> answered?(ctx, session) end),
           "the first session did not answer: " <>
             "#{inspect(Substrate.turns_for_session(ctx.base_dir, session))}\n" <>
             File.read!(ctx.gateway.log_path)

    asked =
      for %{"rule" => "first"} = request <- Scripted.requests(ctx.sandbox.scripted), do: request

    assert asked |> Enum.map(& &1["account"]) |> Enum.uniq() == [token],
           "the turn did not use the sign-in's token: #{inspect(asked)}"
  end

  defp answered?(ctx, session) do
    ctx.base_dir
    |> Substrate.messages(session)
    |> Enum.any?(&(&1["role"] == "assistant" and to_string(&1["content"]) =~ "DONE-FIRST"))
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

  # The access token each sign-in leaves. sandbox/claude_sign_in_service.py
  # issues the Keychain one.
  defp token(:file), do: "e2e-first-sign-in"
  defp token(:keychain), do: "e2e-renewed"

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
  defp write_sign_in_stand_in!(dir, real, login) do
    File.mkdir_p!(dir)
    path = Path.join(dir, "claude")

    # Claude finds `security` on PATH. Exit 36 is a locked Keychain, which has it
    # keep a login in its file.
    if login == :keychain and @macos? do
      ClaudeKeychain.create!(dir)
    else
      security = Path.join(dir, "security")
      File.write!(security, "#!/bin/sh\nexit 36\n")
      File.chmod!(security, 0o755)
    end

    File.write!(path, """
    #!/bin/sh
    export PATH='#{dir}':"$PATH"
    if [ "$1" = auth ] && [ "$2" = login ]; then
      umask 077
      mkdir -p "$CLAUDE_CONFIG_DIR"
    #{leave_login(login, dir, real)}  echo "Login successful."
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

  defp leave_login(:file, _dir, _real), do: save_login(token(:file), 4_102_444_800_000)

  # Claude moves a login it renews into the Keychain and removes the file, so an
  # expired one, renewed by the real CLI, leaves the login where Claude saves it.
  if @macos? do
    defp leave_login(:keychain, dir, real) do
      service = Path.expand("sandbox/claude_sign_in_service.py", __DIR__)

      save_login("e2e-expired", 946_684_800_000) <>
        """
          printf '%s\\n' '{"hasCompletedOnboarding":true}' > "$CLAUDE_CONFIG_DIR/.claude.json"
          python3 -I '#{service}' --log '#{dir}/requests.log' -- '#{real}' plugin list || exit 1
        """
    end
  else
    defp leave_login(:keychain, _dir, _real), do: ""
  end

  defp save_login(token, expires_at) do
    login =
      JSON.encode!(%{
        claudeAiOauth: %{
          accessToken: token,
          refreshToken: token,
          expiresAt: expires_at,
          scopes: ["user:inference", "user:profile"],
          subscriptionType: "max"
        }
      })

    """
      printf '%s' '#{login}' > "$CLAUDE_CONFIG_DIR/.credentials.json"
    """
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
