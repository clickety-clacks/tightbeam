defmodule Tightbeam.E2E.SwitchCompactionRecoveryTest do
  # A usage-limit hold whose only evidence is a switch compactor's quota
  # refusal: no ordinary turn was refused. Codex loses a conversation whose
  # history no longer fits its model, so Tightbeam compacts that history with
  # the cheaper configured Codex compactor on the serving login. The scripted
  # provider refuses the compactor as out of usage, and Codex is held on that
  # exact account, login version and compactor model.
  #
  # Only the Codex compactor is driven. Compaction is configured only for a
  # gpt-6-sol source, which runs on Codex. The Claude compactor needs a Claude
  # catalog entry, and a Claude subscription login has none
  # (Harness.Claude: subscription_catalog_unavailable), so with the e2e's
  # subscription logins it is never eligible. The bound-route recovery code
  # under test does not branch on harness.
  #
  # The refusal is the scripted server's existing Codex usage-limit shape.
  # "model_input_tokens" makes the source model's window smaller than the
  # history while the compactor's stays large enough to take it.
  use Tightbeam.E2E.Case, area: "harness-recovery-contract", harnesses: ["codex"]

  import Tightbeam.E2E.Accounts

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.{Case, Sandbox}

  @moduletag timeout: 30 * 60_000
  @moduletag stands_in: "OpenAI's endpoints and codex login's browser sign-in"

  @source "gpt-6-sol"
  @compactor "gpt-6-luna"
  @recovery_prompt ~s(Reply with exactly {"ok":true}.)
  @check_wait_ms :timer.minutes(9)

  test "a compactor's quota refusal holds Codex on the compactor's exact account and model; " <>
         "a refused check keeps it, a fresh answer lifts it and ordinary turns run there",
       context do
    {ctx, source, other} = held_by_compactor!(context)
    shared_id = ctx.accounts[shared()]
    [incident] = open_holds(ctx)
    [%{"rowVersion" => version}] = account_row(ctx, shared_id)

    # Still limited, though a fresh usage read shows room.
    since = now_ms()
    cscript!(ctx, [], [rule("recovery-still-limited", %{"usage_limit" => true})])
    cli!(ctx, ["capacity", "--refresh", "--json"])

    check!(ctx, incident, since, fn check ->
      check["outcome"] == "failed" and recovery_request?(ctx, "recovery-still-limited")
    end)

    assert holds(ctx) == ["open"], failure(ctx, "lifted without a fresh answer")
    assert answers(ctx, other, "K") == []

    # A fresh answer on the compactor's account and model lifts the hold.
    since = now_ms()
    cscript!(ctx, [], [rule("recovery-answered", %{"text" => ~s({"ok":true})})])
    check!(ctx, incident, since, &(&1["outcome"] == "succeeded"))
    assert await(fn -> holds(ctx) == ["resolved"] end), failure(ctx, "still on hold")

    [lifted | _] = for %{"outcome" => "succeeded"} = c <- checks_since(ctx, since), do: c
    lifted_route = JSON.decode!(lifted["routeJson"])
    assert is_integer(lifted_route["servingRevision"]), inspect(lifted_route)

    # The recovery storage for that account was cleared by the recorded result.
    assert Substrate.query(
             ctx.base_dir,
             "SELECT accountId FROM account_recovery_due WHERE accountId='#{shared_id}'"
           ) == []

    # The queued ordinary turn runs on the intended login, after the check.
    answered!(ctx, other, "K")
    assert answered_by(ctx, "K") == [shared()]

    assert Enum.all?(ask_requests(ctx, "K"), &(&1["t"] * 1_000 >= lifted["startedAt"])),
           failure(ctx, "the queued turn ran before the recovery check succeeded")

    assert_bound_routes!(ctx, shared_id, version)
    assert await(fn -> answers(ctx, source, "J") != [] end),
           failure(ctx, "the moved conversation never answered")
  end

  # Signing the managed shared login in again through onboarding renews the
  # hold's route at the new login version and asks for a fresh check right away
  # (Gateway.recheck_rate_limit_after_onboard -> RecoverySchedule.sign_in_renewed).
  # No check on the old version ever succeeds; only the renewed route's fresh
  # answer lifts the hold. A plain retry does not renew, so a check on the new
  # version shows onboarding renewed the route.
  test "a compactor hold on a login signed in again is checked only at its new version; " <>
         "the fresh answer lifts the hold and ordinary turns run there",
       context do
    {ctx, _source, other} = held_by_compactor!(context)
    shared_id = ctx.accounts[shared()]
    [incident] = open_holds(ctx)
    [%{"rowVersion" => version}] = account_row(ctx, shared_id)

    # Still limited when onboarding's own check runs.
    since = now_ms()
    cscript!(ctx, [], [rule("recovery-still-limited", %{"usage_limit" => true})])
    onboard!(ctx, shared())
    assert [%{"rowVersion" => newer}] = account_row(ctx, shared_id)
    assert newer > version, "signing in again did not change the login version"

    renewed? = &(JSON.decode!(&1["routeJson"])["accountVersion"] == newer)

    # The renewed route's check meets the still-limited answer: failed, and
    # the hold stays.
    check!(ctx, incident, since, fn check ->
      renewed?.(check) and check["outcome"] == "failed" and
        recovery_request?(ctx, "recovery-still-limited")
    end)

    for check <- checks_since(ctx, since),
        JSON.decode!(check["routeJson"])["accountVersion"] == version,
        do: refute(check["outcome"] == "succeeded", "old login proof was accepted")

    assert holds(ctx) == ["open"], failure(ctx, "lifted without a fresh answer")
    assert answers(ctx, other, "K") == []

    # A fresh answer on the renewed route lifts the hold.
    answered_since = now_ms()
    cscript!(ctx, [], [rule("recovery-answered", %{"text" => ~s({"ok":true})})])
    check!(ctx, incident, answered_since, &(renewed?.(&1) and &1["outcome"] == "succeeded"))

    assert await(fn -> holds(ctx) == ["resolved"] end), failure(ctx, "still on hold")

    [lifted | _] =
      for %{"outcome" => "succeeded"} = check <- checks_since(ctx, answered_since), do: check

    assert %{"accountId" => ^shared_id, "accountVersion" => ^newer, "model" => @compactor} =
             JSON.decode!(lifted["routeJson"])

    answered!(ctx, other, "K")
    assert answered_by(ctx, "K") == [shared()]
  end

  # Signs in on both logins with the compaction models offered, builds a
  # gpt-6-sol conversation larger than its window, loses it, and returns once
  # the compactor's refusal holds Codex with another agent's turn queued.
  defp held_by_compactor!(context) do
    ctx =
      Case.journey_ctx(context, fn sctx ->
        env = sign_in_shared!(sctx)
        cscript!(sctx, [])
        env
      end)

    {ctx, _rows} = Case.walk(ctx, ["J0"], Map.put(catalog(), "codex_login", "working"))
    cscript!(ctx, [])
    add_second!(ctx)
    assert [%{"id" => shared_id, "slot" => "shared"}, %{"id" => second_id}] = accounts(ctx)
    ctx = Map.put(ctx, :accounts, %{shared() => shared_id, second() => second_id})
    cli!(ctx, ["config", "set", "account-switching", "off", "--harness", "codex"])

    source = spawn!(ctx, "source", ["--model", @source])
    other = spawn!(ctx, "other")
    wake(ctx, other, "Z")
    answered!(ctx, other, "Z")

    # Two answered turns whose history is about 120 KB: more than the source
    # model's 100k window, within the compactor's 200k.
    for letter <- ["H", "I"] do
      cli!(ctx, ["wake", "--session", source, "--prompt", big_prompt(letter)])
      answered!(ctx, source, letter)
    end

    assert [] == holds(ctx)

    # The conversation is lost while the gateway is stopped; the next turn
    # starts a replacement with the history handed off.
    [%{"harnessSessionId" => conversation}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT harnessSessionId FROM harness_pointers WHERE sessionKey='#{source}' " <>
          "ORDER BY id DESC LIMIT 1"
      )

    client = SimClient.disconnect(ctx.client)

    {:ok, sandbox} =
      Sandbox.restart(ctx.sandbox, fn ->
        files =
          Path.wildcard(
            Path.join([ctx.base_dir, "homes/**/sessions/**", "*#{conversation}.jsonl"]),
            match_dot: true
          )

        assert files != [], "no Codex conversation file for #{conversation}"
        Enum.each(files, &File.rm!/1)
        :ok
      end)

    {:ok, client} = SimClient.reconnect(client)
    ctx = %{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}

    compactor_out =
      rule("compactor-out", %{"usage_limit" => true}, "Historical working context", @compactor)

    cscript!(ctx, [], [compactor_out])
    wake(ctx, source, "J")

    assert await(fn -> holds(ctx) == ["open"] end), failure(ctx, "no compactor hold")

    assert Enum.any?(requests(ctx), fn request ->
             request["rule"] == "compactor-out" and request["account"] == shared() and
               request["model"] == @compactor
           end),
           failure(ctx, "the compactor was not refused on the shared login")

    # The hold's only evidence is the compactor: no ordinary turn was refused.
    [incident] = open_holds(ctx)

    assert [_ | _] = observations = observations(ctx, incident["id"])

    assert Enum.all?(observations, fn o ->
             o["evidenceKind"] == "authoritative-provider" and
               String.starts_with?(o["correlationId"], "switch-compaction:")
           end),
           inspect(observations)

    refute Enum.any?(
             requests(ctx),
             &(&1["reply"] == "usage_limit" and &1["rule"] != "compactor-out")
           )

    wake(ctx, other, "K")
    {ctx, source, other}
  end

  defp big_prompt(letter) do
    filler = String.duplicate("history filler #{letter} ", 3_500)
    "Please answer ASK-#{letter}. #{filler}"
  end

  # The compaction source and compactor are offered on both logins, and the
  # source model's window is smaller than the history.
  defp catalog do
    models = Enum.uniq([ctx_leg_model(), @source, @compactor])

    %{
      "models" => %{"openai" => models, "anthropic" => ["claude-haiku-5-5"]},
      "account_models" => %{shared() => models, second() => models},
      "model_input_tokens" => %{@source => 100_000}
    }
  end

  defp ctx_leg_model do
    Tightbeam.E2E.Harnesses.resolve()
    |> Enum.find(&(&1.name == "codex"))
    |> Map.fetch!(:model)
  end

  defp cscript!(ctx, used_up, rules \\ []), do: script!(ctx, used_up, rules, catalog())

  defp rule(id, reply, text \\ @recovery_prompt, model \\ nil) do
    when_ = if model, do: %{"text" => text, "model" => model}, else: %{"text" => text}
    %{"id" => id, "when" => when_, "reply" => reply}
  end

  defp assert_bound_routes!(ctx, account_id, version) do
    routes = for check <- checks(ctx), do: JSON.decode!(check["routeJson"])
    assert routes != []

    for route <- routes do
      assert %{
               "harness" => "codex",
               "sharedAccount" => "shared",
               "accountId" => ^account_id,
               "accountVersion" => ^version,
               "model" => @compactor
             } = route
    end

    for %{"rule" => "recovery-" <> _} = request <- requests(ctx) do
      assert request["account"] == shared()
      assert request["model"] == @compactor
    end
  end

  # Asks for a check now, and again every 15 seconds while none matches.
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

  defp recovery_request?(ctx, id),
    do: Enum.any?(requests(ctx), &(&1["rule"] == id and &1["account"] == shared()))

  defp ask_requests(ctx, letter),
    do: for(%{"rule" => "ask" <> ^letter, "reply" => "text"} = r <- requests(ctx), do: r)

  defp checks_since(ctx, since), do: Enum.filter(checks(ctx), &(&1["startedAt"] >= since))

  defp open_holds(ctx) do
    Substrate.query(
      ctx.base_dir,
      "SELECT id FROM harness_health_incidents " <>
        "WHERE failureClass='rate-limit-dead' AND state='open' AND harness='codex'"
    )
  end

  defp observations(ctx, incident_id) do
    Substrate.query(
      ctx.base_dir,
      "SELECT evidenceKind, correlationId FROM harness_health_observations " <>
        "WHERE incidentId='#{incident_id}'"
    )
  end

  defp account_row(ctx, id),
    do: Substrate.query(ctx.base_dir, "SELECT rowVersion FROM provider_accounts WHERE id='#{id}'")

  defp now_ms, do: System.system_time(:millisecond)
end
