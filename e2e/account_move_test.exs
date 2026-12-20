defmodule Tightbeam.E2E.AccountMoveTest do
  # A Codex agent moved to another account while a background task it started
  # is still running keeps its conversation, and leaves no copy behind that the
  # end of the task could wake. OpenAI is stood in for by the scripted model
  # server; the packaged gateway, Codex and its adapter are real.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  import Tightbeam.E2E.Accounts

  alias Tightbeam.ClientE2E.Substrate

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "OpenAI's endpoints and codex login's browser sign-in"
  @task_seconds 90

  test "an agent moved between accounts leaves no copy for its task to wake", context do
    {ctx, rows} = start_on_both(context)
    agent = spawn!(ctx, "mover")
    started = Path.join(ctx.sandbox.dir, "task-started")
    ended = Path.join(ctx.sandbox.dir, "task-ended")

    script!(ctx, [], [
      %{
        "id" => "task",
        "when" => %{"text" => "start the task"},
        "reply" => %{
          "shell" => "echo $$ > '#{started}'; sleep #{@task_seconds}; echo $$ > '#{ended}'"
        },
        "then" => %{"text" => "DONE-T"}
      }
    ])

    cli!(ctx, ["wake", "--session", agent, "--prompt", "Please start the task"])
    answered!(ctx, agent, "T")
    begun = File.stat!(started, time: :posix).mtime
    pid = started |> File.read!() |> String.trim()
    assert alive?(pid), "the task did not outlive the turn that started it"
    assert [conversation] = conversations(ctx, agent)

    cli!(ctx, ["tune", "--session", agent, "--account", ctx.accounts[second()]])
    wake(ctx, agent, "A")
    answered!(ctx, agent, "A")
    assert answered_by(ctx, "A") == [second()]
    assert conversations(ctx, agent) == [conversation], "the agent lost its conversation"
    refute alive?(pid), "the copy on the old account still runs the task"

    assert asked(ctx, conversation) > 0
    before = {turns(ctx, agent), asked(ctx, conversation)}
    Process.sleep(max(0, begun + @task_seconds + 15 - System.os_time(:second)) * 1_000)
    refute File.exists?(ended)
    assert {turns(ctx, agent), asked(ctx, conversation)} == before, failure(ctx, "something woke")

    # It still works on the account it moved to, and moves back as well.
    wake(ctx, agent, "B")
    answered!(ctx, agent, "B")
    assert answered_by(ctx, "B") == [second()]
    cli!(ctx, ["tune", "--session", agent, "--account", ctx.accounts[shared()]])
    wake(ctx, agent, "C")
    answered!(ctx, agent, "C")
    assert answered_by(ctx, "C") == [shared()]
    assert conversations(ctx, agent) == [conversation]

    assert Substrate.query(
             ctx.base_dir,
             "SELECT detail FROM lifecycle_events WHERE kind='runtime_cleanup_unverified'"
           ) == []

    assert_rows(ctx, rows)
  end

  defp alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))

  # The conversations Tightbeam has loaded for this agent.
  defp conversations(ctx, agent) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT DISTINCT harnessSessionId FROM harness_pointers WHERE sessionKey='#{agent}'"
    )
    |> Enum.map(& &1["harnessSessionId"])
  end

  # How often Codex asked the model for this conversation, on any account.
  defp asked(ctx, conversation),
    do: Enum.count(requests(ctx), &(&1["api"] == "responses" and &1["thread"] == conversation))

  defp turns(ctx, agent) do
    Substrate.query(ctx.base_dir, "SELECT seq, status FROM turns WHERE sessionKey='#{agent}'")
  end
end
