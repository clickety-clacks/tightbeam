defmodule Tightbeam.E2E.AccountUsageLimitTest do
  # Accounts that run out of usage, with provider accounts on and two accounts
  # signed in. The provider is stood in for by the scripted model server, which
  # refuses the accounts a test says are used up. The packaged gateway, the
  # harness, its adapter and the recovery check are real.
  use Tightbeam.E2E.Case, area: "converse"

  import Tightbeam.E2E.Accounts

  alias Tightbeam.ClientE2E.Substrate

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "the provider's endpoints and the harness CLI's browser sign-in"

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

    # The harness is running on the other account when the two run out.
    cli!(ctx, ["tune", "--session", other, "--account", ctx.accounts[second()]])
    wake(ctx, other, "X")
    answered!(ctx, other, "X")
    assert answered_by(ctx, "X") == [second()]
    cli!(ctx, ["tune", "--session", other, "--account", "none"])

    script!(ctx, [shared(), second()])
    ctx = hold_with_queue(ctx, other)
    assert Enum.sort(refused_accounts(ctx)) == [shared(), second()]
    hold_lifts!(ctx)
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

    # A harness that can't say the whole account is out is held once two of its
    # agents are refused.
    script!(ctx, [shared()])
    wake(ctx, other, "C")
    ctx = hold_with_queue(ctx, other)
    assert refused_accounts(ctx) == [shared()]

    stays_held!(ctx)
    script!(ctx, [])
    assert await(fn -> holds(ctx) == ["resolved"] end), failure(ctx, "still on hold")

    # Main is also told that the other agent's message failed. Claude sends A
    # again with that notice, so the notice's answer may say DONE-A too. A
    # itself is answered once.
    assert [a] =
             for(
               %{"role" => "user", "content" => "Please answer ASK-A"} = message <-
                 Substrate.messages(ctx.base_dir, ctx.main_key),
               do: message["id"]
             )

    to_a = fn -> for m <- answers(ctx, ctx.main_key, "A"), m["replyToMessageId"] == a, do: m end
    assert await(fn -> to_a.() != [] end), failure(ctx, "no DONE-A")
    answered!(ctx, other, "C")
    queued_ran!(ctx, other, shared())
    assert [_] = to_a.()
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
    wake(ctx, other, "D")
    ctx
  end

  # A check made while usage is out leaves the hold in place.
  defp stays_held!(ctx) do
    assert await(fn -> Enum.any?(checks(ctx), &(&1["outcome"] == "failed")) end),
           failure(ctx, "no recovery check ran")

    assert holds(ctx) == ["open"]
  end

  # Every account is out until usage returns, here on the shared login only.
  defp hold_lifts!(ctx) do
    stays_held!(ctx)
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
    answered!(ctx, other, "D")
    for letter <- ["B", "D"], do: assert(answered_by(ctx, letter) == [account])
  end

  defp refused_accounts(ctx) do
    for(%{"reply" => "usage_limit"} = request <- requests(ctx), do: request["account"])
    |> Enum.uniq()
  end
end
