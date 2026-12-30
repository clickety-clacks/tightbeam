defmodule Tightbeam.E2E.CodexRecoveryEngineTest do
  # A Codex route held after a usage limit is released by a recovery turn. That
  # turn runs on the engine the host's sessions launch, so a `codex` on PATH
  # that does not offer the route's model cannot keep the route on hold.
  #
  # The packaged gateway, the hold, its schedule and the engine are real. The
  # recovery turn tells Codex to ignore the user's config, which is also where
  # the sandbox points Codex at the scripted model server, so the engines here
  # are the bundled one with that one option removed. Each records the turns it
  # runs. The `codex` on PATH refuses the model as the provider does for an
  # engine too old for it.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E
  alias Tightbeam.E2E.{Sandbox, Scripted}

  @moduletag timeout: 900_000
  @usage_limit %{
    "rules" => [
      %{"id" => "limit", "when" => %{"text" => "use it up"}, "reply" => %{"usage_limit" => true}}
    ],
    "default" => %{"text" => "OK"}
  }

  @tag stands_in: "a codex on PATH that does not offer the model"
  test "a held Codex route clears with an older codex on PATH", context do
    {ctx, rows, engines} = start(context)
    ctx = hold_and_release(ctx)

    assert turns_run(engines.bundled) == 1
    assert turns_run(engines.on_path) == 0
    assert_rows(ctx, rows)
  end

  @tag stands_in: "a codex on PATH that does not offer the model"
  test "a held Codex route is checked on the host's CODEX_PATH engine", context do
    {ctx, rows, engines} = start(context)

    {out, code} =
      run_cli(ctx, [
        "host-env-set",
        "--host",
        E2E.machine(),
        "--harness",
        "codex",
        "CODEX_PATH=#{engines.set}",
        "--as-user",
        ctx.client.user_id
      ])

    assert code == 0, "setting CODEX_PATH was refused (exit #{code}): #{out}"
    ctx = hold_and_release(ctx)

    assert turns_run(engines.set) == 1
    assert turns_run(engines.bundled) == 0
    assert turns_run(engines.on_path) == 0
    assert_rows(ctx, rows)
  end

  @tag area: "wakes", stands_in: "OpenAI usage-limit replies"
  test "normal success retries the message and a recovery cycle retries its failed redelivery",
       context do
    {ctx, rows, _engines} = start(context)

    {status, created} =
      SimClient.post_json(ctx.client, "/api/streams", %{
        "displayName" => "Recovery helper",
        "idempotencyKey" => "e2e-recovery-helper"
      })

    helper = get_in(created, ["stream", "sessionKey"]) || created["sessionKey"]
    assert status in [200, 201] and is_binary(helper)
    gate = Path.join(ctx.sandbox.dir, "release-normal-success")
    entered = Path.join(ctx.sandbox.dir, "normal-success-entered")
    on_exit(fn -> File.write(gate, "release") end)

    # Keep a healthy turn in flight before the route is held. Releasing it
    # exercises normal-turn recovery, rather than the scheduled probe path.
    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [
        %{
          "id" => "normal restoration",
          "when" => %{"text" => "restore normally"},
          "reply" => %{
            "text" => "RESTORED",
            "barrier" => %{"entered" => entered, "release" => gate}
          }
        }
        | @usage_limit["rules"]
      ],
      "default" => %{"text" => "OK"}
    })

    {:ok, client, healthy_id} = SimClient.post(ctx.client, helper, "restore normally")
    ctx = %{ctx | client: client}

    assert Tightbeam.E2E.Accounts.await(fn -> File.exists?(entered) end),
           "the helper did not enter the model response barrier"

    assert %{"status" => "running"} =
             Substrate.turn_for_client_message(ctx.base_dir, healthy_id)

    {:ok, client, _original_id} = SimClient.post(ctx.client, ctx.main_key, "use it up")
    ctx = %{ctx | client: client}
    assert await_hold(ctx, "open", 60_000) == "open"
    refute File.exists?(gate)

    assert %{"status" => "running"} =
             Substrate.turn_for_client_message(ctx.base_dir, healthy_id)

    File.touch!(gate)

    assert {:ok, %{"status" => "delivered"}} =
             Substrate.await_turn_terminal(ctx.base_dir, healthy_id, 120_000)

    # The first retry still meets the usage limit. Its observation must be
    # looked up by the retry's turn number, not the original source number.
    sql = """
    SELECT a.sourceTurnSeq, a.redeliveryTurnSeq, a.restorationTurnSeq
    FROM health_redelivery_attempts a
    JOIN turns retry ON retry.seq=a.redeliveryTurnSeq
    WHERE a.sessionKey='#{ctx.main_key}' AND retry.status='failed'
    """

    assert [attempt] = await_query(ctx, sql)
    assert attempt["redeliveryTurnSeq"] > attempt["sourceTurnSeq"]
    assert [%{"seq" => restoration}] = Substrate.query(ctx.base_dir, """
           SELECT seq FROM turns WHERE sessionKey='#{helper}' AND status='delivered'
           AND seq=#{attempt["restorationTurnSeq"]}
           """)
    assert restoration < attempt["sourceTurnSeq"]
    assert Substrate.query(ctx.base_dir, """
           SELECT id FROM harness_health_observations
           WHERE correlationId='harness-turn:#{attempt["redeliveryTurnSeq"]}:rate-limit-dead'
           """) != []

    Scripted.script!(ctx.sandbox.scripted, %{"default" => %{"text" => "OK"}})
    assert await_query(ctx, """
           SELECT answer.id FROM health_redelivery_attempts a
           JOIN turns delivered ON delivered.seq=a.cycleReleaseTurnSeq
           JOIN messages answer ON answer.replyToMessageId=delivered.messageId
           WHERE a.sourceTurnSeq=#{attempt["sourceTurnSeq"]}
             AND delivered.status='delivered' AND answer.role='assistant' AND answer.content='OK'
           """) != []
    assert [released] = Substrate.query(ctx.base_dir, """
           SELECT cycleReleaseCorrelation, cycleReleaseTurnSeq
           FROM health_redelivery_attempts
           WHERE sourceTurnSeq=#{attempt["sourceTurnSeq"]}
           """)
    assert is_binary(released["cycleReleaseCorrelation"])
    assert released["cycleReleaseTurnSeq"] > attempt["redeliveryTurnSeq"]
    assert_rows(ctx, rows)
  end

  defp await_query(ctx, sql, tries \\ 360) do
    case Substrate.query(ctx.base_dir, sql) do
      [] when tries > 0 ->
        Process.sleep(1_000)
        await_query(ctx, sql, tries - 1)

      result ->
        result
    end
  end

  defp start(context) do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    client = SimClient.disconnect(ctx.client)
    engines = engines!(ctx)
    path = Path.dirname(engines.on_path) <> ":" <> System.get_env("PATH")

    # The gateway links a `codex` it found on PATH here at an earlier start.
    unlink = fn ->
      File.rm(Path.join(ctx.base_dir, "bin/codex"))
      :ok
    end

    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, unlink, [{"PATH", path}])
    {:ok, client} = SimClient.reconnect(client)
    {%{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}, rows, engines}
  end

  # The account runs out, then has usage again before the recovery turn.
  defp hold_and_release(ctx) do
    Scripted.script!(ctx.sandbox.scripted, @usage_limit)
    {:ok, client, _id} = SimClient.post(ctx.client, ctx.main_key, "use it up")
    ctx = %{ctx | client: client}
    assert await_hold(ctx, "open", 60_000) == "open"

    Scripted.script!(ctx.sandbox.scripted, %{"default" => %{"text" => "OK"}})
    state = await_hold(ctx, "resolved", 300_000)
    assert state == "resolved", "the hold is still #{state}: #{inspect(checks(ctx))}"
    assert [%{"outcome" => "succeeded", "model" => model}] = checks(ctx)
    assert model == ctx.sandbox.harness.model

    # The client was idle while the hold stood, so its connection may be gone.
    {:ok, client} = ctx.client |> SimClient.disconnect() |> SimClient.reconnect()
    ctx = %{ctx | client: client}
    {:ok, client, id} = SimClient.post(ctx.client, ctx.main_key, "say AFTER")
    assert_answered(ctx, id, System.monotonic_time(:millisecond) + 180_000)
    %{ctx | client: client}
  end

  # The gateway announces the released hold to the session as this message is
  # posted. The message gets a turn of its own, or is delivered in a batch when
  # the announcement's turn is still open. Either turn must run and be answered.
  defp assert_answered(ctx, id, deadline) do
    turn = Substrate.delivery_turn_for_client_message(ctx.base_dir, ctx.main_key, id)

    answered? =
      turn["status"] == "delivered" and
        Enum.any?(
          Substrate.messages(ctx.base_dir, ctx.main_key),
          &(&1["role"] == "assistant" and &1["content"] == "OK" and
              &1["replyToMessageId"] == turn["messageId"])
        )

    cond do
      answered? ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the message posted after the hold was not answered; its turn: #{inspect(turn)}")

      true ->
        Process.sleep(1_000)
        assert_answered(ctx, id, deadline)
    end
  end

  defp await_hold(ctx, wanted, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll_hold(ctx, wanted, deadline)
  end

  defp poll_hold(ctx, wanted, deadline) do
    state =
      case Substrate.query(
             ctx.base_dir,
             "SELECT state FROM harness_health_incidents WHERE failureClass='rate-limit-dead'"
           ) do
        [%{"state" => state}] -> state
        [] -> nil
      end

    if state == wanted or System.monotonic_time(:millisecond) > deadline do
      state
    else
      Process.sleep(1_000)
      poll_hold(ctx, wanted, deadline)
    end
  end

  defp checks(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT model, outcome, errorExcerpt FROM harness_health_recovery_checks"
    )
  end

  defp engines!(ctx) do
    bin = Path.join(ctx.base_dir, "adapters/node_modules/@openai/codex/bin")
    bundled = Path.join(bin, "codex.js")
    real = Path.join(bin, "codex-real.js")
    File.rename!(bundled, real)

    %{
      bundled: engine!(bundled, real),
      set: engine!(Path.join([ctx.sandbox.dir, "set-codex", "codex.mjs"]), real),
      on_path: on_path!(Path.join([ctx.sandbox.dir, "path-codex", "codex"]), real)
    }
  end

  defp engine!(path, real) do
    executable!(path, """
    #!/usr/bin/env node
    import {appendFileSync} from "node:fs";
    if (process.argv.includes("--ignore-user-config")) {
      appendFileSync(#{JSON.encode!(path <> ".turns")}, "turn\\n");
      process.argv = process.argv.filter(arg => arg !== "--ignore-user-config");
      process.env.FAKE_MODEL_API_KEY = "placeholder";
    }
    await import(#{JSON.encode!(real)});
    """)
  end

  defp on_path!(path, real) do
    refusal =
      JSON.encode!(%{
        type: "turn.failed",
        error: %{
          message: JSON.encode!(%{status: 400, error: %{code: "model_not_found"}})
        }
      })

    executable!(path, """
    #!/bin/sh
    case " $* " in
      *" --ignore-user-config "*)
        echo turn >> '#{path}.turns'
        printf '%s\\n' '#{refusal}'
        exit 1 ;;
    esac
    exec node '#{real}' "$@"
    """)
  end

  defp executable!(path, source) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, source)
    File.chmod!(path, 0o755)
    path
  end

  defp turns_run(engine) do
    case File.read(engine <> ".turns") do
      {:ok, turns} -> turns |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  defp run_cli(ctx, args) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
      cd: ctx.sandbox.dir,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
      ],
      stderr_to_stdout: true
    )
  end
end
