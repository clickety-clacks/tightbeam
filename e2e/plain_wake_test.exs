defmodule Tightbeam.E2E.PlainWakeTest do
  # A program that brings messages to agents with plain `tightbeam wake` calls:
  # it may send one again after a lost answer, and the agent it names may have
  # retired since. Every call is the packaged CLI against the packaged gateway.
  use Tightbeam.E2E.Case, area: "wakes", harnesses: ["claude"]

  alias Tightbeam.ClientE2E.Substrate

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

  defp spawn!(ctx, name, caller) do
    spawned =
      cli!(
        ctx,
        ["spawn", "--display", "E2E #{name}", "--name", "e2e:#{name}"] ++
          ["--harness", ctx.leg.harness] ++ caller
      )

    spawned["sessionKey"] || get_in(spawned, ["session", "sessionKey"])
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

  defp cli!(ctx, args) do
    {out, code} = cli(ctx, args, false)
    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    JSON.decode!(out)
  end

  defp cli(ctx, args, stderr_to_stdout \\ true) do
    System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
      cd: ctx.sandbox.dir,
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
