defmodule Tightbeam.E2E.PlainWakeTest do
  # A program that brings messages to agents with plain `tightbeam wake` calls:
  # it may send one again after a lost answer, and the agent it names may have
  # retired since. Agents also wait: for a fact, for their own turn to end, for
  # another record, and for work they handed out. Every call is the packaged CLI
  # against the packaged gateway.
  use Tightbeam.E2E.Case, area: "wakes", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Sandbox
  alias Tightbeam.E2E.Scripted

  setup context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    user = ["--as-user", ctx.client.user_id]
    lead = spawn!(ctx, "lead", user)
    agent = spawn!(ctx, "worker", ["--as", "e2e:lead"])
    %{ctx: ctx, rows: rows, user: user, lead: lead, agent: agent}
  end

  test "a wake sent again with its key arrives once",
       %{ctx: ctx, rows: rows, user: user, agent: agent} do
    callers = [["--as-process", "courier"], ["--as", "e2e:lead"], user]

    for {caller, n} <- Enum.with_index(callers) do
      text = "keyed message #{n}"
      wake = ["wake", "--session", agent, "--prompt", text, "--key", "same-key"] ++ caller
      first = cli!(ctx, wake)
      assert_arrived_once(ctx, agent, text)
      again = cli!(ctx, wake)

      assert again["wakeId"] == first["wakeId"]
      assert again["dueAt"] == first["dueAt"]
      assert_arrived_once(ctx, agent, text)
    end

    # A different key, and no key, are new messages.
    for extra <- [["--key", "other-key"], [], []] do
      cli!(
        ctx,
        ["wake", "--session", agent, "--prompt", "separate", "--as-process", "courier"] ++ extra
      )
    end

    assert length(wakes(ctx, "separate")) == 3

    # The agent retires after the first call and before the retry.
    wake =
      ["wake", "--session", agent, "--prompt", "before retiring", "--key", "retiring"] ++
        ["--as-process", "courier"]

    first = cli!(ctx, wake)
    assert_arrived_once(ctx, agent, "before retiring")
    cli!(ctx, ["retire", "--session", agent] ++ user)
    assert Map.delete(cli!(ctx, wake), "state") == Map.delete(first, "state")
    assert_arrived_once(ctx, agent, "before retiring")
    assert_rows(ctx, rows)
  end

  # A program such as the Harklight Agent's reply service runs from a directory
  # that is not a session's: a person's home, which may hold a .tightbeam-session
  # left there by something else. The program names its gateway with
  # TIGHTBEAM_BASE_DIR, and that gateway is the one it must reach.
  test "a program reaches the gateway its base dir names past a stray session file",
       %{ctx: ctx, rows: rows, agent: agent} do
    {:ok, decoy} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, decoy_port} = :inet.port(decoy)
    connections = :counters.new(1, [])
    spawn_link(fn -> count_connections(decoy, connections) end)

    home = Path.join(ctx.sandbox.dir, "person-home")
    below = Path.join(home, "below")
    File.mkdir_p!(below)

    File.write!(
      Path.join(home, ".tightbeam-session"),
      JSON.encode!(%{url: "http://127.0.0.1:#{decoy_port}", token: "stray", sessionKey: "stray"})
    )

    # Plain keyed wake, from the directory holding the file and from below it.
    for {dir, n} <- [{home, 0}, {below, 1}] do
      text = "program delivery past a stray session file #{n}"

      cli!(
        ctx,
        ["wake", "--session", agent, "--prompt", text, "--key", "stray-#{n}"] ++
          ["--as-process", "harklight-agent"],
        dir
      )

      assert_arrived_once(ctx, agent, text)
    end

    # gateway-version: the probe that picks between wake and capture asks the
    # same gateway.
    assert %{"features" => features} = cli!(ctx, ["gateway-version"], home)
    assert "wake-successor-v1" in features

    # harklight-capture: the gateway the base dir names judges the envelope.
    path = Path.join(ctx.sandbox.dir, "capture-envelope")
    File.write!(path, JSON.encode!(%{version: 0}))

    {out, code} =
      System.cmd(
        "sh",
        ["-c", "exec \"$0\" \"$@\" < '#{path}'", Path.join(ctx.base_dir, "bin/tightbeam")] ++
          ["harklight-capture", "--session", agent],
        cd: home,
        env: cli_env(ctx),
        stderr_to_stdout: true
      )

    assert code != 0
    assert out =~ "invalid_harklight_capture"
    assert :counters.get(connections, 1) == 0, "a call went to the stray session file's url"
    :gen_tcp.close(decoy)
    assert_rows(ctx, rows)
  end

  test "a wake takes a prompt too long for one argument from stdin",
       %{ctx: ctx, rows: rows, agent: agent} do
    prompt = "long message\n" <> String.duplicate("0123456789", 20_000)
    path = Path.join(ctx.sandbox.dir, "prompt")
    File.write!(path, prompt)

    {out, 0} =
      System.cmd(
        "sh",
        ["-c", "exec \"$0\" \"$@\" < '#{path}'", Path.join(ctx.base_dir, "bin/tightbeam")] ++
          ["wake", "--session", agent, "--prompt-stdin", "--key", "long"] ++
          ["--as-process", "courier"],
        cd: ctx.sandbox.dir,
        env: cli_env(ctx)
      )

    assert %{"wakeId" => _} = JSON.decode!(out)
    assert assert_arrived_once(ctx, agent, "long message") =~ prompt
    assert_rows(ctx, rows)
  end

  test "a wake to a retired agent reaches its live successor",
       %{ctx: ctx, rows: rows, user: user, lead: lead, agent: agent} do
    cli!(ctx, ["retire", "--session", agent] ++ user)

    for {caller, n} <- Enum.with_index([["--as-process", "courier"], user]) do
      text = "late message #{n}"
      wake = ["wake", "--session", agent, "--prompt", text, "--key", "late"] ++ caller
      first = cli!(ctx, wake)
      assert %{"redirectedFrom" => ^agent, "redirectedTo" => ^lead} = first

      content = assert_arrived_once(ctx, lead, text)
      assert content =~ "first meant for \"E2E worker\" (#{agent}), which has retired"

      again = cli!(ctx, wake)
      assert Map.delete(again, "state") == Map.delete(first, "state")
      assert_arrived_once(ctx, lead, text)
    end

    timed =
      cli!(
        ctx,
        ["wake", "--session", agent, "--prompt", "timed message", "--after", "1s"] ++
          ["--as-process", "courier"]
      )

    assert timed["redirectedTo"] == lead
    assert_arrived_once(ctx, lead, "timed message")

    # A condition wake keeps its recipient.
    condition =
      cli!(
        ctx,
        ["wake", "--session", agent, "--prompt", "condition message", "--when-fact", "e2e.ready"] ++
          ["--fallback-after", "1h", "--wait-reason", "Waiting", "--as-process", "courier"]
      )

    refute Map.has_key?(condition, "redirectedTo")
    assert [%{"sessionKey" => ^agent}] = wakes(ctx, "condition message")

    # The parent has retired as well: the owner's Main is next.
    cli!(ctx, ["retire", "--session", lead] ++ user)

    main =
      cli!(
        ctx,
        ["wake", "--session", agent, "--prompt", "main message", "--as-process", "courier"]
      )

    assert main["redirectedTo"] == ctx.main_key
    assert_arrived_once(ctx, ctx.main_key, "main message")
    assert_rows(ctx, rows)
  end

  test "a redirected prod replaces only wakes for its original recipient",
       %{ctx: ctx, rows: rows, user: user, lead: lead, agent: agent} do
    cli!(ctx, ["retire", "--session", agent] ++ user)
    prod = ["--prod-id", "status", "--as-process", "courier"]
    later = ["--after", "1h"] ++ prod

    parent =
      cli!(ctx, ["wake", "--session", lead, "--prompt", "question for the lead"] ++ later)

    worker =
      cli!(ctx, ["wake", "--session", agent, "--prompt", "question for the worker"] ++ later)

    assert %{"redirectedFrom" => ^agent, "redirectedTo" => ^lead} = worker
    assert Map.get(worker, "replacedWakeIds", []) == []

    updated =
      cli!(ctx, ["wake", "--session", agent, "--prompt", "updated worker question"] ++ prod)

    assert updated["replacedWakeIds"] == [worker["wakeId"]]
    assert_arrived_once(ctx, lead, "updated worker question")

    assert [%{"state" => "pending"}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT state FROM wakes WHERE wakeId='#{parent["wakeId"]}'"
             )

    assert_rows(ctx, rows)
  end

  @tag stands_in: "an owner whose Main is no longer active"
  test "a wake nobody can get is refused",
       %{ctx: ctx, rows: rows, user: user, lead: lead, agent: agent} do
    cli!(ctx, ["retire", "--session", agent] ++ user)
    cli!(ctx, ["retire", "--session", lead] ++ user)

    {_, 0} =
      System.cmd("sqlite3", [
        "-cmd",
        ".timeout 10000",
        Path.join(ctx.base_dir, "state.db"),
        "UPDATE sessions SET state='retired' WHERE sessionKey='#{ctx.main_key}'"
      ])

    {out, code} =
      cli(ctx, ["wake", "--session", agent, "--prompt", "lost", "--as-process", "courier"])

    assert code != 0

    # A program reads the cause from the last line, not from the prose.
    refusal = out |> String.split("\n", trim: true) |> List.last() |> JSON.decode!()
    assert refusal["error"]["code"] == "session_retired"
    assert out =~ "no live successor; nothing was sent"
    assert wakes(ctx, "lost") == []
    assert_rows(ctx, rows)
  end

  test "a fact wait fires on its own fact",
       %{ctx: ctx, rows: rows, agent: agent} do
    wait =
      agent_cli!(
        ctx,
        agent,
        ["wake", "--session", agent, "--prompt", "fact message", "--when-fact", "e2e.built"] ++
          ["--when-scope", "mine"] ++ waiting()
      )

    assert_still_waiting(ctx, agent, wait, "fact message")

    fact = ["condition", "--kind", "e2e.built", "--as-process", "builder", "--scope"]
    cli!(ctx, fact ++ ["another"])
    assert_still_waiting(ctx, agent, wait, "fact message")

    cli!(ctx, fact ++ ["mine"])
    assert await_turn(ctx, agent, "fact message")["content"] =~ "[woke: fact e2e.built/mine]"
    assert_arrived_once(ctx, agent, "fact message")
    assert_rows(ctx, rows)
  end

  test "an after-turn wait fires when the agent's turn ends",
       %{ctx: ctx, rows: rows, lead: lead, agent: agent} do
    work = assign!(ctx, lead, agent)
    release = Path.join(ctx.sandbox.dir, "end-the-turn")

    # The agent registers the wait from its own turn, which then goes on until
    # the test ends it.
    Scripted.script!(ctx.sandbox.scripted, %{
      "rules" => [
        %{
          "id" => "after-turn",
          "when" => %{"text" => "take the first step"},
          "reply" => %{
            "shell" =>
              "tightbeam wake --session '#{agent}' --assignment '#{work}' --after-turn " <>
                "--wait-reason 'One step at a time' --prompt 'after-turn message' && " <>
                "while [ ! -e '#{release}' ]; do sleep 0.2; done"
          },
          "then" => %{"text" => "First step done.", "echo" => true}
        }
      ],
      "default" => %{"text" => "OK"}
    })

    cli!(
      ctx,
      ["wake", "--session", agent, "--prompt", "take the first step", "--as-process", "courier"]
    )

    waiting = "SELECT wakeId FROM wakes WHERE prompt='after-turn message'"
    assert [wait] = await_rows(ctx, waiting), "the agent's turn registered no wait"

    # The agent's turn is still going, so another agent's message is the one
    # that shows the gateway delivering meanwhile.
    assert_still_waiting(ctx, lead, wait, "after-turn message")
    assert [%{"status" => "running"}] = turns(ctx, agent, "take the first step")

    File.write!(release, "")
    next = await_turn(ctx, agent, "after-turn message")
    assert next["content"] =~ "path after-turn;"
    assert [%{"status" => "delivered"} = first] = turns(ctx, agent, "take the first step")
    assert next["startedAt"] >= first["endedAt"]
    assert_arrived_once(ctx, agent, "after-turn message")
    assert_rows(ctx, rows)
  end

  test "a wait on another record fires when that record gets there",
       %{ctx: ctx, rows: rows, lead: lead, agent: agent} do
    waiting_work = assign!(ctx, lead, agent)
    awaited = assign!(ctx, ctx.main_key, lead)

    predicate =
      JSON.encode!(%{
        "conditions" => [%{"fact" => "assignment.state", "op" => "eq", "value" => "closed"}],
        "bindings" => %{"assignmentId" => awaited},
        "resolverRef" => %{"kind" => "assignment", "id" => awaited}
      })

    wait =
      agent_cli!(
        ctx,
        agent,
        ["wake", "--session", agent, "--assignment", waiting_work, "--predicate", predicate] ++
          ["--prompt", "record message"] ++ waiting()
      )

    # Progress changes the record without bringing it to the awaited state.
    attest!(ctx, lead, awaited, "progress")
    assert_still_waiting(ctx, agent, wait, "record message")

    attest!(ctx, lead, awaited, "completion")
    content = await_turn(ctx, agent, "record message")["content"]
    assert content =~ "path success;"
    assert content =~ "resolver assignment:#{awaited} holder="
    refute content =~ "resolver assignment:#{waiting_work} holder="
    assert_arrived_once(ctx, agent, "record message")
    assert_rows(ctx, rows)
  end

  test "completing an assignment wakes the session that opened it",
       %{ctx: ctx, rows: rows, lead: lead, agent: agent} do
    work = assign!(ctx, lead, agent)
    notice = "terminal-child-owner-notification%assignment_id=\"#{work}\""

    attest!(ctx, agent, work, "progress")
    deliver_meanwhile(ctx, lead)
    assert wakes(ctx, notice) == []
    assert turns(ctx, lead, notice) == []

    attest!(ctx, agent, work, "completion")
    assert await_turn(ctx, lead, notice)["content"] =~ ~s(outcome="completed")
    assert_arrived_once(ctx, lead, notice)

    # Exercise history imported from the cancellation-based batch format on a
    # real delivered carrier. Current batches keep membership in their own table.
    carriers = "SELECT wakeId FROM turns WHERE sessionKey='#{lead}' AND wakeId IS NOT NULL"

    assert Substrate.query(
             ctx.base_dir,
             "SELECT batchId FROM notice_batches WHERE deliveryWakeId IN (#{carriers})"
           ) != []

    client = SimClient.disconnect(ctx.client)

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn ->
        sql = """
        PRAGMA foreign_keys=ON;
        BEGIN;
        UPDATE messages SET recordEventIds='["z","a"]' WHERE sessionKey='#{lead}';
        UPDATE wakes SET recordEventIds='["b","a"]' WHERE wakeId IN (#{carriers});
        INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt,recordEventIds)
        SELECT 'e2e-history-member-' || wakeId, sessionKey, 'process:e2e', 'legacy member',
               1, 1, '["c","b"]' FROM wakes WHERE wakeId IN (#{carriers});
        INSERT INTO wake_cancellations(wakeId,canceledAt,requesterKind,requesterId,
          reasonKind,causalSourceKind,causalSourceId,outcomeKind,replacementWakeId,
          workImpactKind,actionNeeded)
        SELECT 'e2e-history-member-' || wakeId, 1, 'process', 'tightbeam:batcher', 'superseded',
               'wake', wakeId, 'replacement', wakeId, 'no_linked_work', 0
        FROM wakes WHERE wakeId IN (#{carriers});
        UPDATE wakes SET state='canceled',canceledAt=1
        WHERE wakeId IN (SELECT 'e2e-history-member-' || wakeId FROM wakes
                        WHERE wakeId IN (#{carriers}));
        COMMIT;
        """

        {"", 0} =
          System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), sql],
            stderr_to_stdout: true
          )

        :ok
      end)

    {:ok, client} = SimClient.reconnect(client)
    ctx = %{ctx | client: client, sandbox: sandbox, gateway: sandbox.gateway}

    # Read the ordinary message and the delivered completion batch through
    # Chat's history endpoint. A schema restart must retain their event IDs.
    {:ok, history} = SimClient.history(ctx.client, lead)

    notice_message =
      Enum.find(history, &String.contains?(&1["content"], "terminal-child-owner-notification"))

    assert notice_message
    assert notice_message["recordEventIds"] == ["a", "b", "c", "z"]

    for message <- history do
      ids = message["recordEventIds"]
      assert ids == Enum.sort(Enum.uniq(ids))
    end

    before = Map.new(history, &{&1["id"], &1["recordEventIds"]})
    client = SimClient.disconnect(ctx.client)

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn ->
        db = Path.join(ctx.base_dir, "state.db")
        {"", 0} = System.cmd("sqlite3", [db, "DROP INDEX wake_cancellations_replacement_wake"])
        :ok
      end)

    {:ok, client} = SimClient.reconnect(client)
    {:ok, history} = SimClient.history(client, lead)
    after_restart = Map.new(history, &{&1["id"], &1["recordEventIds"]})
    assert Map.take(after_restart, Map.keys(before)) == before

    assert [%{"name" => "wake_cancellations_replacement_wake"}] =
             Substrate.query(
               sandbox.base,
               "SELECT name FROM sqlite_master WHERE type='index' " <>
                 "AND name='wake_cancellations_replacement_wake'"
             )

    assert_rows(ctx, rows)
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

  # Far longer than the test, so a wait that fires did not run out.
  defp waiting, do: ["--fallback-after", "6h", "--wait-reason", "Waiting for the e2e test"]

  defp assign!(ctx, opener, holder),
    do: agent_cli!(ctx, opener, ["assign", "--session", holder, "--subject", "E2E work"])["id"]

  defp attest!(ctx, holder, assignment, kind),
    do: agent_cli!(ctx, holder, ["attest", assignment, "--kind", kind, "--note", "E2E"])

  # Has `session` run a turn on a message sent now, then checks the wait has
  # not fired: a wait that had would be marked fired, even with its agent busy.
  defp assert_still_waiting(ctx, session, %{"wakeId" => id}, text) do
    deliver_meanwhile(ctx, session)

    assert [%{"state" => "pending", "firedAt" => nil}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT state, firedAt FROM wakes WHERE wakeId='#{id}'"
             )

    assert Substrate.query(ctx.base_dir, "SELECT seq FROM turns WHERE prompt LIKE '%#{text}%'") ==
             []
  end

  defp deliver_meanwhile(ctx, session) do
    text = "meanwhile #{System.unique_integer([:positive])}."
    cli!(ctx, ["wake", "--session", session, "--prompt", text, "--as-process", "courier"])
    await_turn(ctx, session, text)
  end

  # Waits until the session has finished a turn on the message; returns the turn
  # with the message as the agent got it.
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
      "SELECT t.status, t.startedAt, t.endedAt, m.content FROM turns t " <>
        "JOIN messages m ON m.id=t.messageId " <>
        "WHERE t.sessionKey='#{session}' AND m.content LIKE '%#{text}%'"
    )
  end

  # Waits for the message, then returns the one copy of it.
  defp assert_arrived_once(ctx, session, text) do
    sql =
      "SELECT content FROM messages WHERE sessionKey='#{session}' AND role='user' " <>
        "AND content LIKE '%#{text}%'"

    assert [%{"content" => content}] = await_rows(ctx, sql), "#{text} did not arrive once"
    assert [%{"sessionKey" => ^session}] = wakes(ctx, text)
    content
  end

  defp await_rows(ctx, sql, tries \\ 120) do
    case Substrate.query(ctx.base_dir, sql) do
      [] when tries > 0 ->
        Process.sleep(500)
        await_rows(ctx, sql, tries - 1)

      rows ->
        rows
    end
  end

  # The wakes callers sent. A delivery batch (`w_nb_`) is a second row that
  # carries them.
  defp wakes(ctx, text) do
    Substrate.query(
      ctx.base_dir,
      "SELECT wakeId, sessionKey FROM wakes WHERE prompt LIKE '%#{text}%' " <>
        "AND wakeId NOT LIKE 'w\\_nb\\_%' ESCAPE '\\'"
    )
  end

  defp count_connections(listener, connections) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        :counters.add(connections, 1, 1)
        :gen_tcp.close(socket)
        count_connections(listener, connections)

      {:error, _closed} ->
        :ok
    end
  end

  # Runs the command as the agent itself, with its own credential.
  defp agent_cli!(ctx, session, args), do: cli!(ctx, args, session_dir(ctx, session))

  # A session's workdir: the CLI finds the session's credential there.
  defp session_dir(ctx, session) do
    [%{"cliToken" => token}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT cliToken FROM sessions WHERE sessionKey='#{session}'"
      )

    name = :crypto.hash(:sha256, session) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    dir = Path.join([ctx.sandbox.dir, "agents", name])
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, ".tightbeam-session"),
      JSON.encode!(%{url: "http://127.0.0.1:#{ctx.port}", token: token, sessionKey: session})
    )

    dir
  end

  defp cli!(ctx, args, dir \\ nil) do
    {out, code} = cli(ctx, args, false, dir)
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end

  defp cli(ctx, args, stderr_to_stdout \\ true, dir \\ nil) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
      cd: dir || ctx.sandbox.dir,
      stderr_to_stdout: stderr_to_stdout,
      env: cli_env(ctx)
    )
  end

  defp cli_env(ctx) do
    [
      {"HOME", ctx.sandbox.home},
      {"TMPDIR", ctx.sandbox.tmp},
      {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
    ]
  end
end
