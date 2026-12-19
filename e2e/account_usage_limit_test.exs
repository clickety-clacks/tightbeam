defmodule Tightbeam.E2E.AccountUsageLimitTest do
  # Codex accounts that run out of usage, with provider accounts on and two
  # accounts signed in. OpenAI is stood in for by the scripted model server,
  # which refuses the accounts a test says are used up. The packaged gateway,
  # Codex, its adapter and the recovery check are real.
  use Tightbeam.E2E.Case, area: "converse", harnesses: ["codex"]

  import Tightbeam.E2E.Accounts

  alias Tightbeam.ClientE2E.Substrate

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "OpenAI's endpoints and codex login's browser sign-in"

  test "an account that runs out hands its agents to the one with room", context do
    {ctx, rows, other} = start(context, switching: "on")

    script!(ctx, [shared()])
    ctx = post(ctx, "A")
    wake(ctx, other, "B")
    answered!(ctx, ctx.main_key, "A")
    answered!(ctx, other, "B")

    assert answered_by(ctx, "A") == [second()]
    assert answered_by(ctx, "B") == [second()]
    assert holds(ctx) == [], "a hold was opened with room left on the other account"
    assert_rows(ctx, rows)
  end

  test "with every account out, the hold lifts by itself when usage returns", context do
    {ctx, rows, other} = start(context, switching: "on")

    # Codex is running on the other account when the two run out.
    cli!(ctx, ["tune", "--session", other, "--account", ctx.accounts[second()]])
    wake(ctx, other, "X")
    answered!(ctx, other, "X")
    assert answered_by(ctx, "X") == [second()]
    cli!(ctx, ["tune", "--session", other, "--account", "none"])

    script!(ctx, [shared(), second()])
    ctx = hold_with_queue(ctx, other)
    assert Enum.sort(refused_accounts(ctx)) == [shared(), second()]
    hold_lifts!(ctx)
    refused_ran!(ctx, shared())
    queued_ran!(ctx, other, shared())
    assert_rows(ctx, rows)
  end

  test "with no other account to go to, the hold lifts by itself when usage returns", context do
    {ctx, rows, other} = start(context, switching: "on")

    # Tightbeam has read that the other account is out, so it is never tried.
    script!(ctx, [shared(), second()])
    cli!(ctx, ["capacity", "--refresh", "--json"])
    ctx = hold_with_queue(ctx, other)
    assert refused_accounts(ctx) == [shared()]
    hold_lifts!(ctx)
    refused_ran!(ctx, shared())
    queued_ran!(ctx, other, shared())
    assert_rows(ctx, rows)
  end

  test "with automatic switching off, the hold lifts by itself when usage returns", context do
    {ctx, rows, other} = start(context, switching: "off")

    script!(ctx, [shared()])
    ctx = hold_with_queue(ctx, other)
    assert refused_accounts(ctx) == [shared()]

    script!(ctx, [])
    assert await(fn -> holds(ctx) == ["resolved"] end), failure(ctx, "still on hold")
    refused_ran!(ctx, shared())
    queued_ran!(ctx, other, shared())
    assert_rows(ctx, rows)
  end

  test "a message refused on both accounts, then again after the hold, is answered once",
       context do
    {ctx, rows, _other} = start(context, switching: "on")

    # Only this message is refused, so each hold lifts and it is tried again.
    script!(ctx, [], [
      %{"id" => "refuseA", "when" => %{"text" => "ASK-A"}, "reply" => %{"usage_limit" => true}}
    ])

    ctx = post(ctx, "A")

    assert await(fn -> Enum.count(attempts(ctx, "A"), &(&1 == "failed")) >= 3 end),
           failure(ctx, "A did not fail three times")

    script!(ctx, [])
    answered!(ctx, ctx.main_key, "A")
    assert await(fn -> List.last(attempts(ctx, "A")) == "delivered" end)
    assert Enum.count(attempts(ctx, "A"), &(&1 == "delivered")) == 1
    assert_rows(ctx, rows)
  end

  defp start(context, switching: switching) do
    {ctx, rows} = start_on_both(context)
    cli!(ctx, ["config", "set", "account-switching", switching, "--harness", ctx.leg.harness])
    other = spawn!(ctx, "other")

    # Both agents work on the shared login before anything runs out.
    ctx = post(ctx, "Y")
    wake(ctx, other, "Z")
    answered!(ctx, ctx.main_key, "Y")
    answered!(ctx, other, "Z")
    assert answered_by(ctx, "Y") == [shared()]
    assert answered_by(ctx, "Z") == [shared()]
    {ctx, rows, other}
  end

  # A message that hits the limit, then two more that arrive during the hold.
  defp hold_with_queue(ctx, other) do
    ctx = post(ctx, "A")
    assert await(fn -> holds(ctx) == ["open"] end), failure(ctx, "no hold")
    ctx = post(ctx, "B")
    wake(ctx, other, "C")
    ctx
  end

  # Every account is out. A check leaves the hold in place until usage returns,
  # here on the shared login only.
  defp hold_lifts!(ctx) do
    assert await(fn -> Enum.any?(checks(ctx), &(&1["outcome"] == "failed")) end),
           failure(ctx, "no recovery check ran")

    assert holds(ctx) == ["open"]
    script!(ctx, [second()])
    assert await(fn -> holds(ctx) == ["resolved"] end), failure(ctx, "still on hold")

    # The check that lifted it ran as that provider account.
    assert [shared()] ==
             for(
               %{"outcome" => "succeeded"} = check <- checks(ctx),
               {name, id} <- ctx.accounts,
               id == JSON.decode!(check["routeJson"])["accountId"],
               do: name
             )
  end

  # The message that hit the limit. Each question has its own letter, so its
  # answer is told from any other.
  defp refused_ran!(ctx, account) do
    answered!(ctx, ctx.main_key, "A")
    assert answered_by(ctx, "A") == [account]
  end

  # The messages that arrived during the hold.
  defp queued_ran!(ctx, other, account) do
    answered!(ctx, ctx.main_key, "B")
    answered!(ctx, other, "C")
    for letter <- ["B", "C"], do: assert(answered_by(ctx, letter) == [account])
  end

  defp refused_accounts(ctx) do
    for(%{"reply" => "usage_limit"} = request <- requests(ctx), do: request["account"])
    |> Enum.uniq()
  end

  # The status of each turn that ran a question, oldest first.
  defp attempts(ctx, letter) do
    ctx.base_dir
    |> Substrate.query(
      "SELECT status FROM turns WHERE prompt LIKE '%ASK-#{letter}%' ORDER BY seq"
    )
    |> Enum.map(& &1["status"])
  end
end
