defmodule Tightbeam.StateResources.Witnesses do
  @moduledoc false

  alias Tightbeam.{Assignments, DB, StateResources, StateVisibility}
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
      "declaration" => declaration(txn, result["declaration"], principal),
      "observation" => observation(txn, result["attestId"], principal),
      "manual" => manual(txn, result["manual"], principal),
      "artifacts" => %{"access" => "visible", "items" => []}
    }
  end

  defp declaration(txn, entry, principal) do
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
