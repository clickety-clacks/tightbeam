defmodule Tightbeam.ReleaseCandidateRecoveryWorkflowTest do
  use ExUnit.Case, async: true

  @root Path.expand("..", __DIR__)
  @workflow Path.join(@root, ".github/workflows/release-candidate.yml")

  test "targeted recovery validates all failures and executes only named tests" do
    {output, status} =
      System.cmd("python3", [Path.join(__DIR__, "release_candidate_recovery_test.py")],
        stderr_to_stdout: true
      )

    assert status == 0, output
    assert output =~ "OK"
  end

  test "recovery resumes the original run while normal candidates keep their full gates" do
    workflow = File.read!(@workflow)
    [recover, normal] = String.split(workflow, "\n  metadata:\n", parts: 2)
    assert recover =~ "inputs.recovery_run_id != ''"
    assert recover =~ "--candidate-sha"
    assert recover =~ "--tests"
    assert recover =~ "actions/upload-artifact@v4"
    assert recover =~ "rerun-failed-jobs"
    refute recover =~ "scripts/verify_mix.sh"
    assert normal =~ "github.event_name != 'workflow_dispatch' || inputs.recovery_run_id == ''"
    assert normal =~ ~s([ "$CANDIDATE_SHA" = "$GITHUB_SHA" ])
    assert normal =~ "package:\n    needs: [metadata, test]"
    assert normal =~ "proof-linux:\n    needs: [metadata, package]\n    if: ${{ !cancelled() && needs.metadata.result == 'success' && needs.package.result == 'success' }}"
    assert normal =~ "scripts/recover_candidate_tests.py execute"
    assert normal =~ "scripts/verify_mix.sh >"
    assert normal =~ "(cd cli && cargo test --no-fail-fast)"
    assert normal =~ "steps.recovery.outputs.targeted == 'true'"
    assert normal =~ "targeted-test-result-${{ needs.metadata.outputs.candidate_sha }}"
    assert normal =~ "candidate-test-recovery.json"
  end
end
