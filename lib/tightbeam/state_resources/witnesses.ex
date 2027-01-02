defmodule Tightbeam.StateResources.Witnesses do
  @moduledoc false

  alias Tightbeam.{Artifacts, Assignments, DB, StateResources, StateVisibility, TurnEvents}
  alias Tightbeam.DB.Txn
  alias Tightbeam.WorkItemPlans.History

  def read(db, id, principal, selectors, boundary, limit) do
    DB.read_transaction!(db, fn txn ->
      call = %{rest_principal: principal, include_work_item_summary: false}

      with %{plan: _, row_version: version} <- StateResources.query_work_item(txn, id, call) do
        page = History.page_in_txn(txn, id, selectors, boundary, limit)
        items = Enum.map(page.rows, &scope(txn, &1, principal))
        {version, items, Map.take(page, [:has_more_before, :has_more_after])}
      else
        _ -> nil
      end
    end)
  end

  defp scope(txn, row, principal) do
    [version, step, id, incarnation, generation, binding, ended, document] = row
    result = JSON.decode!(document)
    entry = result["declaration"]
    {observation, artifacts} = evidence(txn, result, principal)

    %{
      "stepId" => step,
      "incarnation" => incarnation,
      "expectationId" => id,
      "generation" => generation,
      "bindingVersion" => binding,
      "atVersion" => version,
      "current" => is_nil(ended),
      "state" => result["state"],
      "reason" => result["reason"],
      "declaration" => declaration(txn, entry, artifacts["access"], principal),
      "observation" => observation,
      "manual" => manual(txn, result["manual"], principal),
      "artifacts" => artifacts
    }
  end

  defp evidence(txn, %{"declaration" => %{"kind" => "artifact.digest"}} = result, principal) do
    id = result["declaration"]["subject"]["artifactId"]

    # Project the historical measurement, never today's digest or path.
    with row when is_map(row) <- Artifacts.get_in_txn(txn, id),
         true <- StateVisibility.core_detail_visible?(txn, "artifacts", row, principal) do
      reference = %{"artifactId" => id, "sha256" => result["sha256"]}

      observation =
        if result["asOf"] do
          Map.merge(reference, %{
            "access" => "visible",
            "authority" => "artifact",
            "at" => result["asOf"],
            "source" => result["source"]
          })
        end

      items = if result["sha256"], do: [reference], else: []
      {observation, %{"access" => "visible", "items" => items}}
    else
      missing ->
        block = %{"access" => if(is_nil(missing), do: "unavailable", else: "withheld")}
        {if(result["asOf"], do: block), block}
    end
  end

  # The operator ruling does not grant the reader access to a relay conversation.
  defp evidence(_, %{"declaration" => %{"kind" => "decision.choice"}} = result, _) do
    observation = if result["eventId"], do: %{"access" => "withheld"}
    {observation, %{"access" => "visible", "items" => []}}
  end

  # The producer, the head selection and the verdict have separate readers.
  # Use the historical fact reference. Never substitute today's pull head.
  defp evidence(txn, %{"declaration" => %{"kind" => "review.pull"}} = result, principal) do
    id = result["coverageFactId"] || result["factId"]

    with true <- is_integer(id),
         %{} = fact <- StateResources.query_condition_fact(txn, id),
         true <- StateVisibility.core_detail_visible?(txn, "condition facts", fact, principal) do
      source =
        case observation(txn, result["attestId"], principal) do
          nil ->
            reading = %{
              "access" => "visible",
              "authority" => "sentinel",
              "factId" => to_string(id),
              "at" => result["coverageAt"] || result["headAt"]
            }

            if result["state"] in ["awaiting", "stale"] and is_binary(result["binding"]),
              do: Map.put(reading, "head", result["binding"]),
              else: reading

          %{"access" => "visible"} = row ->
            Map.merge(row, %{"headFactId" => to_string(id), "headAt" => result["headAt"]})

          other ->
            other
        end

      {source, %{"access" => "visible", "items" => []}}
    else
      missing ->
        block = %{"access" => if(is_nil(missing), do: "unavailable", else: "withheld")}
        {if(id, do: block), block}
    end
  end

  defp evidence(txn, %{"declaration" => %{"kind" => "adapter.tool"}} = result, principal) do
    session = result["declaration"]["subject"]["sessionKey"]

    row = %{session_key: session}

    if StateVisibility.core_detail_visible?(txn, "transcript messages", row, principal) do
      {tool_observation(txn, session, result["eventId"]), %{"access" => "visible", "items" => []}}
    else
      block = %{"access" => "withheld"}
      {if(result["eventId"], do: block), block}
    end
  end

  defp evidence(_, %{"declaration" => %{"kind" => "command.receipt"}} = result, _) do
    block = %{"access" => "withheld"}
    {if(result["state"] != "awaiting", do: block), block}
  end

  defp evidence(txn, result, principal) do
    {observation(txn, result["attestId"], principal), %{"access" => "visible", "items" => []}}
  end

  # Follow the historical reference only. A late event must never fill an earlier gap.
  defp tool_observation(_, _, nil), do: nil

  defp tool_observation(txn, session, id) do
    case TurnEvents.query_by_id_in_txn(txn, session, id) do
      %{kind: "tool.ended", activity: %{"v" => 1, "phase" => "ended"} = activity} ->
        activity
        |> Map.take(~w(mapping reportedStatus termination covers omitted))
        |> Map.merge(%{
          "authority" => "adapter",
          "eventId" => id,
          "at" => activity["observedAt"],
          "access" => "visible"
        })

      _ ->
        %{"access" => "unavailable"}
    end
  end

  defp declaration(_, _, access, _) when access != "visible", do: %{"access" => access}

  defp declaration(_, %{"kind" => "adapter.tool"} = entry, "visible", _),
    do: Map.put(entry, "access", "visible")

  defp declaration(txn, %{"kind" => "decision.choice"} = entry, "visible", principal) do
    ref = %{
      "sourceType" => "decisionRequest",
      "sourceId" => entry["subject"]["decisionRequestId"]
    }

    if StateResources.work_item_plan_source_visible?(txn, ref, principal),
      do: Map.put(entry, "access", "visible"),
      else: %{"access" => "withheld"}
  end

  defp declaration(txn, entry, "visible", principal) do
    producer = entry["subject"]["producerAssignment"]

    if StateResources.query_assignment(txn, producer, %{rest_principal: principal}),
      do: Map.put(entry, "access", "visible"),
      else: %{"access" => "withheld"}
  end

  defp observation(_txn, nil, _principal), do: nil

  defp observation(txn, id, principal) do
    sql = """
    SELECT assignmentId,verdictKind,commitRefs,ts,bySession
    FROM attests WHERE id=?1 AND kind='verdict'
    """

    with [[card, verdict, refs, at, reviewer]] <- Txn.q(txn, sql, [id]),
         true <-
           StateVisibility.core_detail_visible?(txn, "attests", %{assignment_id: card}, principal) do
      %{
        "access" => "visible",
        "authority" => "review",
        "attestId" => id,
        "assignmentId" => card,
        "verdict" => verdict,
        "commits" => commits(refs),
        "at" => at,
        "by" => %{"kind" => "agent", "relation" => nil, "sessionKey" => reviewer}
      }
    else
      false -> %{"access" => "withheld"}
      [] -> %{"access" => "unavailable"}
    end
  end

  defp commits(encoded) when is_binary(encoded) do
    with {:ok, refs} <- JSON.decode(encoded),
         {:ok, [_ | _] = canonical} <- Assignments.canonical_commit_refs(refs) do
      canonical |> Enum.map(&Map.take(&1, ~w(repo commit))) |> Enum.uniq()
    else
      _ -> []
    end
  end

  defp commits(_), do: []

  defp manual(txn, refs, principal) do
    if Enum.all?(refs, &StateResources.work_item_plan_source_visible?(txn, &1, principal)),
      do: %{"access" => "visible", "items" => refs},
      else: %{"access" => "withheld"}
  end
end
