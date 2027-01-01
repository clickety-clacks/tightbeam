defmodule Tightbeam.E2E.AccountRestartTest do
  # Two agents, each on its own account, carry on after the gateway restarts:
  # each keeps its account and its conversation, and a message that was running
  # or queued when the gateway stopped is answered once. A running assignment
  # the stop cannot drain in time ends with an unknown outcome: it is not
  # replayed, and the agent that dispatched it is asked once whether to send
  # it again, or the user's Main when no agent dispatched it and its holder has
  # no parent. The provider is stood in for by the scripted model server; the
  # packaged gateway, the harness and its adapter are real.
  use Tightbeam.E2E.Case, area: "restart-recovery"

  import Tightbeam.E2E.Accounts

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E.Sandbox

  @moduletag timeout: 40 * 60_000
  @drain_ms 5_000
  @ask_again "Should the original message be redelivered?"
  @moduletag stands_in: "the provider's endpoints and the harness CLI's browser sign-in"

  test "agents on two accounts carry on after a restart", context do
    {ctx, rows} = start_on_both(context)
    agents = [{shared(), spawn!(ctx, "first")}, {second(), spawn!(ctx, "other")}]

    for {account, agent} <- agents do
      cli!(ctx, ["tune", "--session", agent, "--account", ctx.accounts[account]])
      wake(ctx, agent, "A")
      answered!(ctx, agent, "A")
    end

    assert Enum.sort(answered_by(ctx, "A")) == [shared(), second()]
    before = for {_, agent} <- agents, do: conversations(ctx, agent)

    # When the gateway stops, each agent is answering one message and has
    # another waiting behind it.
    script!(ctx, [], [
      %{
        "id" => "askB",
        "when" => %{"text" => "ASK-B"},
        "reply" => %{"text" => String.duplicate("working\n", 19) <> "DONE-B", "slow" => 20}
      }
    ])

    for {_, agent} <- agents, do: wake(ctx, agent, "B")
    assert await(fn -> Enum.sort(answered_by(ctx, "B")) == [shared(), second()] end)
    for {_, agent} <- agents, do: wake(ctx, agent, "C")
    assert answers(ctx, elem(hd(agents), 1), "B") == []
    # The default drain lets B finish before the stop. The next start keeps
    # only a short drain, for the interruption below.
    drain = [{"TIGHTBEAM_DRAIN_TIMEOUT_MS", Integer.to_string(@drain_ms)}]
    assert {:ok, sandbox} = Sandbox.restart(ctx.sandbox, fn -> :ok end, drain)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    for {_, agent} <- agents, letter <- ["B", "C"], do: answered!(ctx, agent, letter)

    for letter <- ["B", "C"],
        do: assert(Enum.sort(answered_by(ctx, letter)) == [shared(), second()])

    assert for({_, agent} <- agents, do: conversations(ctx, agent)) == before
    assert holds(ctx) == []

    # "first" (on the shared account) dispatches to "other" (on the second),
    # so "first" is asked. Then the user dispatches to "other": no session
    # opened it and "other" has no parent, so the user's Main is asked.
    [{_, opener}, {_, holder}] = agents
    ctx = interrupted_assignment(ctx, opener, holder, "D", &dispatch!(ctx, opener, holder, &1))

    [%{"sessionKey" => main}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT sessionKey FROM sessions " <>
          "WHERE kind='main' AND ownerUserId='#{ctx.client.user_id}'"
      )

    interrupted_assignment(ctx, main, holder, "F", fn args ->
      cli!(ctx, ["dispatch", "--to", holder | args])
    end)

    assert_rows(ctx, rows)
  end

  # A dispatched assignment whose answer outlasts the stop's drain. The
  # stopping gateway ends its turn as failed_unknown rather than delivered or
  # failed; the brief reaches the model once; the session accountable for it
  # (`asked`) gets one question whether to send it again; and the holder keeps
  # the assignment open and goes on answering. `dispatch` is given the
  # arguments after the holder. Returns the context after the restart.
  defp interrupted_assignment(ctx, asked, holder, letter, dispatch) do
    subject = "Interrupted by a restart #{letter}"
    next = <<hd(String.to_charlist(letter)) + 1>>

    script!(ctx, [], [
      %{
        "id" => "askAgain",
        "when" => %{"text" => @ask_again},
        "reply" => %{"text" => "NOTED-AGAIN"}
      },
      %{
        "id" => "slow#{letter}",
        "when" => %{"text" => "ASK-#{letter}"},
        "reply" => %{
          "text" => String.duplicate("working\n", 59) <> "DONE-#{letter}",
          "slow" => 300
        }
      }
    ])

    dispatch.([
      "--subject",
      subject,
      "--brief",
      "Please answer ASK-#{letter}",
      "--effect-kind",
      "evidence"
    ])

    assert [%{"id" => assignment}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT id FROM assignments WHERE holderKey='#{holder}' AND subject='#{subject}'"
             )

    # The holder's turns for the assignment. The question about it is linked
    # to the same assignment and is checked on its own below.
    turn =
      "SELECT seq, status FROM turns " <>
        "WHERE assignmentId='#{assignment}' AND sessionKey='#{holder}'"

    assert await(fn ->
             match?([%{"status" => "running"}], Substrate.query(ctx.base_dir, turn)) and
               slow_requests(ctx, letter) != []
           end),
           failure(ctx, "the dispatched assignment #{letter} never started")

    sent = length(slow_requests(ctx, letter))
    noted = length(noted_again(ctx, asked))

    # Read the stopped store before the next start. The stopping gateway itself
    # must have ended the turn as failed_unknown, from the adapter's own
    # outcome (cause turn:<seq>). The next start's recovery of a turn still
    # running (cause boot-recovery) or a plain failure recorded while stopping
    # would each mean the stop lost what it knew.
    ended =
      "SELECT t.seq, t.status, e.cause FROM turns t " <>
        "LEFT JOIN turn_lifecycle_events e ON e.turnSeq=t.seq AND e.kind='terminal_committed' " <>
        "WHERE t.assignmentId='#{assignment}' AND t.sessionKey='#{holder}'"

    me = self()

    assert {:ok, sandbox} =
             Sandbox.restart(ctx.sandbox, fn ->
               send(me, {:stopped, Substrate.query(ctx.base_dir, ended)})
               :ok
             end)

    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}
    assert_received {:stopped, stopped}
    assert [%{"seq" => seq, "status" => "failed_unknown", "cause" => cause}] = stopped

    assert cause == "turn:#{seq}",
           failure(ctx, "the stop did not end the turn: #{inspect(stopped)}")

    assert Substrate.query(ctx.base_dir, ended) == stopped

    asks =
      "SELECT sessionKey, assignmentId, prompt FROM wakes " <>
        "WHERE origin='health-redelivery-parent' AND prompt LIKE '%Source turn: #{seq};%'"

    assert await(fn -> Substrate.query(ctx.base_dir, asks) != [] end),
           failure(ctx, "nobody was asked about the interrupted assignment #{letter}")

    assert [%{"sessionKey" => ^asked, "assignmentId" => ^assignment, "prompt" => prompt}] =
             Substrate.query(ctx.base_dir, asks)

    assert prompt =~ @ask_again and prompt =~ "No automatic retry was queued"

    assert await(fn -> length(noted_again(ctx, asked)) > noted end),
           failure(ctx, "#{asked} never answered the question")

    # The holder goes on, with nothing replayed before or after its next answer.
    wake(ctx, holder, next)
    answered!(ctx, holder, next)
    assert length(noted_again(ctx, asked)) == noted + 1
    assert length(slow_requests(ctx, letter)) == sent
    assert [%{"status" => "failed_unknown"}] = Substrate.query(ctx.base_dir, turn)
    assert answers(ctx, holder, letter) == []

    assert [%{"state" => "open", "holderKey" => ^holder}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT state, holderKey FROM assignments WHERE id='#{assignment}'"
             )

    assert [%{"parentSessionKey" => ^asked, "redeliveryTurnSeq" => nil}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT parentSessionKey, redeliveryTurnSeq FROM health_redelivery_attempts " <>
                 "WHERE sourceTurnSeq=#{seq}"
             )

    ctx
  end

  # Dispatched by the opener agent with its own session credential, from a
  # workdir like the one it is given, so it is the assignment's opener.
  defp dispatch!(ctx, opener, holder, args) do
    args = ["dispatch", "--to", holder | args]

    {out, code} =
      System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
        cd: session_dir(ctx, opener),
        stderr_to_stdout: true,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
  end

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

  # Only the holder's account answers the brief; the opener's question quotes it.
  defp slow_requests(ctx, letter) do
    rule = "slow#{letter}"

    for %{"rule" => ^rule, "account" => account} = request <- requests(ctx),
        account == second(),
        do: request
  end

  defp noted_again(ctx, session) do
    ctx.base_dir
    |> Substrate.messages(session)
    |> Enum.filter(&(&1["role"] == "assistant" and to_string(&1["content"]) =~ "NOTED-AGAIN"))
  end
end
