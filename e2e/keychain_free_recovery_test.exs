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

    test "a Keychain-only Claude login tries a queued turn at each provider reset", context do
      {ctx, _rows} = start_on_both(context)
      cli!(ctx, ["config", "set", "account-switching", "off", "--harness", "claude"])
      other = spawn!(ctx, "waiting")
      wake(ctx, other, "Z")
      answered!(ctx, other, "Z")

      script!(ctx, [shared()], [], %{"claude_reset_after_seconds" => 180})
      wake(ctx, other, "C")
      _ctx = post(ctx, "A")
      assert await(fn -> holds(ctx) == ["open"] end), failure(ctx, "no hold")

      shared_claude_keychain_only!(ctx)
      wake(ctx, other, "D")
      first_reset = reset_due_at(ctx)
      assert is_integer(first_reset)

      assert await(fn ->
               Enum.any?(checks(ctx), fn row ->
                 row["outcome"] == "uncheckable" and
                   is_binary(row["errorExcerpt"]) and row["errorExcerpt"] =~ "Keychain-free check"
               end)
             end),
             failure(ctx, "the throwaway probe did not defer to a real turn")

      assert await(fn ->
               Enum.any?(requests(ctx), fn request ->
                 request["rule"] == "askD" and request["reply"] == "usage_limit" and
                   request["t"] * 1_000 >= first_reset
               end)
             end),
             failure(ctx, "no queued turn was refused at the first reset")

      assert await(fn ->
               reset = reset_due_at(ctx)
               holds(ctx) == ["open"] and is_integer(reset) and reset > first_reset
             end),
             failure(ctx, "the second refusal did not re-arm the hold")

      script!(ctx, [])
      answered!(ctx, other, "D")
      assert answered_by(ctx, "D") == [shared()]
      assert await(fn -> holds(ctx) == ["resolved"] end), failure(ctx, "hold did not clear")
    end

    defp schedules(ctx) do
      Substrate.query(
        ctx.base_dir,
        "SELECT status FROM harness_health_recovery_schedules WHERE failureClass='rate-limit-dead'"
      )
    end

    defp reset_due_at(ctx) do
      [%{"dueAt" => due_at}] =
        Substrate.query(
          ctx.base_dir,
          "SELECT MAX(dueAt) AS dueAt FROM wakes WHERE consumer='rate_limit_reset' AND state='pending'"
        )

      due_at
    end
  end
end
