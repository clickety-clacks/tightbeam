defmodule Tightbeam.E2E.CodexEngineStartUsageLimitTest do
  # Before a Codex engine serves sessions, its start-up check asks the model for
  # a reply. When the account is already out of usage, that check meets the
  # limit, not the message that started the engine. It counts as the account's
  # usage limit all the same: the message waits, or runs on an account that has
  # room, and no engine failure is reported.
  #
  # The packaged gateway, the hold, its recovery turn, the engines and the
  # adapter are real; the refusals come from the scripted model server. A
  # recovery turn tells Codex to ignore the user's config, which is also where
  # the sandbox points Codex at that server, so the bundled engine here runs
  # with that one option removed. OpenAI's device sign-in is stood in for by a
  # `codex` on the sign-in's PATH that writes a placeholder login.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Scripted}

  @moduletag timeout: 900_000

  @default %{"text" => "OK"}
  @start_check "tightbeam-gate-probe"

  test "a message to an account already out of usage waits for it", context do
    {ctx, rows} = prepare(context)
    ctx = restart(ctx, out_of_usage(), [])

    ctx = post(ctx, "first message")
    assert await_hold(ctx, "open", 60_000) == "open"
    refute_engine_failure(ctx)

    ctx = post(ctx, "second message")
    assert Enum.all?(turns(ctx, "second message"), &(&1["status"] == "queued"))

    Scripted.script!(ctx.sandbox.scripted, %{"default" => @default})
    assert await_hold(ctx, "resolved", 300_000) == "resolved"
    await_delivered!(ctx, "first message")
    await_delivered!(ctx, "second message")
    refute_engine_failure(ctx)
    assert_rows(ctx, rows)
  end

  @tag stands_in: "OpenAI's device sign-in (codex login)"
  test "a message waits when every account is already out of usage", context do
    {ctx, rows, accounts} = prepare_two_accounts(context)
    ctx = restart(ctx, out_of_usage(), [])

    ctx = post(ctx, "first message")
    assert await_hold(ctx, "open", 60_000) == "open"
    assert limited(ctx) == Enum.sort(Map.values(accounts))
    refute_engine_failure(ctx)

    Scripted.script!(ctx.sandbox.scripted, %{"default" => @default})
    assert await_hold(ctx, "resolved", 300_000) == "resolved"
    await_delivered!(ctx, "first message")
    assert_rows(ctx, rows)
  end

  @tag stands_in: "OpenAI's device sign-in (codex login)"
  test "a message moves on from an account already out of usage", context do
    {ctx, rows, %{"one" => one, "two" => two}} = prepare_two_accounts(context)
    ctx = restart(ctx, out_of_usage("one"), [])

    ctx = post(ctx, "first message")
    assert %{"accountId" => ^two} = await_delivered!(ctx, "first message")
    assert limited(ctx) == [one]
    assert hold(ctx) == nil
    refute_engine_failure(ctx)
    assert_rows(ctx, rows)
  end

  # Every request is refused as out of usage, or only those of one account.
  defp out_of_usage(account \\ nil) do
    rules =
      for text <- [@start_check, "message"] do
        %{
          "id" => "out of usage: #{text}",
          "when" => %{"text" => text, "account" => account},
          "reply" => %{"usage_limit" => true}
        }
      end

    %{"rules" => rules, "default" => @default}
  end

  defp prepare(context) do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    point_recovery_turn!(ctx)
    {ctx, rows}
  end

  # Two signed-in subscriptions, "one" serving, with automatic switching on.
  defp prepare_two_accounts(context) do
    {ctx, rows} = prepare(context)

    ctx =
      restart(ctx, %{"default" => @default}, [{"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}])

    accounts = Map.new(["one", "two"], &{&1, sign_in!(ctx, &1)})
    cli!(ctx, ["config", "set", "account-switching", "on", "--harness", "codex"])
    cli!(ctx, ["accounts", "use", accounts["one"]])
    {ctx, rows, accounts}
  end

  defp restart(ctx, script, env) do
    client = SimClient.disconnect(ctx.client)

    stopped = fn ->
      Scripted.script!(ctx.sandbox.scripted, script)
      :ok
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, stopped, env)
    {:ok, client} = SimClient.reconnect(client)
    %{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}
  end

  # The client may have been idle for minutes, so its connection may be gone.
  defp post(ctx, text) do
    {:ok, client} = ctx.client |> SimClient.disconnect() |> SimClient.reconnect()
    {:ok, client, _id} = SimClient.post(client, ctx.main_key, text)
    %{ctx | client: client}
  end

  defp turns(ctx, text) do
    Substrate.query(
      ctx.base_dir,
      "SELECT * FROM turns WHERE sessionKey='#{ctx.main_key}' AND prompt LIKE '%#{text}%' ORDER BY seq"
    )
  end

  defp await_delivered!(ctx, text) do
    delivered = fn -> Enum.find(turns(ctx, text), &(&1["status"] == "delivered")) end

    turn =
      await(delivered, 180_000) ||
        flunk("#{inspect(text)} never ran; its turns: #{inspect(turns(ctx, text))}")

    assert Enum.any?(
             Substrate.messages(ctx.base_dir, ctx.main_key),
             &(&1["role"] == "assistant" and &1["replyToMessageId"] == turn["messageId"])
           ),
           "#{inspect(text)} ran without an answer: #{inspect(turn)}"

    turn
  end

  defp hold(ctx) do
    case Substrate.query(
           ctx.base_dir,
           "SELECT state FROM harness_health_incidents WHERE failureClass='rate-limit-dead'"
         ) do
      [%{"state" => state}] -> state
      [] -> nil
    end
  end

  defp await_hold(ctx, wanted, timeout_ms) do
    await(fn -> if hold(ctx) == wanted, do: wanted end, timeout_ms) || hold(ctx)
  end

  defp await(check, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      cond do
        found = check.() -> {:ok, found}
        System.monotonic_time(:millisecond) > deadline -> {:ok, nil}
        true -> Process.sleep(500)
      end
    end)
    |> Enum.find_value(fn
      {:ok, found} -> {found}
      _ -> nil
    end)
    |> elem(0)
  end

  # The accounts with a standing usage limit.
  defp limited(ctx) do
    ctx.base_dir
    |> Substrate.query("SELECT accountId FROM account_limits WHERE clearedAt IS NULL")
    |> Enum.map(& &1["accountId"])
    |> Enum.sort()
  end

  # Each failed attempt names the usage limit, never an engine that can't start.
  defp refute_engine_failure(ctx) do
    failed =
      Substrate.query(ctx.base_dir, "SELECT error FROM turns WHERE status LIKE 'failed%'")

    assert failed != []

    for %{"error" => error} <- failed do
      assert error =~ ~r/usage limit/i
      refute error =~ "adapter_unavailable"
    end
  end

  defp point_recovery_turn!(ctx) do
    bundled = Path.join(ctx.base_dir, "adapters/node_modules/@openai/codex/bin/codex.js")
    real = Path.join(Path.dirname(bundled), "codex-real.js")
    File.rename!(bundled, real)

    File.write!(bundled, """
    #!/usr/bin/env node
    if (process.argv.includes("--ignore-user-config")) {
      process.argv = process.argv.filter(arg => arg !== "--ignore-user-config");
      process.env.FAKE_MODEL_API_KEY = "placeholder";
    }
    await import(#{JSON.encode!(real)});
    """)

    File.chmod!(bundled, 0o755)
  end

  # Signs in a subscription whose model requests name it to the scripted server.
  defp sign_in!(ctx, name) do
    bin = Path.join(ctx.sandbox.dir, "sign-in-#{name}")
    File.mkdir_p!(bin)
    home = Path.join([ctx.base_dir, "homes", E2E.machine(), "codex"])

    config =
      home
      |> Path.join("config.toml")
      |> File.read!()
      |> String.replace(~r{(http://127\.0\.0\.1:\d+)/v1}, "\\1/account/#{name}/v1")

    assert config =~ "/account/#{name}/v1"
    File.write!(Path.join(bin, "config.toml"), config)
    File.write!(Path.join(bin, "login.json"), JSON.encode!(placeholder_login(name)))

    File.write!(Path.join(bin, "codex"), """
    #!/bin/sh
    umask 077
    cp '#{bin}/login.json' "$CODEX_HOME/auth.json"
    cp '#{bin}/config.toml' "$CODEX_HOME/config.toml"
    printf 'Enter this one-time code\\nE2E0-00000\\n'
    """)

    File.chmod!(Path.join(bin, "codex"), 0o755)

    {out, code} = run_cli(ctx, ["onboard", "openai", "--account", "new", "--label", name], bin)
    assert code == 0, "signing in #{name} exited #{code}: #{out}"

    assert [%{"id" => id}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT id FROM provider_accounts WHERE label='#{name}' AND loginState='signed_in'"
             )

    id
  end

  # Placeholder bytes in the shape Codex writes for a ChatGPT sign-in.
  defp placeholder_login(name) do
    auth = %{
      "chatgpt_plan_type" => "pro",
      "chatgpt_account_id" => "e2e-#{name}",
      "chatgpt_user_id" => "e2e-user-#{name}"
    }

    claims = %{"exp" => 4_102_444_800, "https://api.openai.com/auth" => auth}

    %{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => unsigned_jwt(Map.put(claims, "email", "#{name}@example.invalid")),
        "access_token" => unsigned_jwt(claims),
        "refresh_token" => "e2e-refresh",
        "account_id" => "e2e-#{name}"
      },
      "last_refresh" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  defp unsigned_jwt(claims) do
    part = &Base.url_encode64(JSON.encode!(&1), padding: false)
    part.(%{"alg" => "none", "typ" => "JWT"}) <> "." <> part.(claims) <> ".e2e"
  end

  defp cli!(ctx, args) do
    {out, code} = run_cli(ctx, args)
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    out
  end

  defp run_cli(ctx, args, path \\ nil) do
    paths = Enum.reject([path, System.get_env("PATH")], &is_nil/1)

    System.cmd(
      Path.join(ctx.base_dir, "bin/tightbeam"),
      args ++ ["--as-user", ctx.client.user_id],
      cd: ctx.sandbox.dir,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir},
        {"PATH", Enum.join(paths, ":")}
      ],
      stderr_to_stdout: true
    )
  end
end
