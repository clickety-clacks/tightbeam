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

    defp schedules(ctx) do
      Substrate.query(
        ctx.base_dir,
        "SELECT status FROM harness_health_recovery_schedules WHERE failureClass='rate-limit-dead'"
      )
    end
  end
end
