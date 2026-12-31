defmodule Tightbeam.WorkItemPlans.FixedReview do
  @moduledoc false

  alias Tightbeam.Assignments
  alias Tightbeam.DB.Txn

  @opposite %{"reviewed-clean" => "changes-requested", "verified" => "verification-failed"}

  # Normalize once, before comparing the declaration with a previous version.
  # A declaration names immutable pairs only. An attest may additionally carry
  # the remote and ref that were used to verify those pairs.
  def normalize(entries) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      with {:ok, normalized} <- normalize_entry(entry),
           false <- Enum.any?(acc, &(&1["id"] == normalized["id"])) do
        {:cont, {:ok, [normalized | acc]}}
      else
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      :error -> :error
    end
  end

  def normalize(_), do: :error

  defp normalize_entry(
         %{
           "id" => id,
           "v" => 1,
           "kind" => "review.verdict",
           "mode" => "current",
           "subject" =>
             %{
               "producerAssignment" => producer,
               "target" => %{"commits" => [_ | _] = commits} = target
             } = subject,
           "want" => %{"verdict" => verdict} = want
         } = entry
       )
       when map_size(entry) == 6 and map_size(subject) == 2 and map_size(target) == 1 and
              map_size(want) == 1 and is_binary(id) and is_binary(producer) and
              is_map_key(@opposite, verdict) do
    with true <- String.trim(id) != "" and String.trim(producer) != "",
         {:ok, refs} <- Assignments.canonical_commit_refs(commits),
         true <- Enum.all?(refs, &(map_size(&1) == 2 and String.trim(&1["repo"]) != "")) do
      {:ok, put_in(entry, ["subject", "target", "commits"], refs)}
    else
      _ -> :error
    end
  end

  defp normalize_entry(_), do: :error

  # Called with a normalized entry and the step's server-owned claimActors.
  # Return :unrelated_producer when the declaration has no producer on this
  # item. Only the scoped reader may disclose the decisive attest.
  def resolve_in_txn(%Txn{} = txn, work_id, entry, claim_actors) when is_binary(work_id) do
    producer = entry["subject"]["producerAssignment"]
    commits = entry["subject"]["target"]["commits"]
    wanted = entry["want"]["verdict"]

    if Assignments.resolved_work_item_id_in_txn(txn, producer) == work_id do
      txn
      |> conclusions(work_id, producer, wanted)
      |> Enum.find_value(result("awaiting", "no_observation"), fn [actor | row] ->
        unless "session:#{actor}" in claim_actors, do: resolve_candidate(row, commits, wanted)
      end)
    else
      :unrelated_producer
    end
  end

  # Linked verdicts are holder-only at admission (Assignments.verdict_in_txn).
  # bySession records that holder even after the review is handed off. A
  # reviewer without a direct work link inherits the producer's item. An
  # explicitly conflicting work link does not. Use the append order of the
  # original attest rows, not a correction's time or the current role binding.
  # Retirement records a structured interruption with the same close time,
  # even when initiated by a person. It does not withdraw the judgment.
  defp conclusions(txn, work_id, producer, wanted) do
    Txn.q(
      txn,
      """
      SELECT v.bySession, v.id, v.ts, v.verdictKind, v.commitRefs,
             EXISTS (SELECT 1 FROM assignment_revocations x
                     WHERE x.assignmentId=r.id AND x.revokedAt>=v.ts
                       AND x.revokedByProcess IS NULL
                       AND NOT EXISTS (
                         SELECT 1 FROM assignment_interruptions i
                         WHERE i.assignmentId=x.assignmentId AND i.ts=x.revokedAt
                           AND i.reason='interrupted-by-retire'))
      FROM assignments r
      JOIN attests v ON v.assignmentId=r.id
      WHERE r.reviewsAssignmentId=?1 AND (r.workItemId IS NULL OR r.workItemId=?2)
        AND v.kind='verdict' AND v.verdictKind IN (?3,?4)
        AND v.bySession IS NOT NULL
        AND v.bySession NOT IN (
          SELECT holderKey FROM assignments WHERE id=?1
          UNION ALL
          SELECT json_extract(b.value,'$.holderKey')
          FROM lifecycle_events e, json_each(e.detail,'$.before.assignments') b
          WHERE e.kind='session_custody_transferred'
            AND json_extract(b.value,'$.id')=?1
        )
      ORDER BY v.rowid DESC
      """,
      [producer, work_id, wanted, Map.fetch!(@opposite, wanted)]
    )
  end

  defp resolve_candidate([id, at, verdict, encoded, revoked], commits, wanted) do
    case target(encoded) do
      ^commits ->
        cond do
          revoked == 1 -> result("unknown", "withdrawn", id, at)
          verdict == wanted -> result("satisfied", nil, id, at)
          true -> result("contradicted", "different_outcome", id, at)
        end

      :unknown ->
        # An unscoped conclusion cannot approve an exact change or establish
        # that a prior approval still applies. Never fill in refs from a
        # correction, another attest or the work item's aggregate.
        result("unknown", "incomplete", id, at)

      _different_subject ->
        nil
    end
  end

  defp target(encoded) when is_binary(encoded) do
    with {:ok, refs} <- JSON.decode(encoded),
         {:ok, [_ | _] = canonical} <- Assignments.canonical_commit_refs(refs) do
      canonical |> Enum.map(&Map.take(&1, ~w(repo commit))) |> Enum.uniq()
    else
      _ -> :unknown
    end
  end

  defp target(_), do: :unknown

  defp result(state, reason, id \\ nil, at \\ nil),
    do: %{"state" => state, "reason" => reason, "attestId" => id, "asOf" => at}
end
