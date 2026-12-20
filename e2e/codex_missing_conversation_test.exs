defmodule Tightbeam.E2E.CodexMissingConversationTest do
  # A Codex conversation that was created and never prompted is not stored, so
  # it is gone once its engine restarts. A session on an added account then gets
  # a fresh conversation, and its waiting message runs there once.
  #
  # The adapter and engine that answer for the missing conversation are real, as
  # is the packaged CLI's sign-in of the second account. OpenAI's device sign-in
  # is stood in for by a `codex` on the sign-in's PATH that writes a placeholder
  # login and points the new account at the scripted model server.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Scripted}

  @env [{"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", "1"}]

  for {mode, value} <- [{"disabled", "0"}, {"enabled", "1"}] do
    @tag provider_accounts: value
    test "a Codex app-server restart preserves delivery with provider accounts #{mode}",
         context do
      ctx =
        journey_ctx(context, fn _ ->
          [{"TIGHTBEAM_PROVIDER_ACCOUNTS_ENABLED", context.provider_accounts}]
        end)

      {ctx, rows} = walk(ctx, ["J0"])
      spawned = cli!(ctx, ["spawn", "--display", "Switch to Codex", "--harness", "claude"])
      key = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
      assert is_binary(key), "spawn returned no session: #{inspect(spawned)}"

      cli!(ctx, ["tune", "--session", key, "--harness", "codex", "--model", ctx.leg.model])
      assert %{"harnessSessionId" => lost} = List.last(pointers(ctx, key))
      assert Substrate.turns_for_session(ctx.base_dir, key) == []

      {adapter_pid, app_server_pid} = stop_app_server(ctx)

      Scripted.script!(ctx.sandbox.scripted, %{
        "rules" => [
          %{
            "id" => "waiting",
            "when" => %{"text" => "still there"},
            "reply" => %{"text" => "Yes."}
          },
          %{
            "id" => "followup",
            "when" => %{"text" => "follow up"},
            "reply" => %{"text" => "Still here."}
          }
        ],
        "default" => %{"text" => "OK"}
      })

      ctx = post_and_await(ctx, key, "are you still there?")
      assert {^adapter_pid, fresh_pid} = codex_processes(ctx)
      assert fresh_pid != app_server_pid
      recovered_pointers = pointers(ctx, key)

      assert %{"harnessSessionId" => fresh, "reason" => "fallback"} =
               List.last(recovered_pointers)

      assert fresh != lost
      assert [_once] = Substrate.turns_for_session(ctx.base_dir, key)
      assert ["Yes."] = replies(ctx, key)
      assert [_once] = prompts_in_codex(ctx, fresh)

      # Once the conversation has messages, the adapter can reopen it.
      assert {^adapter_pid, ^fresh_pid} = stop_app_server(ctx)
      ctx = post_and_await(ctx, key, "follow up")
      assert {^adapter_pid, reopened_pid} = codex_processes(ctx)
      assert reopened_pid != fresh_pid
      assert pointers(ctx, key) == recovered_pointers
      assert ["Yes.", "Still here."] = replies(ctx, key)
      assert_rows(ctx, rows)
    end
  end

  @tag stands_in: "OpenAI's device sign-in (codex login)"
  test "a session on an added account replaces a conversation Codex no longer has", context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    ctx = restart(ctx)
    account = sign_in_second_account!(ctx)

    spawned =
      cli!(
        ctx,
        ["spawn", "--display", "Second account", "--name", "e2e:second-account"] ++
          ["--account", account, "--key", "second-#{System.unique_integer([:positive])}"]
      )

    key = spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
    assert is_binary(key), "spawn returned no session: #{inspect(spawned)}"

    # Choosing the model before the first message creates the conversation.
    cli!(ctx, ["tune", "--session", key, "--model", ctx.leg.model])
    assert [%{"harnessSessionId" => lost}] = pointers(ctx, key)
    assert Substrate.turns_for_session(ctx.base_dir, key) == []

    ctx = restart(ctx)

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [
        %{"id" => "waiting", "when" => %{"text" => "still there"}, "reply" => %{"text" => "Yes."}}
      ],
      "default" => %{"text" => "OK"}
    })

    {:ok, client, id} = SimClient.post(ctx.client, key, "are you still there?")
    assert {:ok, turn} = Substrate.await_turn_terminal(ctx.base_dir, id, 60_000)
    assert turn["status"] == "delivered", "the waiting message failed: #{inspect(turn)}"

    assert %{"harnessSessionId" => fresh, "reason" => "fallback"} =
             List.last(pointers(ctx, key))

    assert fresh != lost

    assert [_once] = Substrate.turns_for_session(ctx.base_dir, key)
    assert ["Yes."] = replies(ctx, key)
    assert [_once] = prompts_in_codex(ctx, fresh)

    assert_rows(%{ctx | client: client}, rows)
  end

  defp restart(ctx) do
    client = SimClient.disconnect(ctx.client)
    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, fn -> :ok end, @env)
    {:ok, client} = SimClient.reconnect(client)
    %{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}
  end

  defp codex_processes(ctx) do
    {ps, 0} = System.cmd("ps", ["-eo", "pid=,ppid=,args="])

    processes =
      for line <- String.split(ps, "\n", trim: true),
          [pid, parent, args] <- [String.split(line, ~r/\s+/, trim: true, parts: 3)],
          do: {pid, parent, args}

    assert [pair] =
             for(
               {adapter, _, args} <- processes,
               String.contains?(args, Path.join(ctx.base_dir, "adapters/")),
               String.contains?(args, "codex-acp"),
               {engine, ^adapter, command} <- processes,
               [_path, "app-server" | _] <- [String.split(command)],
               do: {adapter, engine}
             )

    pair
  end

  defp stop_app_server(ctx) do
    {adapter, pid} = codex_processes(ctx)
    assert {_, 0} = System.cmd("kill", ["-TERM", pid])
    await_process_exit(pid, System.monotonic_time(:millisecond) + 60_000)
    {adapter, pid}
  end

  defp post_and_await(ctx, key, message) do
    {:ok, client} = ctx.client |> SimClient.disconnect() |> SimClient.reconnect()
    {:ok, client, id} = SimClient.post(client, key, message)
    assert {:ok, turn} = Substrate.await_turn_terminal(ctx.base_dir, id, 60_000)
    assert turn["status"] == "delivered", "the message failed: #{inspect(turn)}"
    %{ctx | client: client}
  end

  defp await_process_exit(pid, deadline) do
    case System.cmd("kill", ["-0", pid], stderr_to_stdout: true) do
      {_out, 0} ->
        assert System.monotonic_time(:millisecond) < deadline, "Codex app-server did not exit"
        Process.sleep(50)
        await_process_exit(pid, deadline)

      {_out, _status} ->
        :ok
    end
  end

  defp pointers(ctx, key) do
    Substrate.query(
      ctx.base_dir,
      "SELECT harnessSessionId,reason FROM harness_pointers WHERE sessionKey='#{key}' ORDER BY id"
    )
  end

  defp replies(ctx, key) do
    for %{"role" => "assistant", "sender" => "tightbeam"} = message <-
          Substrate.messages(ctx.base_dir, key),
        do: String.trim(message["content"])
  end

  # The waiting message as Codex recorded it in its own conversation file.
  defp prompts_in_codex(ctx, conversation) do
    assert [file] =
             Path.wildcard(
               Path.join([ctx.base_dir, "homes/**/sessions/**", "*#{conversation}.jsonl"]),
               match_dot: true
             )
             |> Enum.uniq_by(&File.stat!(&1).inode)

    file
    |> File.stream!()
    |> Enum.filter(&(&1 =~ "still there" and &1 =~ ~s("UserMessage")))
  end

  defp sign_in_second_account!(ctx) do
    bin = Path.join(ctx.sandbox.dir, "sign-in-codex")
    File.mkdir_p!(bin)
    login = Path.join(bin, "login.json")
    File.write!(login, JSON.encode!(placeholder_login()))
    config = Path.join([ctx.base_dir, "homes", E2E.machine(), "codex", "config.toml"])

    File.write!(Path.join(bin, "codex"), """
    #!/bin/sh
    umask 077
    cp '#{login}' "$CODEX_HOME/auth.json"
    cp '#{config}' "$CODEX_HOME/config.toml"
    printf 'Enter this one-time code\\nE2E0-00000\\n'
    """)

    File.chmod!(Path.join(bin, "codex"), 0o755)

    {out, code} =
      run_cli(ctx, ["onboard", "openai", "--account", "new", "--label", "Second"], bin)

    File.write!(Path.join(ctx.sandbox.dir, "onboard-second.txt"), out)
    assert code == 0, "signing in a second account exited #{code}: #{out}"

    assert [%{"id" => id}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT id FROM provider_accounts WHERE label='Second' AND loginState='signed_in'"
             )

    id
  end

  # Placeholder bytes in the shape Codex writes for a ChatGPT sign-in.
  defp placeholder_login do
    auth = %{
      "chatgpt_plan_type" => "pro",
      "chatgpt_account_id" => "e2e-second",
      "chatgpt_user_id" => "e2e-second-user"
    }

    claims = %{"exp" => 4_102_444_800, "https://api.openai.com/auth" => auth}

    %{
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => %{
        "id_token" => unsigned_jwt(Map.put(claims, "email", "second@example.invalid")),
        "access_token" => unsigned_jwt(claims),
        "refresh_token" => "e2e-refresh",
        "account_id" => "e2e-second"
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
    JSON.decode!(out)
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
      ]
    )
  end
end
