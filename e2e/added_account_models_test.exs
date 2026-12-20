defmodule Tightbeam.E2E.AddedAccountModelsTest do
  # A harness signed in only through an added account, with no shared login on
  # the machine, can be chosen and used like any other. Its model list comes
  # from that account, and sessions start on it, pinned or not, and move to it
  # from another harness.
  #
  # The packaged gateway, its CLI, the real Codex and its real ACP adapter run
  # here. OpenAI is the scripted model server. Its account lists two models: one
  # that no built-in list names, so only the account's own list can show it, and
  # the leg's, which Codex itself knows and the sessions run on.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Scripted}

  @moduletag timeout: 15 * 60_000
  @wait_ms 180_000
  @listed "e2e-account-model"

  @tag stands_in:
         "OpenAI's endpoints, codex login's browser sign-in, and a Claude login no turn uses"
  test "a harness with only an added account lists its models and runs sessions", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    script!(ctx)
    path = {"PATH", codex_path!(ctx)}

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn -> only_claude_signed_in!(ctx) end, [
        path,
        {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}
      ])

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    id = onboard_added!(ctx, path)
    refute File.exists?(Path.join(codex_home(ctx), "auth.json"))

    listed = [ctx.leg.model, @listed]

    assert await(fn -> listed -- codex_models(ctx) == [] end),
           failure(ctx, "#{inspect(listed)} not listed, only #{inspect(codex_models(ctx))}")

    codex = ["--harness", "codex", "--model", ctx.leg.model, "--effort", "medium"]
    answered!(ctx, spawn!(ctx, "pinned", codex ++ ["--account", id]))
    answered!(ctx, spawn!(ctx, "unpinned", codex))

    second = onboard_added!(ctx, path, "Second")
    assert await(fn -> serving_account(ctx) == nil end)
    cli!(ctx, ["accounts", "disable", second])
    assert await(fn -> serving_account(ctx) == id end)

    # The explicit choice also applies when switching an unpinned session.
    cli!(ctx, ["accounts", "use", id])

    moved = spawn!(ctx, "moved", ["--harness", "claude", "--model", "claude-haiku-5-5"])
    cli!(ctx, ["tune", "--session", moved] ++ codex)
    answered!(ctx, moved)

    assert_rows(ctx, rows)
  end

  # The shared login's incident holds its messages, so only that login working
  # again may end it. A list read with the added account must not.
  @tag stands_in: "OpenAI's endpoints and codex login's browser sign-in"
  test "an added account does not clear a rejected shared login", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    script!(ctx)
    path = {"PATH", codex_path!(ctx)}

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn -> rejected_shared_login!(ctx) end, [
        path,
        {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"},
        {"CODEX_REFRESH_TOKEN_URL_OVERRIDE", "http://127.0.0.1:#{fake_port(ctx)}/oauth/token"}
      ])

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    assert await(fn -> incidents(ctx) == ["open"] end), failure(ctx, "no incident opened")
    park_shared_adapter!(ctx)

    id = onboard_added!(ctx, path)
    assert_shared_only_fence(ctx)

    cli!(ctx, ["accounts", "use", id])
    assert_shared_only_fence(ctx)

    # The mark a session's rejected sign-in leaves, without which the model list
    # would not turn to the added account, and the record a sign-in leaves. At its
    # next start the gateway sees that record is newer than the incident and runs
    # the recovery check, with the login still refused.
    {:ok, sandbox} =
      Sandbox.restart(
        ctx.sandbox,
        fn ->
          write_shared_metadata!(ctx, %{"terminal" => true, "last_health" => "revoked"})
          record_sign_in!(ctx)
        end,
        []
      )

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    assert await(fn -> recoveries(ctx) != [] end), failure(ctx, "no recovery check ran")
    assert incidents(ctx) == ["open"], "the added account ended it: #{inspect(recoveries(ctx))}"

    assert_shared_only_fence(ctx)
    codex = ["--harness", "codex", "--model", ctx.leg.model, "--effort", "medium"]
    answered!(ctx, spawn!(ctx, "serving", codex))

    assert await(fn -> @listed in codex_models(ctx) end),
           failure(ctx, "serving account model was hidden by the shared incident")

    assert incidents(ctx) == ["open"]

    assert [%{"adapterKey" => _}] =
             Substrate.query(ctx.base_dir, "SELECT adapterKey FROM harness_park_fences")

    assert [%{"state" => "open"}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT state FROM harness_health_incidents WHERE id='e2e-usage-incident'"
             )

    # A route-wide park still prevents new starts on the added account.
    write_state!(
      ctx,
      "INSERT INTO account_route_parks (adapterKey) VALUES ('codex:shared@#{E2E.machine()}')"
    )

    {_, exit_code} =
      run_cli(
        ctx,
        ["spawn", "--display", "E2E held", "--name", "e2e:held"] ++ codex ++ as_user(ctx)
      )

    assert exit_code == 1

    assert_rows(ctx, rows)
  end

  @tag stands_in: "OpenAI's endpoints and codex login's browser sign-in"
  test "shared usage recovery leaves the serving added engine running", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [
        %{
          "id" => "limit",
          "when" => %{"text" => "exhaust shared"},
          "reply" => %{"usage_limit" => true}
        }
      ],
      "default" => %{"text" => "OK"}
    })

    cli!(ctx, ["wake", "--session", ctx.main_key, "--prompt", "exhaust shared"])
    assert await(fn -> usage_incidents(ctx) != [] end), failure(ctx, "no shared usage incident")
    assert [%{"id" => hold, "state" => "open"}] = usage_incidents(ctx)

    path = {"PATH", codex_path!(ctx)}

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn -> File.rm!(Path.join(ctx.base_dir, "bin/codex")) end, [
        path,
        {"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}
      ])

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    script!(ctx)
    id = onboard_added!(ctx, path)
    cli!(ctx, ["accounts", "use", id])
    assert_shared_only_fence(ctx)

    codex = ["--harness", "codex", "--model", ctx.leg.model, "--effort", "medium"]
    serving = spawn!(ctx, "serving", codex)
    answered!(ctx, serving)

    [launch] = added_launches(ctx, id)
    point_recovery_check!(ctx)
    write_stand_in_login!(ctx, "e2e-replacement-refresh", "e2e-replacement-account")
    cli!(ctx, ["onboard", "openai"], [path])

    assert await(fn -> usage_incidents(ctx) == [%{"id" => hold, "state" => "resolved"}] end),
           failure(
             ctx,
             "shared usage recovery did not finish: #{inspect(recovery_checks(ctx, hold))}"
           )

    assert [%{"sharedAccount" => "shared", "outcome" => "succeeded"}] =
             Enum.map(recovery_checks(ctx, hold), &Map.take(&1, ["sharedAccount", "outcome"]))

    assert serving_account(ctx) == id
    assert added_launches(ctx, id) == [launch]
    assert [] == Substrate.query(ctx.base_dir, "SELECT adapterKey FROM account_route_parks")
    answered!(ctx, serving)

    assert_rows(ctx, rows)
  end

  defp usage_incidents(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id, state FROM harness_health_incidents WHERE failureClass='rate-limit-dead'"
    )
  end

  defp recovery_checks(ctx, hold) do
    Substrate.query(
      ctx.base_dir,
      "SELECT sharedAccount, outcome, errorExcerpt FROM harness_health_recovery_checks WHERE holdId='#{hold}'"
    )
  end

  defp added_launches(ctx, id) do
    Substrate.query(
      ctx.base_dir,
      "SELECT launchId FROM harness_processes WHERE preset='#{id}' AND state='running'"
    )
  end

  defp serving_account(ctx) do
    case Substrate.query(
           ctx.base_dir,
           "SELECT accountId FROM account_serving WHERE harness='codex'"
         ) do
      [%{"accountId" => id}] -> id
      [] -> nil
    end
  end

  defp onboard_added!(ctx, path, label \\ "Only") do
    existing = added_logins(ctx)

    if label == "Second" do
      write_stand_in_login!(ctx, "e2e-other-refresh", "e2e-other-account")
    end

    args = ["onboard", "openai", "--account", "new", "--label", label]
    {out, code} = run_cli(ctx, args ++ as_user(ctx), [path])
    File.write!(Path.join(ctx.sandbox.dir, "onboard.txt"), out)
    assert code == 0, "onboard exited #{code}: #{out}"
    [%{"id" => id}] = Substrate.query(ctx.base_dir, accounts_sql(label))
    assert [login] = added_logins(ctx) -- existing

    write_openai_config!(ctx, Path.dirname(login))
    id
  end

  defp write_stand_in_login!(ctx, refresh, account) do
    path = Path.join([ctx.sandbox.dir, "codex-stand-in", "login.json"])
    File.write!(path, login_json(refresh, account))
  end

  # The recovery probe ignores Codex's user config. Give just that invocation
  # the same scripted endpoints as the session engine.
  defp point_recovery_check!(ctx) do
    engine = Path.join(ctx.base_dir, "adapters/node_modules/@openai/codex/bin/codex.js")
    upstream = Path.join(Path.dirname(engine), "codex-real.js")
    fake = "http://127.0.0.1:#{fake_port(ctx)}"

    options = [
      "-c",
      ~s(openai_base_url="#{fake}/v1"),
      "-c",
      ~s(chatgpt_base_url="#{fake}/backend-api"),
      "-c",
      "features.enable_request_compression=false",
      "-c",
      "analytics.enabled=false"
    ]

    File.rename!(engine, upstream)

    File.write!(engine, """
    #!/usr/bin/env node
    if (process.argv.includes("--ignore-user-config")) {
      process.argv.splice(2, 0, ...#{JSON.encode!(options)});
    }
    await import("./codex-real.js");
    """)

    File.chmod!(engine, 0o755)
  end

  defp added_logins(ctx) do
    Path.wildcard(Path.join(ctx.base_dir, "homes/**/login-homes/*/auth.json"), match_dot: true)
  end

  defp record_sign_in!(ctx) do
    sql =
      "INSERT INTO condition_facts (ts, kind, scope, origin) VALUES " <>
        "(#{System.system_time(:millisecond)}, 'credential-present', " <>
        "'#{E2E.machine()}:openai', 'process:tightbeam')"

    write_state!(ctx, sql)
  end

  defp park_shared_adapter!(ctx) do
    key = "codex:shared@#{E2E.machine()}"
    now = System.system_time(:millisecond)

    write_state!(
      ctx,
      """
      BEGIN;
      INSERT INTO harness_park_fences (adapterKey, requestedAt) VALUES ('#{key}', #{now});
      INSERT INTO harness_health_observations
        (id, correlationId, harness, host, failureClass, evidenceKind, observedAt, cause, principal)
        VALUES ('e2e-usage-observation', 'e2e-usage-observation', 'codex', '#{E2E.machine()}',
                'rate-limit-dead', 'authoritative-provider', #{now}, 'test usage limit', 'process:tightbeam');
      INSERT INTO harness_health_incidents
        (id, harness, host, failureClass, state, openedAt, openObservationId)
        VALUES ('e2e-usage-incident', 'codex', '#{E2E.machine()}', 'rate-limit-dead',
                'open', #{now}, 'e2e-usage-observation');
      COMMIT;
      """
    )
  end

  defp assert_shared_only_fence(ctx) do
    assert [%{"adapterKey" => _}] =
             Substrate.query(ctx.base_dir, "SELECT adapterKey FROM harness_park_fences")

    assert [] == Substrate.query(ctx.base_dir, "SELECT adapterKey FROM account_route_parks")
    assert [] == Substrate.query(ctx.base_dir, "SELECT accountId FROM account_recovery_due")
  end

  defp write_state!(ctx, sql) do
    {out, code} =
      System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), sql], stderr_to_stdout: true)

    assert code == 0, out
    :ok
  end

  defp incidents(ctx) do
    sql = "SELECT state FROM terminal_credential_incidents WHERE harness='codex'"
    for row <- Substrate.query(ctx.base_dir, sql), do: row["state"]
  end

  defp recoveries(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT outcomeClass FROM terminal_credential_observations WHERE kind='recovery-outcome'"
    )
  end

  # A shared login whose access token OpenAI refuses and whose renewal it refuses.
  defp rejected_shared_login!(ctx) do
    login = JSON.decode!(login_json("e2e-rejected-refresh"))
    login = put_in(login, ["tokens", "access_token"], login["tokens"]["id_token"])
    file = Path.join(codex_home(ctx), "auth.json")
    File.write!(file, JSON.encode!(login))
    File.chmod!(file, 0o600)

    write_shared_metadata!(ctx, %{})
    File.rm!(Path.join(ctx.base_dir, "bin/codex"))
  end

  defp write_shared_metadata!(ctx, marks) do
    metadata = %{"provider" => "openai", "kind" => "subscription", "onboarded" => true}

    File.write!(
      Path.join([codex_home(ctx), ".tightbeam", "credential.json"]),
      JSON.encode!(Map.merge(metadata, marks))
    )
  end

  # No Codex login on the machine, and a Claude one so that a session can start
  # on another harness. `<base>/bin/codex` runs the `codex` the first boot found;
  # without it the next boot writes one for the PATH it has now.
  defp only_claude_signed_in!(ctx) do
    File.rm!(Path.join(codex_home(ctx), "auth.json"))
    File.rm!(Path.join([codex_home(ctx), ".tightbeam", "credential.json"]))
    File.rm!(Path.join(ctx.base_dir, "bin/codex"))

    claude = Path.join([ctx.base_dir, "homes", E2E.machine(), "claude"])
    File.mkdir_p!(Path.join(claude, ".tightbeam"))
    file = Path.join(claude, ".credentials.json")

    File.write!(
      file,
      JSON.encode!(%{
        "claudeAiOauth" => %{
          "accessToken" => "e2e-placeholder",
          "refreshToken" => "e2e-placeholder",
          "expiresAt" => 4_102_444_800_000,
          "scopes" => ["user:inference"],
          "subscriptionType" => "max"
        }
      })
    )

    File.chmod!(file, 0o600)

    File.write!(
      Path.join([claude, ".tightbeam", "credential.json"]),
      JSON.encode!(%{"onboarded" => true, "kind" => "subscription"})
    )
  end

  defp script!(ctx) do
    rules =
      for n <- ?A..?C,
          do: %{
            "id" => "ask#{<<n>>}",
            "when" => %{"text" => "ASK-#{<<n>>}"},
            "reply" => %{"text" => "DONE-#{<<n>>}"}
          }

    Scripted.script!(ctx.sandbox.scripted, %{
      "codex_login" => "working",
      "models" => [ctx.leg.model, @listed],
      "rules" => rules,
      "default" => %{"text" => "OK"}
    })
  end

  defp codex_models(ctx) do
    list = ctx |> cli!(["list"]) |> JSON.decode!()
    for %{"id" => id} <- get_in(list, ["models", E2E.machine(), "codex"]) || [], do: id
  end

  defp accounts_sql(label),
    do:
      "SELECT id FROM provider_accounts WHERE harness='codex' AND slot LIKE 'acct_%' " <>
        "AND loginState='signed_in' AND label='#{label}'"

  defp spawn!(ctx, name, args) do
    out = cli!(ctx, ["spawn", "--display", "E2E #{name}", "--name", "e2e:#{name}"] ++ args)
    assert %{"sessionKey" => key} = JSON.decode!(out)
    key
  end

  # Each question has its own letter, so its answer is told from any other.
  defp answered!(ctx, session) do
    n = Process.get(:asked, ?A)
    Process.put(:asked, n + 1)
    cli!(ctx, ["wake", "--session", session, "--prompt", "Please answer ASK-#{<<n>>}"])

    assert await(fn ->
             ctx.base_dir
             |> Substrate.messages(session)
             |> Enum.any?(
               &(&1["role"] == "assistant" and to_string(&1["content"]) =~ "DONE-#{<<n>>}")
             )
           end),
           failure(ctx, "no DONE-#{<<n>>} from #{session}\n#{turn_diagnostics(ctx, session)}")
  end

  defp turn_diagnostics(ctx, session) do
    [
      "SELECT status, accountId, error FROM turns WHERE sessionKey='#{session}'",
      "SELECT accountId, reason FROM account_serving WHERE harness='codex'",
      "SELECT adapterKey FROM harness_park_fences",
      "SELECT adapterKey FROM account_route_parks",
      "SELECT accountId FROM account_reset_trials"
    ]
    |> Enum.map_join("\n", fn sql -> inspect(Substrate.query(ctx.base_dir, sql)) end)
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
  defp login_json(refresh_token, account_id \\ "e2e-account") do
    {out, 0} =
      System.cmd("python3", [
        "-c",
        "import sys; sys.dont_write_bytecode = True; sys.path.insert(0, sys.argv[1]); " <>
          "import fake_model as f; print(f.id_token(sys.argv[2])); print(f.RENEWED_ACCESS_TOKEN)",
        Path.join(__DIR__, "fake_model"),
        account_id
      ])

    [id_token, access_token] = String.split(out)

    JSON.encode!(%{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => id_token,
        "access_token" => access_token,
        "refresh_token" => refresh_token,
        "account_id" => account_id
      },
      "last_refresh" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    })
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

  defp cli!(ctx, args, env \\ []) do
    {out, code} = run_cli(ctx, args ++ as_user(ctx), env)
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
