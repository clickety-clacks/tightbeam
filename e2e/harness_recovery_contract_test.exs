defmodule Tightbeam.E2E.HarnessRecoveryContractTest do
  # The recovery contract every harness must provide, through the packaged
  # gateway. A usage-limit refusal of ordinary turns puts the harness on hold;
  # the real recovery scheduler and dispatcher check the held route through the
  # adapter's required recovery_check; only a fresh successful answer to that
  # check, or the provider's stated reset, lifts the hold.
  #
  # The provider is the scripted model server. Its refusals are its existing
  # recorded shapes for Codex (429 usage limit) and Claude (429 with unified
  # rate-limit headers). "Unanswered" is a transport stall, not a provider
  # claim. Pi and Cursor are manual (operator ruling) and Antigravity's quota
  # refusal has no recorded wire shape here, so neither is driven below; the
  # package check covers that their adapters implement the operation.
  use Tightbeam.E2E.Case, area: "harness-recovery-contract", harnesses: ["codex", "claude"]

  import Tightbeam.E2E.Accounts

  alias Tightbeam.ClientE2E.Substrate

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "the provider's endpoints and the harness CLI's browser sign-in"

  @recovery_prompt ~s(Reply with exactly {"ok":true}.)
  @check_wait_ms :timer.minutes(9)

  test "a held login is checked on its exact route, stays held on a refused or unanswered " <>
         "check despite room in its cached usage, and returns to ordinary turns by a fresh " <>
         "answer or its scheduled recovery",
       context do
    {ctx, _rows} = start_on_both(context)
    assert_recovery_contract_shipped!(ctx)
    shared_id = ctx.accounts[shared()]
    second_id = ctx.accounts[second()]

    # Switching off: the shared login alone is held, and the second login is
    # the nearby route that is never refused.
    cli!(ctx, ["config", "set", "account-switching", "off", "--harness", ctx.leg.harness])
    other = spawn!(ctx, "waiting")
    wake(ctx, other, "Z")
    answered!(ctx, other, "Z")

    # Ordinary admission meets the usage-limit refusal and enters the hold.
    script!(ctx, [shared()])
    wake(ctx, other, "C")
    ctx = post(ctx, "A")
    assert await(fn -> holds(ctx) == ["open"] end), failure(ctx, "no usage-limit hold")
    [incident] = open_holds(ctx)
    assert incident["harness"] == ctx.leg.harness
    [%{"host" => host}] = account(ctx, shared_id)
    assert incident["host"] == host
    held_model = refused_turn_model(ctx, "A")

    # Still limited, though a fresh usage read shows room: the check is refused
    # and the hold stays. Cached usage is not recovery evidence.
    since = now_ms()

    still_limited = %{
      "id" => "recovery-still-limited",
      "when" => %{"text" => @recovery_prompt},
      "reply" => %{"usage_limit" => true}
    }

    script!(ctx, [], [still_limited])
    cli!(ctx, ["capacity", "--refresh", "--json"])
    assert_cached_room!(ctx, shared_id, since)

    check!(ctx, incident, since, fn check ->
      check["outcome"] != "succeeded" and recovery_request?(ctx, "recovery-still-limited")
    end)

    if ctx.leg.harness == "codex",
      do: assert(Enum.any?(checks_since(ctx, since), &(&1["outcome"] == "failed")))

    still_held!(ctx, other)

    # Unanswered: the provider stalls past the check's deadline. The check is
    # inconclusive and the hold stays, though usage still reads as room.
    since = now_ms()

    unanswered = %{
      "id" => "recovery-unanswered",
      "when" => %{"text" => @recovery_prompt},
      "reply" => %{"text" => ~s({"ok":true}), "slow" => 400}
    }

    script!(ctx, [], [unanswered])
    check!(ctx, incident, since, &(&1["outcome"] == "inconclusive"))
    assert recovery_request?(ctx, "recovery-unanswered")
    still_held!(ctx, other)

    # A fresh successful answer on the held route lifts the hold early, and the
    # waiting turns then run through ordinary admission on that login.
    since = now_ms()
    script!(ctx, [], [answered()])

    check!(ctx, incident, since, &(&1["outcome"] == "succeeded"))
    assert await(fn -> holds(ctx) == ["resolved"] end), failure(ctx, "still on hold")

    [lifted | _] = for %{"outcome" => "succeeded"} = c <- checks_since(ctx, since), do: c
    replied!(ctx, ctx.main_key, "A")
    replied!(ctx, other, "C")
    assert answered_by(ctx, "A") == [shared()]
    assert answered_by(ctx, "C") == [shared()]

    assert Enum.all?(answer_requests(ctx, ["A", "C"]), &(&1["t"] * 1_000 >= lifted["startedAt"])),
           failure(ctx, "a waiting turn ran before the recovery check succeeded")

    # Every check named exactly the held route; none named the nearby login,
    # which was never refused and holds no limit.
    assert_exact_route!(ctx, shared_id, host, held_model)

    refute Enum.any?(checks(ctx), &(JSON.decode!(&1["routeJson"])["accountId"] == second_id)),
           failure(ctx, "a recovery check named the unaffected login")

    refute Enum.any?(requests(ctx), &(&1["account"] == second() and &1["reply"] == "usage_limit"))
    assert standing_limits(ctx, second_id) == []

    # Scheduled recovery: held again, with no explicit retry. Claude's refusal
    # states a reset; Codex's names none and is checked again on schedule.
    scheduled_recovery!(ctx, other, shared_id)
  end

  # The hold's second episode comes back without `harness-health-retry`.
  defp scheduled_recovery!(ctx, other, shared_id) do
    before = length(holds(ctx))
    since = now_ms()
    reset_s = div(div(since, 1_000) + 90 + 59, 60) * 60

    if ctx.leg.harness == "claude",
      do: script!(ctx, [], [], %{"claude_account_resets_at" => %{shared() => [reset_s]}}),
      else: script!(ctx, [shared()])

    wake(ctx, other, "E")
    ctx = post(ctx, "F")

    assert await(fn -> length(holds(ctx)) == before + 1 and "open" in holds(ctx) end),
           failure(ctx, "no second hold")

    [incident] = open_holds(ctx)

    assert [%{"intervalMs" => interval}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT intervalMs FROM harness_health_recovery_schedules WHERE holdId='#{incident["id"]}'"
             )

    assert is_integer(interval) and interval > 0

    if ctx.leg.harness == "claude" do
      assert Enum.any?(standing_limits(ctx, shared_id), &(&1["resetAt"] == reset_s * 1_000)),
             failure(ctx, "the stated reset was not recorded")
    else
      # The scheduled check finds the login still refused first.
      assert await(
               fn -> Enum.any?(checks_since(ctx, since), &(&1["outcome"] == "failed")) end,
               System.monotonic_time(:millisecond) + @check_wait_ms
             ),
             failure(ctx, "no scheduled check while still limited")

      script!(ctx, [], [answered()])
    end

    assert await(
             fn -> Enum.count(holds(ctx), &(&1 == "resolved")) == before + 1 end,
             System.monotonic_time(:millisecond) + @check_wait_ms
           ),
           failure(ctx, "the hold did not come back on schedule")

    replied!(ctx, ctx.main_key, "F")
    replied!(ctx, other, "E")
    assert answered_by(ctx, "F") == [shared()]
    assert answered_by(ctx, "E") == [shared()]

    if ctx.leg.harness == "claude" do
      assert Enum.all?(answer_requests(ctx, ["E", "F"]), &(&1["t"] >= reset_s)),
             failure(ctx, "a waiting turn ran before the stated reset")
    end
  end

  # The installed package's modules implement the required operation for every
  # harness it knows, dormant ones included. No gateway or provider is used.
  defp assert_recovery_contract_shipped!(ctx) do
    fixture = Path.expand("support/recovery_contract_fixture.exs", __DIR__)

    {out, code} =
      System.cmd(
        Path.join(ctx.sandbox.package, "bin/tightbeam-gateway"),
        ["eval", "Code.require_file(System.fetch_env!(\"TB_E2E_RECOVERY_CONTRACT\"))"],
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", Path.join(ctx.sandbox.dir, "recovery-contract-fixture")},
          {"RELEASE_NODE", nil},
          {"TIGHTBEAM_NODE", nil},
          {"ERL_FLAGS", "+S 2:2 +SDcpu 1 +SDio 1"},
          {"TB_E2E_RECOVERY_CONTRACT", fixture}
        ],
        stderr_to_stdout: true
      )

    assert code == 0, out
    assert out =~ "recovery-contract: verified", out
  end

  defp answered do
    %{
      "id" => "recovery-answered",
      "when" => %{"text" => @recovery_prompt},
      "reply" => %{"text" => ~s({"ok":true})}
    }
  end

  # Asks for a check now, and again every 15 seconds while none matches (a
  # request made while one is running joins it), until a finished check
  # started since `since` satisfies `done?`.
  defp check!(ctx, incident, since, done?) do
    deadline = System.monotonic_time(:millisecond) + @check_wait_ms
    asked = :counters.new(1, [])
    :counters.put(asked, 1, System.monotonic_time(:millisecond) - 15_000)

    assert await(
             fn ->
               matched? =
                 Enum.any?(
                   checks_since(ctx, since),
                   &(is_integer(&1["finishedAt"]) and done?.(&1))
                 )

               now = System.monotonic_time(:millisecond)

               if not matched? and now - :counters.get(asked, 1) >= 15_000 do
                 retry(ctx, incident["id"])
                 :counters.put(asked, 1, now)
               end

               matched?
             end,
             deadline
           ),
           failure(ctx, "no matching recovery check since #{since}")
  end

  # `harness-health-retry` refuses once the hold is resolved; that is expected here.
  defp retry(ctx, incident_id) do
    System.cmd(
      Path.join(ctx.base_dir, "bin/tightbeam"),
      ["harness-health-retry", incident_id, "--as-user", ctx.client.user_id],
      cd: ctx.sandbox.dir,
      env: [
        {"HOME", ctx.sandbox.home},
        {"TMPDIR", ctx.sandbox.tmp},
        {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
      ],
      stderr_to_stdout: true
    )
  end

  defp still_held!(ctx, other) do
    assert holds(ctx) == ["open"], failure(ctx, "the hold was lifted without a fresh answer")
    assert answers(ctx, ctx.main_key, "A") == []
    assert answers(ctx, other, "C") == []
  end

  defp assert_cached_room!(ctx, account_id, since) do
    assert [%{"sample" => sample, "completedAt" => at}] =
             Substrate.query(
               ctx.base_dir,
               "SELECT sample, completedAt FROM capacity_observations WHERE accountId='#{account_id}'"
             )

    assert is_binary(sample) and at >= since, failure(ctx, "no fresh usage reading")
    %{"windows" => [_ | _] = windows} = JSON.decode!(sample)
    assert Enum.all?(windows, &(&1["usedPercent"] < 100)), "usage reads exhausted: #{sample}"
  end

  defp assert_exact_route!(ctx, account_id, host, model) do
    routes = for check <- checks(ctx), do: JSON.decode!(check["routeJson"])
    assert routes != []

    for route <- routes do
      assert %{
               "harness" => harness,
               "host" => ^host,
               "sharedAccount" => "shared",
               "accountId" => ^account_id,
               "model" => ^model
             } = route

      assert harness == ctx.leg.harness
      assert is_integer(route["accountVersion"])
    end

    # Codex sends the held model itself on the recovery request.
    if ctx.leg.harness == "codex" do
      for %{"rule" => "recovery-" <> _} = request <- requests(ctx) do
        assert request["account"] == shared()
        assert request["model"] == model
      end
    end
  end

  defp recovery_request?(ctx, rule) do
    Enum.any?(requests(ctx), &(&1["rule"] == rule and &1["account"] == shared()))
  end

  defp answer_requests(ctx, letters) do
    for %{"rule" => "ask" <> letter, "reply" => "text"} = request <- requests(ctx),
        letter in letters,
        do: request
  end

  defp replied!(ctx, session, letter) do
    assert await(fn -> answers(ctx, session, letter) != [] end),
           failure(ctx, "no DONE-#{letter} from #{session}")
  end

  defp checks_since(ctx, since), do: Enum.filter(checks(ctx), &(&1["startedAt"] >= since))

  defp open_holds(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id, harness, host FROM harness_health_incidents " <>
        "WHERE failureClass='rate-limit-dead' AND state='open'"
    )
  end

  defp account(ctx, id),
    do: Substrate.query(ctx.base_dir, "SELECT host FROM provider_accounts WHERE id='#{id}'")

  # The model of the turn the provider refused: the route the hold records.
  defp refused_turn_model(ctx, letter) do
    assert [model] =
             ctx.base_dir
             |> Substrate.query("""
             SELECT DISTINCT turns.model FROM turns
             JOIN messages ON messages.id = turns.messageId
             WHERE messages.content = 'Please answer ASK-#{letter}'
             """)
             |> Enum.map(& &1["model"])

    assert is_binary(model) and model != ""
    model
  end

  defp standing_limits(ctx, account_id) do
    Substrate.query(ctx.base_dir, """
      SELECT resetAt FROM account_limits
      WHERE accountId='#{account_id}' AND clearedAt IS NULL
    """)
  end

  defp now_ms, do: System.system_time(:millisecond)
end
