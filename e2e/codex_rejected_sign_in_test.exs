defmodule Tightbeam.E2E.CodexRejectedSignInTest do
  # A sign-in OpenAI rejected, and that later works again, is usable again with
  # no new sign-in, wherever Tightbeam recorded the rejection: the provider
  # account's rejected mark, for the shared login and for a separate account,
  # and the terminal mark in the credential metadata when provider accounts are
  # off. The same sign-in rejected once more is recorded once more.
  #
  # Every mark here is made by the real rejection path: the real Codex and its
  # real ACP adapter run on the login, OpenAI stops accepting it, the adapter
  # loads another session and reports that no account is signed in, and
  # Tightbeam confirms that with OpenAI and records it. Only OpenAI is stood in
  # for, by the scripted model server, whose "codex_login" says whether it
  # accepts the login at that moment. The route reopens the way it does after a
  # sign-in: Tightbeam's recovery check runs Codex on the login and gets an
  # answer.
  #
  # Signing in again on the shared login ends its rejected mark the same way, as
  # a new sign-in, and the messages held meanwhile run.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Scripted}

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "OpenAI's account, sign-in and model endpoints"
  @wait_ms 300_000

  test "a renewed sign-in loses its rejected mark and can be rejected again", context do
    {ctx, rows} = sign_in_shared(context, accounts: true)
    ctx = reject(ctx)
    assert await(fn -> shared_login(ctx) == rejected() end), failure(ctx, "not rejected")
    assert [_] = rejections(ctx)
    assert route_parked?(ctx)

    ctx = renew(ctx)
    assert await(fn -> shared_login(ctx) == working() end), failure(ctx, "mark not cleared")
    answered!(ctx, ctx.main_key)

    # The same sign-in, rejected a second time.
    ctx = reject(ctx)
    assert await(fn -> shared_login(ctx) == rejected() end), failure(ctx, "not rejected again")
    assert [signed_in_at, signed_in_at] = rejections(ctx)
    assert route_parked?(ctx)

    assert [%{"state" => "open"}] =
             Enum.filter(auth_incidents(ctx), &(&1["state"] == "open"))

    ctx = renew(ctx)
    assert await(fn -> shared_login(ctx) == working() end), failure(ctx, "second mark stands")
    answered!(ctx, ctx.main_key)
    assert_rows(ctx, rows)
  end

  test "a working usage read clears the rejected mark", context do
    {ctx, rows} = sign_in_shared(context, accounts: true)
    ctx = reject(ctx)
    assert await(fn -> shared_login(ctx) == rejected() end), failure(ctx, "not rejected")

    # The login is fresh, so no renewal is due: the usage read is what sees it
    # working.
    script!(ctx, "working")
    File.write!(Path.join(ctx.sandbox.dir, "capacity.txt"), capacity!(ctx))
    assert await(fn -> shared_login(ctx) == working() end), failure(ctx, "mark not cleared")
    refute File.read!(ctx.gateway.log_path) =~ "renewed before it expired"
    answered!(ctx, ctx.main_key)
    assert_rows(ctx, rows)
  end

  @tag stands_in: "OpenAI's endpoints and codex login's browser sign-in"
  test "signing in again on the shared login clears its mark and runs held messages", context do
    {ctx, rows} = sign_in_shared(context, accounts: true)
    path = {"PATH", codex_path!(ctx)}
    ctx = restart(ctx, fn -> forget_codex!(ctx) end, [path])
    ctx = reject(ctx)
    assert await(fn -> shared_login(ctx) == rejected() end), failure(ctx, "not rejected")
    assert route_parked?(ctx)
    before = signed_in_at(ctx)

    held = ask(ctx, ctx.main_key)
    Process.sleep(5_000)
    refute answer?(ctx, ctx.main_key, held)

    script!(ctx, "working")
    {out, code} = run_cli(ctx, ["onboard", "openai"] ++ as_user(ctx), [path])
    File.write!(Path.join(ctx.sandbox.dir, "onboard-again.txt"), out)
    assert code == 0, "onboard exited #{code}: #{out}"

    # Only a sign-in moves signedInAt; a renewal or a usage read does not.
    assert shared_login(ctx) == working(), failure(ctx, "mark not cleared")
    assert signed_in_at(ctx) > (before || 0)
    assert await(fn -> answer?(ctx, ctx.main_key, held) end), failure(ctx, "message still held")
    refute route_parked?(ctx)
    assert_rows(ctx, rows)
  end

  @tag stands_in: "OpenAI's endpoints and codex login's browser sign-in"
  test "a ChatGPT sign-in replaces a shared API key on its account", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    script!(ctx, "working")
    path = {"PATH", codex_path!(ctx)}

    seed = fn ->
      forget_codex!(ctx)
      point_recovery_check!(ctx)
    end

    ctx = restart(ctx, seed, [path | env(ctx, true)])
    assert await(fn -> shared_kind(ctx) == "api_key" end), failure(ctx, "no API key account")

    {out, code} = run_cli(ctx, ["onboard", "openai"] ++ as_user(ctx), [path])
    File.write!(Path.join(ctx.sandbox.dir, "onboard-chatgpt.txt"), out)
    assert code == 0, "onboard exited #{code}: #{out}"

    # Usage reads and automatic switching go by the account's kind.
    assert shared_kind(ctx) == "subscription"
    assert shared_login(ctx) == working()
    assert_rows(ctx, rows)
  end

  test "without provider accounts a renewed sign-in loses its terminal mark", context do
    {ctx, rows} = sign_in_shared(context, accounts: false)
    ctx = reject(ctx)
    assert await(fn -> metadata(ctx)["terminal"] == true end), failure(ctx, "not rejected")

    ctx = renew(ctx)
    assert await(fn -> metadata(ctx)["terminal"] == false end), failure(ctx, "mark not cleared")
    answered!(ctx, ctx.main_key)
    assert_rows(ctx, rows)
  end

  @tag stands_in: "OpenAI's endpoints and codex login's browser sign-in"
  test "a separate account's sign-in is renewed and its mark cleared", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    script!(ctx, "working")
    # The shared login stays the sandbox's API key.
    path = {"PATH", codex_path!(ctx)}

    ctx =
      restart(
        ctx,
        fn ->
          forget_codex!(ctx)
          point_recovery_check!(ctx)
        end,
        [path | env(ctx, true)]
      )

    args = ["onboard", "openai", "--account", "new", "--label", "Second"]
    {out, code} = run_cli(ctx, args ++ as_user(ctx), [path])
    File.write!(Path.join(ctx.sandbox.dir, "onboard.txt"), out)
    assert code == 0, "onboard exited #{code}: #{out}"

    assert [%{"id" => id, "loginState" => "signed_in"}] = separate_accounts(ctx)

    assert [login] =
             Path.wildcard(Path.join(ctx.base_dir, "homes/**/login-homes/*/auth.json"),
               match_dot: true
             )

    write_openai_config!(ctx, Path.dirname(login))

    ctx =
      ctx
      |> Map.put(:sessions, for(n <- ["one", "two"], do: spawn!(ctx, n, ["--account", id])))
      |> reject()

    assert await(fn -> match?([%{"loginState" => "needs_sign_in"}], separate_accounts(ctx)) end),
           failure(ctx, "not rejected")

    ctx = renew(ctx, login)

    assert await(fn -> match?([%{"loginState" => "signed_in"}], separate_accounts(ctx)) end),
           failure(ctx, "mark not cleared")

    assert File.read!(ctx.gateway.log_path) =~
             "sign-in for codex account #{id} on #{E2E.machine()} renewed before it expired"

    answered!(ctx, hd(ctx.sessions))
    assert_rows(ctx, rows)
  end

  # --- the login, as OpenAI and Codex see it ---------------------------------

  # Codex runs with one session open when OpenAI stops accepting the login; the
  # other session is then loaded. Its sign-in check was unavailable when it
  # started, so it asks again for that load.
  defp reject(%{sessions: [open, other]} = ctx) do
    for session <- ctx.sessions, do: answered!(ctx, session)
    script!(ctx, "unavailable")
    ctx = restart(ctx)
    answered!(ctx, open)
    script!(ctx, "rejected")
    ask(ctx, other)
    ctx
  end

  # OpenAI accepts the login again, and its file is six days old, which is when
  # Codex's adapter says it is due.
  defp renew(ctx, login \\ nil) do
    script!(ctx, "working")
    login = login || Path.join(codex_home(ctx), "auth.json")
    restart(ctx, fn -> File.touch!(login, System.os_time(:second) - 6 * 86_400) end)
  end

  defp script!(ctx, codex_login) do
    rules =
      for n <- ?A..?Z,
          do: %{
            "id" => "ask#{<<n>>}",
            "when" => %{"text" => "ASK-#{<<n>>}"},
            "reply" => %{"text" => "DONE-#{<<n>>}"}
          }

    Scripted.script!(ctx.sandbox.scripted, %{
      "codex_login" => codex_login,
      "rules" => rules,
      "default" => %{"text" => "OK"}
    })
  end

  # Starts the sandbox with a ChatGPT login in place of its placeholder API key,
  # and with Codex's own OpenAI provider pointed at the scripted server.
  defp sign_in_shared(context, opts) do
    prepare = fn ctx ->
      home = codex_home(ctx)
      script!(ctx, "working")
      env = env(ctx, Keyword.fetch!(opts, :accounts))
      point_recovery_check!(ctx)
      File.write!(Path.join(home, "auth.json"), login_json("e2e"))
      File.chmod!(Path.join(home, "auth.json"), 0o600)
      write_openai_config!(ctx, home)

      File.write!(
        Path.join([home, ".tightbeam", "credential.json"]),
        JSON.encode!(%{
          "provider" => "openai",
          "kind" => "subscription",
          "onboarded" => true,
          "terminal" => false,
          "last_health" => "onboarded"
        })
      )

      env
    end

    ctx = journey_ctx(context, prepare)
    {ctx, rows} = walk(ctx, ["J0"], %{"codex_login" => "working"})
    script!(ctx, "working")
    answered!(ctx, ctx.main_key)
    {Map.put(ctx, :sessions, [ctx.main_key, spawn!(ctx, "other", [])]), rows}
  end

  defp env(ctx, accounts?) do
    [
      {"CODEX_REFRESH_TOKEN_URL_OVERRIDE", "http://127.0.0.1:#{fake_port(ctx)}/oauth/token"},
      {"TIGHTBEAM_SIGN_IN_RENEWAL", "true"},
      {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", if(accounts?, do: "1", else: "0")}
    ]
  end

  defp fake_port(ctx) do
    config = File.read!(Path.join(codex_home(ctx), "config.toml"))
    [_, port] = Regex.run(~r{http://127\.0\.0\.1:(\d+)/v1}, config)
    port
  end

  # Codex's built-in OpenAI provider, whose account the adapter reports on.
  # The scripted server reads plain request bodies only.
  defp write_openai_config!(ctx, home) do
    fake = "http://127.0.0.1:#{fake_port(ctx)}"

    File.write!(Path.join(home, "config.toml"), """
    model = "#{ctx.leg.model}"
    check_for_update_on_startup = false
    openai_base_url = "#{fake}/v1"
    chatgpt_base_url = "#{fake}/backend-api"

    [analytics]
    enabled = false

    [feedback]
    enabled = false

    [features]
    plugins = false
    apps = false
    enable_request_compression = false
    """)
  end

  # Placeholder bytes in the shape Codex writes for a ChatGPT sign-in, holding
  # the one access token the scripted server accepts.
  defp login_json(refresh_token) do
    {out, 0} =
      System.cmd("python3", [
        "-c",
        "import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); " <>
          "import fake_model as f; print(f.RENEWED_ID_TOKEN); print(f.RENEWED_ACCESS_TOKEN)",
        Path.join(__DIR__, "fake_model")
      ])

    [id_token, access_token] = String.split(out)

    JSON.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => id_token,
        "access_token" => access_token,
        "refresh_token" => refresh_token,
        "account_id" => "e2e-account"
      },
      "last_refresh" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    })
  end

  # The recovery check tells Codex to ignore its own config file, so it would
  # call OpenAI. It runs the engine the sessions launch, so that engine is the
  # bundled one, pointed at the scripted server for that check.
  defp point_recovery_check!(ctx) do
    bin = Path.join(ctx.base_dir, "adapters/node_modules/@openai/codex/bin")
    engine = Path.join(bin, "codex.js")
    real = Path.join(bin, "codex-real.js")
    fake = "http://127.0.0.1:#{fake_port(ctx)}"

    args =
      Enum.flat_map(
        [
          ~s(openai_base_url="#{fake}/v1"),
          ~s(chatgpt_base_url="#{fake}/backend-api"),
          "features.enable_request_compression=false",
          "analytics.enabled=false"
        ],
        &["-c", &1]
      )

    File.rename!(engine, real)

    File.write!(engine, """
    #!/usr/bin/env node
    if (process.argv.includes("--ignore-user-config")) {
      process.argv.splice(2, 0, ...#{JSON.encode!(args)});
    }
    await import(#{JSON.encode!(real)});
    """)

    File.chmod!(engine, 0o755)
  end

  # A PATH whose `codex login --device-auth` skips the browser: it prints a code
  # and writes the login where Codex does. Anything else runs the real one.
  defp codex_path!(ctx) do
    dir = Path.join(ctx.sandbox.dir, "codex-stand-in")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "login.json"), login_json("e2e-second"))
    real = System.find_executable("codex") || flunk("no codex CLI on PATH")
    path = Path.join(dir, "codex")

    File.write!(path, """
    #!/bin/sh
    if [ "$1" = login ]; then
      echo "Enter this one-time code"
      echo "ABCD-12345"
      umask 077
      cat '#{dir}/login.json' > "$CODEX_HOME/auth.json"
      exit 0
    fi
    exec '#{real}' "$@"
    """)

    File.chmod!(path, 0o755)
    dir <> ":" <> System.get_env("PATH", "")
  end

  # The gateway's first boot wrote `<base>/bin/codex`, which runs the `codex` it
  # found then. Without it, the next boot writes one for the PATH it has now.
  defp forget_codex!(ctx), do: File.rm!(Path.join(ctx.base_dir, "bin/codex"))

  # --- driving the gateway ---------------------------------------------------

  # An earlier boot's log is moved aside, so a line found is from this one.
  defp restart(ctx, while_stopped \\ fn -> :ok end, env \\ []) do
    log = ctx.gateway.log_path

    stopped = fn ->
      while_stopped.()
      File.rename!(log, log <> ".boot-#{System.unique_integer([:positive])}")
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, stopped, env)
    %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
  end

  defp spawn!(ctx, name, args) do
    out =
      cli!(
        ctx,
        ["spawn", "--display", "Codex #{name}", "--name", "e2e:codex-#{name}"] ++
          ["--harness", "codex", "--key", "codex-#{name}"] ++ args
      )

    spawned = JSON.decode!(out)
    key = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
    assert is_binary(key), "spawn returned no session: #{out}"
    key
  end

  # Each question has its own letter, so its answer is told from any other.
  defp ask(ctx, session) do
    n = Process.get(:asked, ?A)
    Process.put(:asked, n + 1)
    cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer ASK-#{<<n>>}"])
    "DONE-#{<<n>>}"
  end

  defp answered!(ctx, session) do
    answer = ask(ctx, session)

    assert await(fn -> answer?(ctx, session, answer) end),
           failure(ctx, "no #{answer} from #{session}")
  end

  defp answer?(ctx, session, answer) do
    ctx.base_dir
    |> Substrate.messages(session)
    |> Enum.any?(&(&1["role"] == "assistant" and to_string(&1["content"]) =~ answer))
  end

  defp capacity!(ctx), do: cli!(ctx, ["capacity", "--refresh", "--json"])

  # --- what Tightbeam recorded -----------------------------------------------

  defp rejected, do: ["needs_sign_in", "rejected_by_provider"]
  defp working, do: ["signed_in", "ok"]

  defp shared_login(ctx) do
    case Substrate.query(
           ctx.base_dir,
           "SELECT loginState, loginReason FROM provider_accounts " <>
             "WHERE harness='codex' AND slot='shared'"
         ) do
      [row] -> [row["loginState"], row["loginReason"]]
      other -> other
    end
  end

  defp shared_kind(ctx) do
    case Substrate.query(
           ctx.base_dir,
           "SELECT kind FROM provider_accounts WHERE harness='codex' AND slot='shared'"
         ) do
      [row] -> row["kind"]
      _ -> nil
    end
  end

  defp signed_in_at(ctx) do
    [row] =
      Substrate.query(
        ctx.base_dir,
        "SELECT signedInAt FROM provider_accounts WHERE harness='codex' AND slot='shared'"
      )

    row["signedInAt"]
  end

  defp separate_accounts(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id, loginState, loginReason FROM provider_accounts " <>
        "WHERE harness='codex' AND slot LIKE 'acct_%'"
    )
  end

  defp rejections(ctx) do
    ctx.base_dir
    |> Substrate.query("SELECT signedInAt FROM account_login_failures")
    |> Enum.map(& &1["signedInAt"])
  end

  defp route_parked?(ctx),
    do: Substrate.query(ctx.base_dir, "SELECT adapterKey FROM account_route_parks") != []

  defp auth_incidents(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT state FROM harness_health_incidents " <>
        "WHERE harness='codex' AND failureClass='auth-dead'"
    )
  end

  defp metadata(ctx) do
    [codex_home(ctx), ".tightbeam", "credential.json"]
    |> Path.join()
    |> File.read!()
    |> JSON.decode!()
  end

  defp failure(ctx, what) do
    requests =
      ctx.sandbox.scripted
      |> Scripted.requests()
      |> Enum.map(&"#{&1["path"]} #{&1["rule"]} #{&1["reply"]}")
      |> Enum.take(-40)

    log =
      ctx.gateway.log_path
      |> File.stream!()
      |> Enum.reject(&(&1 =~ "database startup call" or &1 == "\n"))
      |> Enum.take(-120)

    "#{what}\nlast requests:\n#{Enum.join(requests, "\n")}\ngateway log:\n#{log}"
  end

  defp await(check, deadline \\ System.monotonic_time(:millisecond) + @wait_ms) do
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

  defp codex_home(ctx), do: Path.join([ctx.base_dir, "homes", E2E.machine(), "codex"])
  defp as_user(ctx), do: ["--as-user", ctx.client.user_id]

  defp cli!(ctx, args) do
    {out, code} = run_cli(ctx, args ++ as_user(ctx))
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    out
  end

  defp run_cli(ctx, args, env \\ []) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
      cd: ctx.sandbox.dir,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir} | env
      ]
    )
  end
end
