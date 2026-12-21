defmodule Tightbeam.E2E.KeychainFreeRecoveryTest do
  use Tightbeam.E2E.Case, area: "keychain-free-recovery", harnesses: ["claude"]

  if :os.type() == {:unix, :darwin} do
    import Tightbeam.E2E.Accounts

    alias Tightbeam.ClientE2E.Substrate

    @moduletag timeout: 30 * 60_000
    @moduletag stands_in: "Anthropic endpoints and the Claude browser sign-in"

    test "an expired Claude login suspends recovery until an explicit retry", context do
      {ctx, _rows} = start_on_both(context)
      cli!(ctx, ["config", "set", "account-switching", "off", "--harness", "claude"])
      other = spawn!(ctx, "waiting")
      wake(ctx, other, "Z")
      answered!(ctx, other, "Z")

      script!(ctx, [shared()])
      wake(ctx, other, "C")
      _ctx = post(ctx, "A")
      assert await(fn -> holds(ctx) == ["open"] end), failure(ctx, "no hold")

      shared_claude_expiry!(ctx, 1)
      wake(ctx, other, "D")

      assert await(fn ->
               Enum.any?(
                 checks(ctx),
                 &(&1["errorExcerpt"] == "Claude OAuth access token has expired")
               ) and
                 schedules(ctx) == [%{"status" => "withdrawn"}]
             end),
             failure(ctx, "expired login did not suspend scheduled recovery")

      assert holds(ctx) == ["open"]
      assert answers(ctx, other, "D") == []

      [%{"id" => incident}] =
        Substrate.query(
          ctx.base_dir,
          "SELECT id FROM harness_health_incidents WHERE failureClass='rate-limit-dead' AND state='open'"
        )

      shared_claude_expiry!(ctx, 4_102_444_800_000)
      script!(ctx, [])
      cli!(ctx, ["harness-health-retry", incident])

      assert await(fn -> holds(ctx) == ["resolved"] end),
             failure(ctx, "explicit retry did not lift hold")

      answered!(ctx, other, "D")
      assert answered_by(ctx, "D") == [shared()]
    end

    test "a Keychain-only Claude login tries a queued turn after its account reset wake fires",
         context do
      {ctx, _rows} = start_on_both(context)
      cli!(ctx, ["config", "set", "account-switching", "on", "--harness", "claude"])
      other = spawn!(ctx, "waiting")
      shared_id = ctx.accounts[shared()]

      # Warm both engines so that both refusals come from normal turns.
      cli!(ctx, ["tune", "--session", other, "--account", ctx.accounts[second()]])
      wake(ctx, other, "X")
      answered!(ctx, other, "X")
      assert answered_by(ctx, "X") == [second()]
      cli!(ctx, ["tune", "--session", other, "--account", "none"])
      wake(ctx, other, "Z")
      answered!(ctx, other, "Z")
      assert answered_by(ctx, "Z") == [shared()]

      resets = %{"claude_account_reset_after_seconds" => %{shared() => 180}}
      script!(ctx, [shared(), second()], [], resets)
      _ctx = post(ctx, "A")
      assert await(fn -> holds(ctx) == ["open"] end), failure(ctx, "no hold")

      wake(ctx, other, "D")
      assert [%{"id" => limit, "resetAt" => first_reset, "evidenceTurnSeq" => evidence}] =
               standing_account_limit(ctx, shared_id)

      original = "account-rate-limit-reset:#{limit}:#{first_reset}:#{evidence}"
      assert wake_state(ctx, original) == [%{"state" => "pending"}]

      # The original wake requests an ordinary recovery check. Switch the
      # fixture to Keychain-only after consumption to cover the replacement wake.
      assert await(fn -> wake_state(ctx, original) == [%{"state" => "fired"}] end),
             failure(ctx, "account reset wake did not fire")

      assert answers(ctx, other, "D") == []
      shared_claude_keychain_only!(ctx)

      deadline = System.monotonic_time(:millisecond) + :timer.minutes(9)

      assert await(
               fn ->
                 Enum.any?(checks(ctx), fn row ->
                   row["outcome"] == "uncheckable" and
                     JSON.decode!(row["routeJson"])["accountId"] == shared_id and
                     is_binary(row["errorExcerpt"]) and row["errorExcerpt"] =~ "Keychain-free check"
                 end)
               end,
               deadline
             ),
             failure(ctx, "the throwaway probe did not defer to a real turn")

      assert await(fn ->
               wake_state(ctx, original <> ":recovery-trial") == [%{"state" => "fired"}]
             end),
             failure(ctx, "the consumed account wake was not replaced")

      assert [_] =
               Substrate.query(ctx.base_dir, """
                 SELECT id FROM lifecycle_events
                 WHERE kind='rate_limit_hold_released' AND subject='#{shared_id}'
               """)

      assert await(fn ->
               Enum.any?(requests(ctx), fn request ->
                 request["rule"] in ["askA", "askD"] and request["reply"] == "usage_limit" and
                   request["account"] == shared() and request["t"] * 1_000 >= first_reset
               end)
             end),
             failure(ctx, "no queued turn was refused at the first reset")

      assert await(fn ->
               Enum.any?(standing_account_limit(ctx, shared_id), &(&1["resetAt"] > first_reset)) and
                 "open" in holds(ctx)
             end),
             failure(ctx, "the second refusal did not re-arm the hold")

      script!(ctx, [second()])
      answered!(ctx, other, "D")
      assert answered_by(ctx, "D") == [shared()]
      assert await(fn -> "open" not in holds(ctx) end), failure(ctx, "hold did not clear")
    end

    defp schedules(ctx) do
      Substrate.query(
        ctx.base_dir,
        "SELECT status FROM harness_health_recovery_schedules WHERE failureClass='rate-limit-dead'"
      )
    end

    defp standing_account_limit(ctx, account_id) do
      Substrate.query(ctx.base_dir, """
        SELECT id,resetAt,evidenceTurnSeq FROM account_limits
        WHERE accountId='#{account_id}' AND scope='account'
          AND resetSource='provider_stated' AND clearedAt IS NULL
      """)
    end

    defp wake_state(ctx, wake_id) do
      Substrate.query(ctx.base_dir, "SELECT state FROM wakes WHERE wakeId='#{wake_id}'")
    end
  end
end
