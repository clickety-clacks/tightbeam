defmodule Tightbeam.WorkItemPlans.Sources do
  @moduledoc false

  alias Tightbeam.{Assignments, SentinelEvidence, SentinelLaunches}
  alias Tightbeam.CommandExecutions.Witness, as: CommandWitness
  alias Tightbeam.DB.Txn
  alias Tightbeam.WorkItemPlans.FixedReview

  # Only a lookup hint on the history interval. A callback chooses the rows
  # to refresh, never the answer. Re-read the source in the writer's txn.
  def index(result) do
    case key(result["declaration"]) do
      nil -> result
      key -> Map.put(result, "sourceKey", key)
    end
  end

  def key(%{"kind" => "review.pull", "subject" => %{"target" => target}}),
    do: sentinel_key(selection(target))

  def key(%{"kind" => "adapter.tool", "subject" => subject}),
    do: tool_key(subject["sessionKey"], subject["turnSeq"], subject["harnessToolCallId"])

  def key(%{"kind" => "command.receipt", "subject" => subject}),
    do: runner_key(subject["executionId"])

  def key(_), do: nil

  defp selection(target) do
    %{event: target["event"], scope: SentinelEvidence.selection(Map.take(target, ~w(repo pull)))}
  end

  defp sentinel_key(%{event: event, scope: scope}), do: JSON.encode!(["sentinel", event, scope])
  defp tool_key(session, turn, call), do: JSON.encode!(["adapter", session, turn, call])
  defp runner_key(id), do: JSON.encode!(["runner", id])

  # An active plan needs a sample even if nobody subscribed to notifications.
  # Keep the scope with the launch responsible for observing that selection.
  def demand_in_txn(txn, %{principal: {:process, _} = principal, params: %{launch: launch}}) do
    rows =
      Txn.q(
        txn,
        """
        SELECT json_extract(document,'$.sourceKey') AS source,
               MAX(json_extract(document,'$.afterFact') IS NOT NULL)
        FROM work_item_plan_history
        WHERE supersededAtVersion IS NULL AND json_extract(document,'$.sourceKey') IS NOT NULL
          AND json_extract(json_extract(document,'$.sourceKey'),'$[0]')='sentinel'
        GROUP BY source
        """
      )

    for [key, fresh] <- rows,
        ["sentinel", event, scope] = JSON.decode!(key),
        SentinelLaunches.resolve_in_txn(txn, launch, principal, event) do
      entry = %{kind: event, filter: %{"scope" => [scope]}}
      if fresh == 1, do: Map.put(entry, :resample, true), else: entry
    end
  end

  def demand_in_txn(_, _), do: []

  # Look up the active declarations on the assigned item, including calls
  # absent from the snapshot. Multiple turns may belong to the same plan.
  def turn_selections(txn, turns) do
    for turn <- turns,
        is_binary(turn.assignment_id),
        item = Assignments.resolved_work_item_id_in_txn(txn, turn.assignment_id),
        [key] <- turn_keys(txn, item, turn.session_key, turn.seq),
        reduce: %{} do
      selected -> Map.update(selected, item, MapSet.new([key]), &MapSet.put(&1, key))
    end
  end

  def affected(txn, change) do
    keys = changed_keys(txn, change)

    items =
      Txn.q(
        txn,
        """
        SELECT DISTINCT workItemId FROM work_item_plan_history
        WHERE supersededAtVersion IS NULL AND json_extract(document,'$.sourceKey') IS NOT NULL
          AND json_extract(document,'$.sourceKey') IN (SELECT value FROM json_each(?1))
        """,
        [JSON.encode!(keys)]
      )

    {MapSet.new(keys), items}
  end

  defp turn_keys(txn, item, session, seq) do
    Txn.q(
      txn,
      """
      SELECT json_extract(document,'$.sourceKey') FROM work_item_plan_history
      WHERE workItemId=?1 AND supersededAtVersion IS NULL
        AND json_extract(document,'$.sourceKey') IS NOT NULL
        AND json_extract(document,'$.declaration.kind')='adapter.tool'
        AND json_extract(document,'$.declaration.subject.sessionKey')=?2
        AND json_extract(document,'$.declaration.subject.turnSeq')=?3
      """,
      [item, session, seq]
    )
  end

  defp changed_keys(_, {:sentinel, obs}), do: [sentinel_key(obs.selection)]

  # Include rival launches. Their closure can restore a different launch's
  # coverage even when none of their samples supplied the selected head.
  defp changed_keys(txn, {:sentinel_coverage, launches}) do
    rows =
      Txn.q(
        txn,
        """
        SELECT DISTINCT o.event,o.selection FROM condition_fact_sentinel_launch c
        JOIN sentinel_observations o ON o.factId=c.factId
        WHERE c.launchId IN (SELECT value FROM json_each(?1)) AND o.mode='current'
        """,
        [JSON.encode!(Enum.map(launches, & &1.launch_id))]
      )

    for [event, scope] <- rows, do: sentinel_key(%{event: event, scope: scope})
  end

  defp changed_keys(_, {:adapter_activity, %{kind: "tool.ended"} = event}),
    do: [tool_key(event.session_key, event.turn_seq, event.tool_call["harnessToolCallId"])]

  defp changed_keys(txn, {:runner, execution_id}) do
    case CommandWitness.get_in_txn(txn, execution_id) do
      %{"assignmentId" => id} when is_binary(id) -> [runner_key(execution_id)]
      _ -> []
    end
  end

  # A subscription can keep a watcher polling across a gap in plan demand.
  # Require an ordered sample filed after this declaration became active.
  def resolve(txn, _, %{"kind" => "review.pull"}, nil, _) do
    [[cursor]] = Txn.q(txn, "SELECT COALESCE(MAX(id),0) FROM condition_facts")
    Map.put(awaiting(), "afterFact", cursor)
  end

  def resolve(txn, item, %{"kind" => "review.pull"} = entry, previous, actors) do
    target = entry["subject"]["target"]
    cursor = previous["afterFact"]
    {answer, sample} = SentinelEvidence.current_with_sample(txn, selection(target))

    case answer do
      _
      when is_integer(cursor) and
             (is_nil(sample) or sample.witness != "github.pull.head/v1" or
                sample.fact_id <= cursor) ->
        previous

      {:ok, %{witness: "github.pull.head/v1"} = obs, %{coverage: "live"}} ->
        oid = obs.result["head"]
        commits = [%{"repo" => target["repo"], "commit" => oid}]
        fixed = put_in(entry, ["subject", "target"], %{"commits" => commits})

        review =
          case FixedReview.resolve_in_txn(txn, item, fixed, actors) do
            :unrelated_producer -> unknown("unavailable")
            result -> result
          end

        review
        |> compare_binding(previous, oid)
        |> Map.merge(%{
          "binding" => oid,
          "factId" => obs.fact_id,
          "headAt" => obs.observed_at,
          "asOf" => review["asOf"] || obs.observed_at
        })

      {:unknown, "read-unavailable", _last} when sample.witness == "github.pull.head/v1" ->
        previous
        |> coverage_lost("read-unavailable")
        |> Map.merge(%{"coverageFactId" => sample.fact_id, "coverageAt" => sample.observed_at})

      {:unknown, reason, _last} ->
        coverage_lost(previous, reason)

      :awaiting ->
        if previous["binding"], do: coverage_lost(previous, "unavailable"), else: awaiting()

      _ ->
        coverage_lost(previous, "unavailable")
    end
  end

  def resolve(txn, item, %{"kind" => "adapter.tool"} = entry, _, _) do
    subject = entry["subject"]

    rows =
      Txn.q(
        txn,
        """
        SELECT e.id,t.assignmentId,e.activity FROM turn_events e
        JOIN turns t ON t.sessionKey=e.sessionKey AND t.seq=e.turnSeq
        WHERE e.sessionKey=?1 AND e.turnSeq=?2 AND e.kind='tool.ended'
          AND json_extract(e.toolCall,'$.harnessToolCallId')=?3
        """,
        [subject["sessionKey"], subject["turnSeq"], subject["harnessToolCallId"]]
      )

    case rows do
      [] ->
        tool_gap(txn, item, subject)

      [[id, card, encoded]] ->
        if card && Assignments.resolved_work_item_id_in_txn(txn, card) == item do
          activity = encoded && JSON.decode!(encoded)

          activity
          |> compare_tool(entry["want"])
          |> Map.merge(%{"eventId" => id, "asOf" => activity["observedAt"]})
        else
          unknown("unavailable")
        end

      _ ->
        unknown("conflicting")
    end
  end

  def resolve(txn, item, %{"kind" => "command.receipt"} = entry, _, _) do
    producer = entry["subject"]["producerAssignment"]

    receipt = CommandWitness.get_in_txn(txn, entry["subject"]["executionId"])

    with %{"exitCode" => expected} = want when map_size(want) == 1 <- entry["want"],
         %{"assignmentId" => ^producer} when is_binary(producer) <- receipt,
         ^item <- Assignments.resolved_work_item_id_in_txn(txn, producer) do
      case receipt do
        %{"state" => "finished", "measured" => %{"exitCode" => code, "signal" => signal}}
        when is_integer(code) != is_integer(signal) ->
          Map.put(compare(is_integer(code) and code == expected), "asOf", receipt["finishedAt"])

        %{"state" => state} when state in ["prepared", "started"] ->
          awaiting()

        _ ->
          unknown("incomplete")
      end
    else
      _ -> unknown("unavailable")
    end
  end

  defp compare_binding(%{"state" => "awaiting"} = result, previous, oid) do
    if previous["matched"] && previous["matched"] != oid do
      Map.merge(result, %{
        "state" => "stale",
        "reason" => "revision_changed",
        "matched" => previous["matched"]
      })
    else
      result
    end
  end

  defp compare_binding(%{"state" => "satisfied"} = result, _, oid),
    do: Map.put(result, "matched", oid)

  defp compare_binding(result, _, _), do: result

  defp coverage_lost(previous, cause) do
    reason = if cause in ["withdrawn", "conflicting"], do: cause, else: "unavailable"

    previous
    |> Map.take(~w(binding factId headAt matched))
    |> Map.merge(unknown(reason))
    |> Map.merge(%{"asOf" => previous["headAt"], "coverageReason" => cause})
  end

  # The turn must already belong to this item. Its call may not have started yet.
  def tool_linked?(txn, item, entry), do: assigned_turn(txn, item, entry["subject"]) != nil

  defp assigned_turn(txn, item, subject) do
    sql = "SELECT assignmentId,status,toolCoverage FROM turns WHERE sessionKey=?1 AND seq=?2"

    with [[card, status, coverage]] when is_binary(card) <-
           Txn.q(txn, sql, [subject["sessionKey"], subject["turnSeq"]]),
         ^item <- Assignments.resolved_work_item_id_in_txn(txn, card) do
      {status, coverage}
    else
      _ -> nil
    end
  end

  # A committed tool.ended always takes precedence, even if it arrived
  # after the snapshot. No coverage record can prove a tool result.
  defp tool_gap(txn, item, subject) do
    case assigned_turn(txn, item, subject) do
      nil -> unknown("unavailable")
      {status, _} when status in ["queued", "running"] -> awaiting()
      {_, coverage} -> missing_tool(coverage, subject["harnessToolCallId"])
    end
  end

  defp missing_tool(coverage, call) do
    with true <- is_binary(coverage),
         {:ok, %{"v" => 1, "openCalls" => calls}} when is_list(calls) <- JSON.decode(coverage),
         true <- call in calls do
      unknown("incomplete")
    else
      _ -> unknown("unavailable")
    end
  end

  defp compare_tool(%{"v" => 1, "phase" => "ended"} = activity, want) do
    status = activity["reportedStatus"]
    exit = activity["termination"]["exitCode"]

    cond do
      status not in ["completed", "failed"] -> unknown("incomplete")
      not Map.has_key?(want, "exitCode") -> compare(status == want["reportedStatus"])
      not is_integer(exit) -> unknown("incomplete")
      true -> compare(status == want["reportedStatus"] and exit == want["exitCode"])
    end
  end

  defp compare_tool(_, _), do: unknown("unavailable")

  defp compare(true), do: %{"state" => "satisfied", "reason" => nil}
  defp compare(false), do: %{"state" => "contradicted", "reason" => "different_outcome"}
  defp unknown(reason), do: %{"state" => "unknown", "reason" => reason, "asOf" => nil}
  defp awaiting, do: %{"state" => "awaiting", "reason" => "no_observation", "asOf" => nil}
end
