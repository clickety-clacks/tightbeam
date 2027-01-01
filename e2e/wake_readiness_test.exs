defmodule Tightbeam.E2E.WakeReadinessTest do
  # A plain `tightbeam wake` reaches an agent when the agent is ready for it:
  # at once when it is idle, and only after the turn it has open when it is
  # running one or has one queued. The queued turn is held by a usage limit
  # the scripted model server reports; the hold, its recovery check and the
  # engine are real. Every call is the packaged CLI against the packaged
  # gateway.
  use Tightbeam.E2E.Case, area: "wakes", harnesses: ["codex"]

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E.Scripted

  @moduletag timeout: 1_200_000

  test "a wake waits for a running or queued turn and goes straight to an idle agent",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    recovery_reaches_scripted_server!(ctx)
    agent = spawn!(ctx, "ready", ["--as-user", ctx.client.user_id])
    # Idle agents that show the gateway delivering meanwhile. Spawned now: a
    # Codex spawn is refused while the hold stands.
    [probe_running, probe_queued] =
      for n <- 1..2, do: spawn!(ctx, "probe-#{n}", ["--as-user", ctx.client.user_id])

    gate = Path.join(ctx.sandbox.dir, "end-the-turn")

    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [
        %{
          "id" => "long",
          "when" => %{"text" => "take a long step"},
          "reply" => %{"shell" => "while [ ! -e '#{gate}' ]; do sleep 0.2; done"},
          "then" => %{"text" => "Long step done."}
        },
        %{
          "id" => "limit",
          "when" => %{"text" => "use it up"},
          "reply" => %{"usage_limit" => true}
        }
      ],
      "default" => %{"text" => "OK"}
    })

    # Idle: the wake becomes a turn of its own and runs.
    wake!(ctx, agent, "idle message")
    assert await_turn(ctx, agent, "idle message")["status"] == "delivered"

    # Completed history must not make an idle recipient look busy.
    assert pending(ctx, agent) == []
    wake!(ctx, agent, "idle message after completed history")
    assert await_turn(ctx, agent, "idle message after completed history")["status"] == "delivered"
    assert_arrived_once(ctx, agent, "idle message after completed history")

    # Running: a wake sent during the turn waits for it to end.
    wake!(ctx, agent, "take a long step")
    assert await(fn -> statuses(ctx, agent, "take a long step") == ["running"] end)
    behind_running = wake!(ctx, agent, "message behind a running turn")
    assert_waiting(ctx, probe_running, agent, behind_running, "message behind a running turn")
    assert statuses(ctx, agent, "take a long step") == ["running"]
    assert_no_busy_miss(ctx, agent, behind_running, "message behind a running turn")

    File.write!(gate, "")
    long = await_turn(ctx, agent, "take a long step")
    next = await_turn(ctx, agent, "message behind a running turn")
    assert next["startedAt"] >= long["endedAt"]
    assert_arrived_once(ctx, agent, "message behind a running turn")

    # Queued: the account runs out, and the agent is left with a turn that
    # stays queued behind the hold. A wake sent then waits for that turn.
    wake!(ctx, agent, "use it up")
    assert await(fn -> holds(ctx) == ["open"] end, 60_000), "no hold: #{inspect(holds(ctx))}"
    wake!(ctx, agent, "message sent during the hold")

    assert await(fn -> match?([_ | _], pending(ctx, agent)) end),
           "no queued turn: #{inspect(pending(ctx, agent))}"

    queued = pending(ctx, agent)
    assert Enum.all?(queued, &(&1["status"] == "queued")), inspect(queued)
    behind_queued = wake!(ctx, agent, "message behind a queued turn")
    assert_waiting(ctx, probe_queued, agent, behind_queued, "message behind a queued turn")
    assert pending(ctx, agent) == queued
    assert holds(ctx) == ["open"]
    assert_no_busy_miss(ctx, agent, behind_queued, "message behind a queued turn")
    assert pending(ctx, agent) == queued

    # Usage returns; the recovery check lifts the hold, the queued turn runs,
    # then the message that waited for it.
    Scripted.script!(ctx.sandbox.scripted, %{"default" => %{"text" => "OK"}})
    assert await(fn -> holds(ctx) == ["resolved"] end, 300_000), "still #{inspect(holds(ctx))}"

    behind = await_turn(ctx, agent, "message behind a queued turn", 600)
    await_turn(ctx, agent, "message sent during the hold", 600)

    for %{"seq" => seq} <- queued do
      [%{"status" => status, "endedAt" => ended}] =
        Substrate.query(ctx.base_dir, "SELECT status, endedAt FROM turns WHERE seq=#{seq}")

      assert status == "delivered", "queued turn #{seq} ended #{status}"
      assert behind["startedAt"] >= ended
    end

    assert_arrived_once(ctx, agent, "message sent during the hold")
    assert_arrived_once(ctx, agent, "message behind a queued turn")
    # After the pending work finishes, completed history still permits delivery.
    assert pending(ctx, agent) == []
    wake!(ctx, agent, "idle again after pending work")
    assert await_turn(ctx, agent, "idle again after pending work")["status"] == "delivered"
    assert_arrived_once(ctx, agent, "idle again after pending work")
    assert_rows(ctx, rows)
  end

  # The recovery check runs Codex with the user's config ignored, which is
  # also where the sandbox points it at the scripted model server. The
  # bundled engine runs as before with that one option removed.
  defp recovery_reaches_scripted_server!(ctx) do
    bin = Path.join(ctx.base_dir, "adapters/node_modules/@openai/codex/bin")
    bundled = Path.join(bin, "codex.js")
    real = Path.join(bin, "codex-real.js")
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

  defp spawn!(ctx, name, caller) do
    spawned =
      cli!(
        ctx,
        ["spawn", "--display", "E2E #{name}", "--name", "e2e:#{name}"] ++
          ["--harness", ctx.leg.harness] ++ caller
      )

    spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
  end

  defp wake!(ctx, session, text),
    do: cli!(ctx, ["wake", "--session", session, "--prompt", text, "--as-process", "courier"])

  # A message to an idle agent is given a turn meanwhile, so the gateway
  # has been delivering; this one is still pending and has no turn. During the
  # hold the idle agent's turn is queued too, so only its turn's existence
  # counts.
  defp assert_waiting(ctx, probe, session, %{"wakeId" => id}, text) do
    meanwhile = "meanwhile #{System.unique_integer([:positive])}."
    wake!(ctx, probe, meanwhile)
    assert await(fn -> turns(ctx, probe, meanwhile) != [] end), "#{meanwhile} got no turn"

    assert [%{"state" => "pending", "firedAt" => nil}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT state, firedAt FROM wakes WHERE wakeId='#{id}'"
             )

    assert turns(ctx, session, text) == [], "#{text} got a turn while #{session} was busy"
  end

  # The packaged gateway scans for scheduler misses every three minutes, with
  # a one-minute lateness allowance. Keep the recipient busy beyond both so
  # at least one scan sees an overdue source. A pending turn is intentional
  # waiting, even with delivered turns in its history: it must neither gain
  # a delivery turn nor be reported as a recovered scheduler miss.
  defp assert_no_busy_miss(ctx, session, %{"wakeId" => id}, text) do
    before = cli!(ctx, ["gateway-version"])["eventPaths"]["by_loop"]["wake"]
    assert is_integer(before)
    deadline = System.monotonic_time(:millisecond) + 245_000

    Stream.repeatedly(fn ->
      assert [%{"state" => "pending", "deliveredTurnSeq" => nil}] =
               Substrate.query(
                 ctx.base_dir,
                 "SELECT state, deliveredTurnSeq FROM wakes WHERE wakeId='#{id}'"
               )

      assert turns(ctx, session, text) == []
      assert pending(ctx, session) != []
      assert cli!(ctx, ["gateway-version"])["eventPaths"]["by_loop"]["wake"] == before

      if System.monotonic_time(:millisecond) >= deadline do
        :done
      else
        Process.sleep(5_000)
        :waiting
      end
    end)
    |> Enum.find(&(&1 == :done))
  end

  defp holds(ctx) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT state FROM harness_health_incidents WHERE failureClass='rate-limit-dead'"
    )
    |> Enum.map(& &1["state"])
  end

  # The session's unfinished turns, oldest first.
  defp pending(ctx, session) do
    Substrate.query(
      ctx.base_dir,
      "SELECT seq, status FROM turns WHERE sessionKey='#{session}' " <>
        "AND status IN ('queued','running') ORDER BY seq"
    )
  end

  defp statuses(ctx, session, text), do: Enum.map(turns(ctx, session, text), & &1["status"])

  # Waits until the session has finished a turn on the message; returns it.
  defp await_turn(ctx, session, text, tries \\ 240) do
    case turns(ctx, session, text) do
      [%{"status" => "delivered"} = turn] ->
        turn

      unfinished when tries > 0 ->
        assert Enum.all?(unfinished, &(&1["status"] in ["queued", "running"])),
               "#{text}: #{inspect(unfinished)}"

        Process.sleep(500)
        await_turn(ctx, session, text, tries - 1)

      unfinished ->
        flunk("#{session} finished no turn on #{text}: #{inspect(unfinished)}")
    end
  end

  defp turns(ctx, session, text) do
    Substrate.query(
      ctx.base_dir,
      "SELECT t.status, t.startedAt, t.endedAt FROM turns t " <>
        "JOIN messages m ON m.id=t.messageId " <>
        "WHERE t.sessionKey='#{session}' AND m.content LIKE '%#{text}%'"
    )
  end

  defp assert_arrived_once(ctx, session, text) do
    sql =
      "SELECT content FROM messages WHERE sessionKey='#{session}' AND role='user' " <>
        "AND content LIKE '%#{text}%'"

    assert [_] = Substrate.query(ctx.base_dir, sql), "#{text} did not arrive once"
  end

  defp await(check, timeout_ms \\ 120_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      cond do
        check.() -> true
        System.monotonic_time(:millisecond) > deadline -> false
        true -> Process.sleep(500) && nil
      end
    end)
    |> Enum.find(&is_boolean/1)
  end

  defp cli!(ctx, args) do
    {out, code} =
      System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end
end
