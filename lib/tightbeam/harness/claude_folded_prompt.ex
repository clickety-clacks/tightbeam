defmodule Tightbeam.Harness.ClaudeFoldedPrompt do
  @moduledoc false

  alias Tightbeam.Harness.{AdapterPatch, Support}

  @version "0.120.1"
  @package "claude-agent-acp"
  # The ACP v1 core, which Tightbeam negotiates.
  @bundle "v1/acp-agent.js"
  @result_anchor "const isAutonomousResult = startedByClaudeCode && !answersPrompt;"
  @idle_anchor "// Turn-over is when a title may have landed or become"
  @helper_anchor "const findUnsettledTurn = (uuid) => (session.turnQueue ?? []).find((t) => t.promptUuid === uuid && !t.settled);"

  @helper ~S"""
  // A command folded into an autonomous cycle may never get a user echo.
  // Its completed frame can precede that cycle's result. Neither alone ends
  // the prompt: retain both, then wait for idle and background work to drain.
  const settleCompletedFoldedTurns = async () => {
      if (session.cancelled || isSteering(session.activeTurn) ||
          [...session.liveBackgroundTasks.values()].some(task => task.isSubagent && !task.endedPerLevel)) {
          return;
      }
      for (const turn of [...(session.turnQueue ?? [])]) {
          if (turn.settled || turn.commandFinished !== "completed" || !turn.foldedCycleResult ||
              (session.activeTurn && session.activeTurn !== turn)) {
              continue;
          }
          const result = turn.foldedCycleResult;
          // A different terminal fate must never be rewritten as delivery.
          // Leave unsupported result shapes on the existing recovery path.
          if (result.stop_reason !== "refusal" && !result.is_error &&
              (result.subtype !== "success" || result.stop_reason !== "end_turn")) {
              continue;
          }
          session.activeTurn = turn;
          if (result.stop_reason === "refusal") {
              await settleActive({ stopReason: "refusal" });
          } else if (result.is_error) {
              await failActiveWithSessionFailure("internal_error",
                  RequestError.internalError(undefined, "The consuming cycle of this folded prompt failed."),
                  "The consuming cycle of this folded prompt failed.");
          } else {
              // Usage was already reported for the consuming cycle. Do not
              // charge the preceding user turn's accumulated usage again.
              await settleActive({ stopReason: "end_turn" });
          }
      }
  };
  """

  @result ~S"""
  // Native command frames and results are consumed in stream order. Only a
  // dispatched command in this autonomous cycle can claim its real result;
  // zero-turn background placeholders are not a completed consuming cycle.
  if (isAutonomousResult && message.num_turns > 0) {
      for (const turn of session.turnQueue ?? []) {
          if (!turn.settled && turn.commandStarted && !turn.foldedCycleResult &&
              (!turn.commandFinished || turn.commandFinished === "completed")) {
              turn.foldedCycleResult = message;
          }
      }
  }
  """

  # The pinned adapter emits the classifier's explanation as a plain text
  # chunk. Preserve that text and mark its origin before it crosses ACP.
  @refusal_anchor ~S'content: { type: "text", text: lastRefusalExplanation },'
  @refusal_chunk @refusal_anchor <> ~S' _meta: { "tightbeam.dev/providerRefusal": true },'

  # Steer Current Turn. The adapter's steer joins any turn not yet `settled`,
  # but a turn's outcome is fixed when settleActive or
  # failActiveWithSessionFailure begins, and both await reports before the turn
  # settles. Close the turn to steering at those entries, and while a cancel is
  # pending, so a steer that cannot join the running turn answers
  # promptRequired instead of injected. The initialize marker tells
  # `Tightbeam.Harness.Claude.live_steering/1` that this guard is running.
  @steer_select_anchor "const turnInFlight = (session.turnQueue ?? []).find((turn) => !turn.settled);"
  @steer_select "const turnInFlight = session.cancelled ? undefined : (session.turnQueue ?? []).find((turn) => !turn.settled && !turn.tightbeamSteerClosed);"
  @steer_settle_anchor "            const turn = session.activeTurn;\n            if (!turn || turn.settled || turn.settling) {\n                return;\n            }"
  @steer_fail_anchor "const failActiveWithSessionFailure = async (kind, error, title, resetsAt) => {"
  @steer_advert_anchor "                steering: {\n                    supported: true,\n                },"
  @steer_advert "                steering: {\n                    supported: true,\n                    \"tightbeam.dev/turnEndGuard\": true,\n                },"

  @replacements [
    {@steer_select_anchor, @steer_select},
    {@steer_settle_anchor,
     @steer_settle_anchor <> "\n            turn.tightbeamSteerClosed = true;"},
    {@steer_fail_anchor,
     @steer_fail_anchor <>
       "\n            if (session.activeTurn) session.activeTurn.tightbeamSteerClosed = true;"},
    {@steer_advert_anchor, @steer_advert},
    {@refusal_anchor, @refusal_chunk},
    {@helper_anchor, @helper_anchor <> "\n" <> @helper},
    {@result_anchor, @result_anchor <> "\n" <> @result},
    {@idle_anchor,
     "await settleCompletedFoldedTurns();\n                                    " <> @idle_anchor}
  ]

  def fixture, do: Enum.map_join(@replacements, "\n", &elem(&1, 0))
  def patch(source), do: AdapterPatch.patch(source, @replacements, "claude", @version)

  def local(path),
    do: AdapterPatch.ensure!(path, @package, @bundle, @version, @replacements, "claude")

  def remote(target, path, detail) do
    script =
      AdapterPatch.remote_script(path, @package, @bundle, @replacements, "claude",
        version: @version
      )

    command = "node -e " <> Support.shell_quote(script)

    target.host_config.ssh
    |> Support.catalog_probe_argv(command)
    |> then(target.sh)
    |> AdapterPatch.remote_result(detail, "claude")
  end
end
