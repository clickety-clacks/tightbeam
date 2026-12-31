defmodule Tightbeam.WorkItemPlans.ArtifactReadings do
  @moduledoc false

  alias Tightbeam.{Artifacts, DB, Wakes, WorkItemSummary}
  alias Tightbeam.DB.Txn

  # Order reads of the same carrier (including pins shared by several
  # artifacts) through publication, without holding the DB writer over I/O.
  def read(db, row, read) do
    key = if row[:custody] == "pinned", do: {:pin, row.content_sha256}, else: row.artifact_id

    :global.trans({{__MODULE__, db, key}, self()}, fn ->
      {result, source, observed} = read.()

      if observed != :skip do
        reading = sample(source, observed, row.content_sha256)

        cond do
          row[:custody] == "pinned" and (reading.conflict or is_nil(reading.sha256)) ->
            {:ok, _} = transaction(db, &pin_loss(&1, row.content_sha256, reading))

          row.produced_by_assignment_id ->
            {:ok, _} =
              transaction(db, fn txn ->
                if Artifacts.get_in_txn(txn, row.artifact_id) == row do
                  publish(txn, [row], reading)
                end
              end)

          true ->
            :ok
        end
      end

      result
    end)
  end

  def tombstone(db, digest, write) do
    :global.trans({{__MODULE__, db, {:pin, digest}}, self()}, fn ->
      result = write.()

      loss =
        case result do
          {:ok, _} -> :withdrawn
          {:error, {:tombstoned_secondary_cleanup_failed, _, _}} -> :withdrawn
          {:error, :invalid_tombstone_input} -> nil
          {:error, _} -> :unavailable
        end

      if loss do
        reading = sample("pinned_copy", loss, digest)
        {:ok, _} = transaction(db, &pin_loss(&1, digest, reading))
      end

      result
    end)
  end

  defp sample(source, observed, expected) do
    %{
      source: source,
      at: System.system_time(:millisecond),
      sha256: if(is_binary(observed), do: observed),
      reason: if(observed == :withdrawn, do: "withdrawn", else: "unavailable"),
      conflict:
        is_binary(expected) and is_binary(observed) and String.downcase(expected) != observed
    }
  end

  # A new read can satisfy only the selected artifact. A missing or corrupt
  # blob affects every reference to that pin, even on another work item.
  defp pin_loss(txn, digest, sample) do
    Txn.q(
      txn,
      """
      SELECT DISTINCT a.artifactId FROM work_item_plan_history h
      JOIN artifacts a ON a.artifactId=json_extract(h.document,'$.declaration.subject.artifactId')
      JOIN artifact_custody c ON c.artifactId=a.artifactId
      WHERE h.supersededAtVersion IS NULL AND c.status='pinned' AND a.contentSha256=?1
      """,
      [digest]
    )
    |> Enum.map(fn [id] -> Artifacts.get_in_txn(txn, id) end)
    |> then(&publish(txn, &1, sample))
  end

  # Loss of an archive path does not withdraw a separate capture or pin.
  def archive_loss_in_txn(txn, ids) do
    rows =
      for id <- ids,
          row = Artifacts.get_in_txn(txn, id),
          row[:custody] != "pinned",
          Txn.q(txn, "SELECT 1 FROM artifact_contents WHERE artifactId=?1", [id]) == [],
          do: row

    publish(txn, rows, sample("archived_home", :unavailable, nil))
  end

  defp publish(txn, rows, sample) do
    rows
    |> Enum.reject(&is_nil(&1.produced_by_assignment_id))
    |> Enum.group_by(& &1.work_item_id)
    |> Enum.each(fn {item, affected} ->
      readings = Map.new(affected, &{&1.artifact_id, sample})
      WorkItemSummary.source_changed_in_txn(txn, {:artifacts, item, readings})
    end)
  end

  def transaction(db, write) do
    DB.transaction_then(
      db,
      write,
      fn txn, result ->
        Wakes.row_commit_in_txn(txn, [])
        result
      end,
      data_kind: "row-commit-effects"
    )
  end
end
