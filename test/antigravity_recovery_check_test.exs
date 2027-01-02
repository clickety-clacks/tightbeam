defmodule Tightbeam.AntigravityRecoveryCheckTest do
  # DRAFT (one-shot route). How Antigravity's recovery check judges one headless
  # `agy -p` run. The shapes are agy 1.5.22's documented print-mode behaviour:
  # exit 0 with the response printed; exit 3 with a structured `AGY_ERROR: {...}`
  # line on stderr for a model or agent API failure; and the individual-quota
  # notice agy can print as an ordinary reply. A recorded run of the pinned
  # binary against a scripted Gemini must confirm them before this is relied on.
  use ExUnit.Case, async: true

  alias Tightbeam.Harness.Antigravity.Recovery

  @quota_notice "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 27m52s."

  test "an ordinary answer passes" do
    assert Recovery.outcome(0, ~s({"ok":true}\n), "") == {:succeeded, nil}
  end

  test "the quota notice printed as an ordinary reply fails" do
    assert {:failed, excerpt} = Recovery.outcome(0, @quota_notice <> "\n", "")
    assert excerpt =~ "Individual quota reached"
  end

  test "a quota notice after the answer still fails" do
    assert {:failed, _} = Recovery.outcome(0, ~s({"ok":true}\n) <> @quota_notice, "")
  end

  test "a quota AGY_ERROR fails" do
    error = ~s(AGY_ERROR: {"status":"RESOURCE_EXHAUSTED","code":429,"retryable":false}\n)
    assert {:failed, excerpt} = Recovery.outcome(3, "", error)
    assert excerpt =~ "RESOURCE_EXHAUSTED"
  end

  test "another model or agent API failure fails" do
    assert {:failed, _} = Recovery.outcome(3, "", ~s(AGY_ERROR: {"status":"INTERNAL"}\n))
  end

  test "a model agy does not know cannot be checked" do
    assert {:uncheckable, _} = Recovery.outcome(1, "", ~s(unknown model "gemini-retired"\n))
  end

  test "a reply that is not the requested answer leaves the hold" do
    assert {:inconclusive, _} = Recovery.outcome(0, "I cannot do that right now.", "")
  end

  test "an AGY_ERROR beside a zero exit leaves the hold" do
    assert {:inconclusive, _} =
             Recovery.outcome(0, ~s({"ok":true}), ~s(AGY_ERROR: {"short_error":"x"}\n))
  end

  test "any other exit leaves the hold" do
    assert {:inconclusive, _} = Recovery.outcome(2, "", "usage error\n")
  end
end
