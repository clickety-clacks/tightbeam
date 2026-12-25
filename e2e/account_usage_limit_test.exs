defmodule Tightbeam.E2E.AccountUsageLimitTest do
  # Accounts that run out of usage, with provider accounts on and two accounts
  # signed in. The provider is stood in for by the scripted model server, which
  # refuses the accounts a test says are used up. The packaged gateway, the
  # harness, its adapter and the recovery check are real.
  use Tightbeam.E2E.Case, area: "converse"

  import Tightbeam.E2E.Accounts

  alias Tightbeam.ClientE2E.Substrate
  alias Tightbeam.E2E
  alias Tightbeam.E2E.Sandbox

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "the provider's endpoints and the harness CLI's browser sign-in"
  @examples Path.expand("../docs/saved-rules", __DIR__)
  @low_20 "Capacity is running low."
  @low_5 "Capacity is nearly out."
  @back "Capacity is back."
  @harness_back "recovered (outage:"
  @account_back "recovered (problem: usage_limit"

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
    refused_ran!(ctx, shared())
    queued_ran!(ctx, other, shared())
    assert_rows(ctx, rows)
  end

  test "with no other account to go to, the hold lifts by itself when usage returns", context do
    {ctx, rows, other} = start(context, switching: "on")
    # The organization's account rail names the other agent.
    ctx = restart_with_rails!(ctx, other, ["harness-recovered"])

    # Tightbeam has read that the other account is out, so it is never tried.
    script!(ctx, [shared(), second()])
    cli!(ctx, ["capacity", "--refresh", "--json"])
    ctx = hold_with_queue(ctx, other)
    assert refused_accounts(ctx) == [shared()]
    hold_lifts!(ctx)
    refused_ran!(ctx, shared())
    queued_ran!(ctx, other, shared())

    # The other account's usage returns too. Each account limit that cleared is
    # told to the agent the rail names once, and once only after usage is read
    # again.
    script!(ctx, [])
    refresh!(ctx)

    assert await(fn ->
             cleared = cleared_limits(ctx, 0)
             cleared != [] and prompts(ctx, other, @account_back) == length(cleared)
           end),
           failure(
             ctx,
             "account recoveries #{inspect(told(ctx, other, @account_back))} for cleared " <>
               "limits #{inspect(cleared_limits(ctx, 0))}"
           )

    refresh!(ctx)
    settled!(ctx, [{other, @account_back, length(cleared_limits(ctx, 0))}])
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

    refused_once!(ctx)
    answered!(ctx, other, "C")
    queued_ran!(ctx, other, shared())
    refused_once!(ctx)
    assert answered_by(ctx, "A") == [shared()]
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

    # If an engine is still stopping at the first recovery check, its next
    # check is scheduled six minutes after the hold opened.
    deadline = System.monotonic_time(:millisecond) + :timer.minutes(9)

    assert await(fn -> Enum.count(attempts(ctx, "A"), &(&1 == "failed")) >= 3 end, deadline),
           failure(ctx, "A did not fail three times")

    assert Enum.sort(refused_accounts(ctx)) == [shared(), second()]
    script!(ctx, [])
    assert await(fn -> List.last(attempts(ctx, "A")) == "delivered" end)
    refused_once!(ctx, "recovered from a rate-limit-dead outage.")
    assert Enum.count(attempts(ctx, "A"), &(&1 == "delivered")) == 1
    assert_rows(ctx, rows)
  end

  test "an organization's rails on remaining capacity and recovery prompt the sessions they name",
       context do
    {ctx, rows, other} = start(context, switching: "off")
    main = ctx.main_key

    # Without such a rail, a crossing and a recovery prompt nobody.
    usage!(ctx, 85)
    usage!(ctx, 1)
    ctx = hold!(ctx, other, "A", "C")
    usage!(ctx, 1)

    for session <- [main, other],
        text <- [@low_20, @low_5, @back, @harness_back, @account_back],
        do: assert(prompts(ctx, session, text) == 0, "#{session} was told #{text} with no rail")

    ctx =
      restart_with_rails!(ctx, other, [
        "capacity-low",
        "capacity-replenished",
        "harness-recovered"
      ])

    # Remaining drops to 15%: the named session is told once, and readings
    # further down tell it nothing more. At 3%, the owner's Main is told.
    usage!(ctx, 85)
    told!(ctx, other, @low_20, 1)
    usage!(ctx, 90)
    usage!(ctx, 97)
    told!(ctx, main, @low_5, 1)
    usage!(ctx, 98)
    settled!(ctx, [{other, @low_20, 1}, {main, @low_5, 1}, {main, @back, 0}])

    # The window resets to 70% remaining: the owner's Main is told once.
    usage!(ctx, 30)
    told!(ctx, main, @back, 1)
    usage!(ctx, 20)
    settled!(ctx, [{other, @low_20, 1}, {main, @low_5, 1}, {main, @back, 1}])

    # The account runs out and the harness is held. Nothing says it is back
    # while it is held, and reading usage then is a new drop through both
    # thresholds, told once the sessions on the harness can run again. Once
    # usage returns and the hold lifts, the owner's Main is told once for the
    # episode, and still once after it is resolved and usage has been read
    # again.
    since = System.system_time(:millisecond)

    ctx =
      hold!(ctx, other, "B", "D",
        while_held: fn ->
          assert prompts(ctx, main, @harness_back) == 0, failure(ctx, "told while held")
          refresh!(ctx)
        end
      )

    told!(ctx, other, @low_20, 2)
    told!(ctx, main, @low_5, 2)
    told!(ctx, main, @harness_back, 1)
    usage!(ctx, 1)
    told!(ctx, main, @back, 2)

    settled!(ctx, [
      {main, @harness_back, 1},
      {other, @low_20, 2},
      {main, @low_5, 2},
      {main, @back, 2}
    ])

    # On Claude the hold was lifted at the reset before it resolved, so the
    # episode ended twice and was told once.
    if ctx.leg.harness == "claude",
      do: assert(lifted_at_reset(ctx, since) != [], failure(ctx, "not lifted at the reset"))

    # The account runs out again, and while it is held another outage stands on
    # the harness. The rail says nothing while either remains, nor when the
    # usage-limit hold ends with the other still open, and tells the owner's
    # Main once when the last one ends.
    ctx =
      hold!(ctx, other, "E", "F",
        while_held: fn -> Process.put(:other_hold, other_hold!(ctx)) end,
        usage_back: fn ended? ->
          assert await(ended?), failure(ctx, "the usage-limit hold did not end")
          settled!(ctx, [{main, @harness_back, 1}])
          resolve_other!(ctx, Process.get(:other_hold))
        end
      )

    told!(ctx, main, @harness_back, 2)
    settled!(ctx, [{main, @harness_back, 2}])

    # On Claude, whose refusal names its reset: the limit is hit again right
    # after the first reset, so the hold is armed again, and is over at the
    # second. Each armed hold that ends is its own episode, so the owner's Main
    # is told twice.
    if ctx.leg.harness == "claude" do
      hold!(ctx, other, "G", "H", rearm: true)
      told!(ctx, main, @harness_back, 4)
      settled!(ctx, [{main, @harness_back, 4}])
    end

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

  # The shared login runs out with two agents' messages waiting, so the harness
  # is held. Claude's refusal names a whole-minute reset at least 90 seconds on,
  # and its usage returns then, so the hold is lifted at the reset and resolved
  # by the turns that run. With `rearm: true` the limit is hit again at once
  # after that reset, with a second reset a minute later, so the hold is
  # armed again and lifted again. Codex names no reset: its usage returns once
  # the hold opens. `usage_back` runs then, and gets whether the usage-limit
  # hold has ended. Both messages are answered.
  defp hold!(ctx, other, letter, other_letter, opts \\ []) do
    held = Enum.count(holds(ctx), &(&1 == "resolved"))
    out_at = out!(ctx, if(opts[:rearm], do: [90, 150], else: [90]))
    wake(ctx, other, other_letter)
    ctx = post(ctx, letter)
    assert await(fn -> "open" in holds(ctx) end), failure(ctx, "no hold")
    Keyword.get(opts, :while_held, fn -> :ok end).()
    if ctx.leg.harness != "claude", do: script!(ctx, [])

    ended? = fn ->
      lifted_at_reset(ctx, out_at) != [] or
        Enum.count(holds(ctx), &(&1 == "resolved")) > held
    end

    Keyword.get(opts, :usage_back, fn _ -> :ok end).(ended?)

    assert await(fn -> Enum.count(holds(ctx), &(&1 == "resolved")) == held + 1 end),
           failure(ctx, "still on hold")

    if opts[:rearm], do: assert(rearmed?(ctx, out_at), failure(ctx, "not armed again"))
    script!(ctx, [])

    # A notice that a refused message could not run can be answered too.
    for {session, letter} <- [{ctx.main_key, letter}, {other, other_letter}] do
      assert await(fn -> answers(ctx, session, letter) != [] end),
             failure(ctx, "no DONE-#{letter} from #{session}")
    end

    ctx
  end

  # A turn hit the limit after the hold was first lifted at its reset.
  defp rearmed?(ctx, since) do
    Substrate.query(ctx.base_dir, """
    SELECT 1 FROM harness_health_observations
    WHERE failureClass='rate-limit-dead' AND evidenceKind='terminal-failure'
      AND observedAt > (SELECT MIN(ts) FROM lifecycle_events
                        WHERE kind='rate_limit_hold_released' AND ts >= #{since})
    """) != []
  end

  # The shared login is out of usage: on Claude until the last of the given
  # times from now, each rounded up to a whole minute; on Codex until the test
  # says. Returns when it ran out.
  defp out!(ctx, resets_in) do
    at = System.system_time(:millisecond)

    if ctx.leg.harness == "claude" do
      now = div(at, 1_000)
      resets = for seconds <- resets_in, do: div(now + seconds + 59, 60) * 60
      script!(ctx, [], [], %{"claude_account_resets_at" => %{shared() => resets}})
    else
      script!(ctx, [shared()])
    end

    at
  end

  @other_condition "the e2e probe answers"

  # Another hold on the harness: an outage no known class names, as an agent
  # reports one. Returns its incident.
  defp other_hold!(ctx) do
    out =
      cli!(ctx, [
        "harness-health-observe-other",
        "--harness",
        ctx.leg.harness,
        "--host",
        E2E.machine(),
        "--source-session",
        ctx.main_key,
        "--description",
        "The e2e probe fails",
        "--evidence-mode",
        "probe_digest",
        "--output-digest",
        sha256("failed"),
        "--observed-state",
        "failing",
        "--exact-probe",
        "e2e probe",
        "--recovery-condition",
        @other_condition,
        "--not-known-class",
        "an e2e stand-in",
        "--valid-until",
        to_string(System.system_time(:millisecond) + :timer.hours(1)),
        "--world-status",
        "PROVEN",
        "--redaction-confirmed",
        "--key",
        "e2e-other-hold"
      ])

    assert %{"incident" => %{"id" => id}} = JSON.decode!(out), out
    id
  end

  defp resolve_other!(ctx, incident) do
    cli!(ctx, [
      "harness-health-resolve-other",
      "--harness",
      ctx.leg.harness,
      "--host",
      E2E.machine(),
      "--incident",
      incident,
      "--observed-state",
      "answering",
      "--exact-probe",
      "e2e probe",
      "--output-digest",
      sha256("answered"),
      "--recovery-condition-digest",
      sha256(@other_condition),
      "--cause",
      "the e2e probe answers again",
      "--key",
      "e2e-other-hold-resolved"
    ])
  end

  defp sha256(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  # The account limits cleared, of those recorded since `since`.
  defp cleared_limits(ctx, since) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id, accountId, clearCause FROM account_limits " <>
        "WHERE clearedAt IS NOT NULL AND observedAt >= #{since}"
    )
  end

  defp lifted_at_reset(ctx, since) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id FROM lifecycle_events WHERE kind='rate_limit_hold_released' AND ts >= #{since}"
    )
  end

  # The shared login's usage reads `used` percent, and Tightbeam reads it.
  defp usage!(ctx, used) do
    script!(ctx, [], [], %{"used_percent" => %{shared() => used}})
    refresh!(ctx)
  end

  defp refresh!(ctx), do: cli!(ctx, ["capacity", "--refresh", "--json"])

  # The organization commits the docs/saved-rules examples to its own
  # identity, with the named recipient filled in.
  defp restart_with_rails!(ctx, named, rails) do
    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn ->
        identity = Path.join(ctx.base_dir, "identity")
        File.mkdir_p!(Path.join(identity, "rules"))

        for rail <- rails do
          relative = "rules/#{rail}.toml"

          text =
            @examples
            |> Path.join("#{rail}.toml")
            |> File.read!()
            |> String.replace("agent:main:clawline:<user>:main s_<suffix>", named)
            |> String.replace("<user>", ctx.client.user_id)

          File.write!(Path.join(identity, relative), text)
          git!(identity, ["add", relative])
        end

        git!(identity, ["commit", "-q", "-m", "Add the organization's rails"])
        :ok
      end)

    %{ctx | sandbox: sandbox, gateway: sandbox.gateway}
  end

  defp git!(dir, args) do
    config = ["-c", "user.name=e2e", "-c", "user.email=e2e@example.invalid"]
    {out, code} = System.cmd("git", config ++ args, cd: dir, stderr_to_stdout: true)
    assert code == 0, out
  end

  # The messages delivered to `session` that carry `text`, each once per
  # occurrence: a batch of notices can carry several.
  defp told(ctx, session, text) do
    for %{"role" => role, "content" => content} <- Substrate.messages(ctx.base_dir, session),
        role != "assistant",
        content = to_string(content),
        _ <- :binary.matches(content, text),
        do: content
  end

  defp prompts(ctx, session, text), do: length(told(ctx, session, text))

  defp told!(ctx, session, text, count) do
    assert await(fn -> prompts(ctx, session, text) >= count end),
           failure(
             ctx,
             "#{session} was told #{inspect(text)} #{prompts(ctx, session, text)} " <>
               "times, not #{count}"
           )
  end

  # After a while for anything late to arrive, each count is exact.
  defp settled!(ctx, expected) do
    Process.sleep(10_000)

    for {session, text, count} <- expected,
        do:
          assert(
            prompts(ctx, session, text) == count,
            failure(
              ctx,
              "#{session} was told " <>
                "#{inspect(text)} #{prompts(ctx, session, text)} times, not #{count}"
            )
          )
  end

  # A message sent while usage is out, then two more that arrive during the hold.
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

  # Claude can repeat DONE-A in its reply to a Tightbeam notice. Count the
  # reply to the original question separately and verify any extra reply.
  defp refused_once!(ctx, notice_text \\ "could not run: ")

  defp refused_once!(%{leg: %{harness: "claude"}} = ctx, notice_text) do
    assert await(fn -> Enum.any?(answered_messages(ctx), &(&1 == "Please answer ASK-A")) end),
           failure(ctx, "no DONE-A")

    assert {[_], notices} =
             Enum.split_with(answered_messages(ctx), &(&1 == "Please answer ASK-A"))

    assert length(notices) <= 1
    for notice <- notices, do: assert(notice =~ notice_text)
  end

  defp refused_once!(ctx, _notice_text), do: answered!(ctx, ctx.main_key, "A")

  # What each DONE-A from Main replies to.
  defp answered_messages(ctx) do
    asked = Map.new(Substrate.messages(ctx.base_dir, ctx.main_key), &{&1["id"], &1["content"]})
    for answer <- answers(ctx, ctx.main_key, "A"), do: asked[answer["replyToMessageId"]]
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

  # The status of each turn that ran a question, oldest first.
  defp attempts(ctx, letter) do
    ctx.base_dir
    |> Substrate.query("""
    SELECT turns.status FROM turns
    JOIN messages ON messages.id = turns.messageId
    WHERE messages.content = 'Please answer ASK-#{letter}'
    ORDER BY turns.seq
    """)
    |> Enum.map(& &1["status"])
  end
end
