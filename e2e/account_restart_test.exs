defmodule Tightbeam.E2E.AccountRestartTest do
  # Two agents, each on its own account, carry on after the gateway restarts:
  # each keeps its account and its conversation, and a message that was running
  # or queued when the gateway stopped is answered once. The provider is stood
  # in for by the scripted model server; the packaged gateway, the harness and
  # its adapter are real.
  use Tightbeam.E2E.Case, area: "restart-recovery"

  import Tightbeam.E2E.Accounts

  alias Tightbeam.E2E.Sandbox

  @moduletag timeout: 30 * 60_000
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
    assert {:ok, sandbox} = Sandbox.restart(ctx.sandbox)
    ctx = %{ctx | gateway: sandbox.gateway, sandbox: sandbox}

    for {_, agent} <- agents, letter <- ["B", "C"], do: answered!(ctx, agent, letter)

    for letter <- ["B", "C"],
        do: assert(Enum.sort(answered_by(ctx, letter)) == [shared(), second()])

    assert for({_, agent} <- agents, do: conversations(ctx, agent)) == before
    assert holds(ctx) == []
    assert_rows(ctx, rows)
  end
end
