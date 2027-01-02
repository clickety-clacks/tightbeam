defmodule Tightbeam.AntigravityRecoveryCheckTest do
  # How Antigravity's recovery check reads one `agy -p --model <held>
  # --output-format stream-json` run: exit status, the NDJSON events and
  # stderr. The event shapes are the vendor's documented headless output
  # (https://antigravity.google/docs/cli/headless/#streaming-json): an `init`
  # event whose `init.model` is the model given with `--model`, `step_update`
  # events, and a closing `result` event with `status`, `response` and, on
  # failure, `error`. An unknown model ends with an `ERROR` result, exit 1 and
  # no fallback. The quota notice is the provider's recorded individual-quota
  # text, which Antigravity can send as an ordinary reply. These are not
  # recordings of the pinned binary; the packaged journey runs that binary.
  use ExUnit.Case, async: true

  alias Tightbeam.Harness.Antigravity.Recovery

  @model "gemini-held"
  @quota_notice "⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 27m52s."

  defp init(fields \\ %{"model" => @model}) do
    JSON.encode!(%{
      "event" => "init",
      "conversation_id" => "c1",
      "init" =>
        Map.merge(
          %{"cwd" => "/tmp/w", "tools" => ["view_file"], "permission_mode" => "request-review"},
          fields
        )
    })
  end

  defp step(fields) do
    JSON.encode!(%{
      "event" => "step_update",
      "step_update" =>
        Map.merge(%{"conversation_id" => "c1", "step_index" => 1, "state" => "DONE"}, fields)
    })
  end

  defp result(fields) do
    JSON.encode!(%{
      "event" => "result",
      "result" => Map.merge(%{"conversation_id" => "c1", "status" => "SUCCESS"}, fields)
    })
  end

  defp run(lines), do: Enum.join(lines, "\n") <> "\n"

  defp answer(response \\ ~s({"ok":true})) do
    [
      init(),
      step(%{"step_type" => "agent_response", "text_delta" => response}),
      result(%{"response" => response})
    ]
  end

  test "the requested answer from the held model is room" do
    assert Recovery.outcome(0, run(answer()), "", @model) == {:succeeded, nil}

    assert Recovery.outcome(0, run(answer("```json\n{\"ok\": true}\n```\n")), "", @model) ==
             {:succeeded, nil}
  end

  test "a quota notice fails the check wherever it appears" do
    assert {:failed, excerpt} = Recovery.outcome(0, run(answer(@quota_notice)), "", @model)
    assert excerpt =~ "Individual quota reached"

    assert {:failed, _} =
             Recovery.outcome(0, run(answer(~s({"ok":true}\n\n) <> @quota_notice)), "", @model)

    agy_error = ~s(AGY_ERROR: {"status":"RESOURCE_EXHAUSTED","code":429,"retryable":false})

    failed = [init(), result(%{"status" => "ERROR", "error" => @quota_notice})]
    assert {:failed, ^agy_error} = Recovery.outcome(3, run(failed), agy_error <> "\n", @model)
  end

  test "another model or agent failure fails the check" do
    agy_error = ~s(AGY_ERROR: {"status":"UNAVAILABLE","code":503,"retryable":true})
    failed = [init(), result(%{"status" => "ERROR", "error" => "model unavailable"})]

    assert {:failed, ^agy_error} = Recovery.outcome(3, run(failed), agy_error, @model)
  end

  test "an unknown model, or another model in use, cannot be checked" do
    refused =
      result(%{
        "conversation_id" => "",
        "status" => "ERROR",
        "error" =>
          "model gemini-held is not recognized as a known model or custom model in settings"
      })

    assert {:uncheckable, _} = Recovery.outcome(1, run([refused]), "", @model)

    other = [init(%{"model" => "gemini-default"}) | tl(answer())]

    assert Recovery.outcome(0, run(other), "", @model) ==
             {:uncheckable, "Antigravity ran gemini-default, not gemini-held"}
  end

  test "missing or ambiguous model evidence leaves the fence" do
    [_init | rest] = answer()

    for lines <- [rest, [init(%{}) | rest], [init(), init() | rest]] do
      assert {:inconclusive, _} = Recovery.outcome(0, run(lines), "", @model)
    end
  end

  test "anything short of the requested answer leaves the fence" do
    tool = step(%{"step_type" => "tool", "tool_name" => "run_command"})

    for lines <- [
          answer("I cannot do that right now."),
          [init(), tool, result(%{"response" => ~s({"ok":true})})],
          [init(), result(%{"status" => "CANCELED", "response" => ~s({"ok":true})})],
          [init(), result(%{"response" => ~s({"ok":true}), "finished_reason" => "error"})],
          [init()],
          answer() ++ [result(%{"response" => ~s({"ok":true})})],
          []
        ] do
      assert {:inconclusive, _} = Recovery.outcome(0, run(lines), "", @model)
    end

    assert {:inconclusive, _} = Recovery.outcome(0, run(answer()), "AGY_ERROR: {}", @model)

    assert {:inconclusive, "agy exited with status 1: " <> _} =
             Recovery.outcome(1, "", "error: authentication required", @model)
  end
end
