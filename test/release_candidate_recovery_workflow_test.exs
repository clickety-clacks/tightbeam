defmodule Tightbeam.ReleaseCandidateRecoveryWorkflowTest do
  use ExUnit.Case, async: true

  test "targeted recovery validates all failures and executes only named tests" do
    {output, status} =
      System.cmd("python3", [Path.join(__DIR__, "release_candidate_recovery_test.py")],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "OK"
  end
end
