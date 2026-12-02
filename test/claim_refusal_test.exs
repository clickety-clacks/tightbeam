defmodule Tightbeam.ClaimRefusalTest do
  use Tightbeam.TestCase, async: false

  for mode <- [
        "same-runtime",
        "captured-start",
        "restart",
        "inconclusive",
        "unassigned",
        "unassigned-legacy",
        "unassigned-uncertain"
      ] do
    @tag :tmp_dir
    @tag timeout: 180_000
    test "the real gateway contains failed claims and recovers FIFO: #{mode}", %{tmp_dir: tmp} do
      fixture = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "full_runtime_claim_refusal.exs")

      {output, status} =
        System.cmd(fixture.executable, fixture.args ++ [unquote(mode)],
          env: [{"MIX_ENV", "test"} | fixture.env],
          stderr_to_stdout: true
        )

      File.write!(Path.join(tmp, "runtime.log"), output)
      assert status == 0, output

      expected =
        if unquote(mode) == "unassigned-uncertain",
          do: "full-runtime-claim: uncertain resume reconciled consistently without runner",
          else:
            "full-runtime-claim: refusal contained; sibling completed; ordered recovery without gateway restart"

      assert output =~ expected
    end
  end
end
