defmodule Tightbeam.AntigravityRecoveryCheckTest do
  # How Antigravity's recovery check reads one `agy -p --output-format json`
  # run: exit status, the printed result object and stderr. The quota notice is
  # the provider's recorded individual-quota text, which Antigravity can print
  # as an ordinary reply. The result keys (`status`, `response`,
  # `finished_reason`, `denied_actions`) and the exit 3 `AGY_ERROR` line follow
  # the pinned 1.5.22 binary's release notes and result field names; the
  # packaged journey runs the pinned binary itself.
  use ExUnit.Case, async: true

  alias Tightbeam.Harness.Antigravity.Recovery

  @model "gemini-held"
  @quota_notice "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 27m52s."

  defp result(fields), do: JSON.encode!(Map.merge(%{"status" => "SUCCESS"}, fields))

  test "the requested answer from a run that ended normally is room" do
    assert Recovery.outcome(0, result(%{"response" => ~s({"ok":true})}), "", @model) ==
             {:succeeded, nil}

    fenced = result(%{"response" => "```json\n{\"ok\": true}\n```", "model" => @model})
    assert Recovery.outcome(0, fenced, "", @model) == {:succeeded, nil}
  end

  test "a quota notice fails the check wherever it appears" do
    assert {:failed, excerpt} =
             Recovery.outcome(0, result(%{"response" => @quota_notice}), "", @model)

    assert excerpt =~ "Individual quota reached"

    assert {:failed, _} =
             Recovery.outcome(
               0,
               result(%{"response" => ~s({"ok":true}\n\n) <> @quota_notice}),
               "",
               @model
             )

    agy_error =
      ~s(AGY_ERROR: {"status":"RESOURCE_EXHAUSTED","code":429,"retryable":false,"message":"#{@quota_notice}"})

    assert {:failed, ^agy_error} =
             Recovery.outcome(3, result(%{"status" => "ERROR"}), agy_error <> "\n", @model)
  end

  test "another model or agent failure fails the check" do
    agy_error = ~s(AGY_ERROR: {"status":"UNAVAILABLE","code":503,"retryable":true})

    assert {:failed, ^agy_error} =
             Recovery.outcome(3, result(%{"status" => "ERROR"}), agy_error, @model)
  end

  test "a model agy does not know, or a different model, cannot be checked" do
    assert {:uncheckable, _} =
             Recovery.outcome(1, "", ~s(error: unknown model "gemini-held": not offered), @model)

    assert {:uncheckable, "Antigravity answered with gemini-default, not gemini-held"} =
             Recovery.outcome(
               0,
               result(%{"response" => ~s({"ok":true}), "model" => "gemini-default"}),
               "",
               @model
             )
  end

  test "anything short of the requested answer leaves the fence" do
    for output <- [
          result(%{"response" => "I cannot do that right now."}),
          result(%{"response" => ~s({"ok":true}), "finished_reason" => "error"}),
          result(%{
            "response" => ~s({"ok":true}),
            "denied_actions" => [%{"tool_name" => "shell"}]
          }),
          result(%{"status" => "ERROR", "response" => ~s({"ok":true})}),
          result(%{"result" => ~s({"ok":true})}),
          ~s({"ok":true}),
          ""
        ] do
      assert {:inconclusive, _} = Recovery.outcome(0, output, "", @model), output
    end

    assert {:inconclusive, _} =
             Recovery.outcome(
               0,
               result(%{"response" => ~s({"ok":true})}),
               "AGY_ERROR: {}",
               @model
             )

    assert {:inconclusive, "agy exited with status 1: " <> _} =
             Recovery.outcome(1, "", "error: not signed in", @model)
  end
end
