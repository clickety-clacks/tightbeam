defmodule Tightbeam.HarnessProcess.Recovery do
  @moduledoc false
  alias Tightbeam.{DB, EventLog, HarnessProcess}

  # The detecting settlement route: observe the row and the exact fence
  # instance, evaluate proof with no transaction open (helper and SSH probes
  # may hold five-second timeouts, and the database owner must not wait on
  # them), then settle in one short transaction that re-checks the row, the
  # successor set and the fence instance. A write that lands between
  # observation and settlement makes settlement change nothing and name the
  # failed guard; the caller may retry against a fresh observation.
  def settle(db, launch_id, adapter_key, requester, receipt, reason \\ :process) do
    with {:ok, row, fence} <- observe(db, launch_id, adapter_key),
         {:ok, proof} <- proof(row, receipt) do
      commit(db, row, fence, proof, requester, reason)
    end
  end

  @doc false
  def settle_process_snapshot_absence(db, launch_id, adapter_key, requester, reason \\ :process) do
    with {:ok, row, fence} <- observe(db, launch_id, adapter_key),
         {:ok, snapshot} <- HarnessProcess.process_snapshot(row) do
      case recorded_process_absent?(row, snapshot) do
        :identity_missing ->
          {:error, :process_identity_missing}

        false ->
          {:error, :process_snapshot_present}

        true ->
          commit(
            db,
            row,
            fence,
            {:process_snapshot_absent, row.os_pid, row.process_group_id},
            requester,
            reason
          )
      end
    end
  end

  defp observe(db, launch_id, adapter_key) do
    case DB.transaction(db, fn txn ->
           with {:ok, row} <- HarnessProcess.fetch_in_txn(txn, launch_id),
                :ok <- guard_row(row, adapter_key),
                :ok <- guard_successor(txn, row),
                {:ok, fence} <- fence_instance(txn, adapter_key) do
             {:ok, row, fence}
           end
         end) do
      {:ok, observed} -> observed
      {:error, reason} -> {:error, {:settlement_persistence_failed, reason}}
    end
  end

  defp commit(db, observed, fence, proof, requester, reason) do
    {event_kind, event_detail} =
      case proof do
        {:process_snapshot_absent, pid, process_group_id} ->
          {
            "harness_launch_process_absent",
            %{
              launch_id: observed.launch_id,
              pid: pid,
              process_group_id: process_group_id,
              observation: "complete_process_snapshot_absent",
              requester: requester
            }
          }

        _ ->
          {
            "harness_launch_settled",
            %{
              launch_id: observed.launch_id,
              adapter_key: observed.adapter_key,
              proof: proof,
              requester: requester
            }
          }
      end

    result =
      DB.transaction(db, fn txn ->
        with {:ok, row} <- HarnessProcess.fetch_in_txn(txn, observed.launch_id),
             :ok <- guard_row(row, observed.adapter_key),
             :ok <- guard_unchanged(observed, row),
             :ok <- guard_successor(txn, row),
             :ok <- guard_fence(txn, observed.adapter_key, fence) do
          DB.Txn.q(
            txn,
            "UPDATE harness_processes SET state='exited',resolvedAt=?2 WHERE launchId=?1 AND resolvedAt IS NULL",
            [row.launch_id, System.system_time(:millisecond)]
          )

          1 = DB.Txn.changes(txn)

          release = remove_observed_fence(txn, observed.adapter_key, fence, reason)

          :ok =
            EventLog.lifecycle_in_txn(
              txn,
              event_kind,
              row.adapter_key,
              inspect(event_detail)
            )

          {:settled, row, proof, release}
        end
      end)

    case result do
      {:ok, {:settled, row, proof, release}} ->
        case HarnessProcess.remove_identity(row) do
          :ok ->
            :ok

          {:error, reason} ->
            EventLog.lifecycle(
              db,
              "identity_remove_failed",
              row.adapter_key,
              inspect(%{launch_id: row.launch_id, reason: reason})
            )
        end

        settlement = %{launch_id: row.launch_id, proof: proof}

        {:ok,
         if(reason == :sweep, do: Map.put(settlement, :sweep_release, release), else: settlement)}

      {:ok, other} ->
        other

      {:error, reason} ->
        {:error, {:settlement_persistence_failed, reason}}
    end
  end

  defp guard_row(row, key) do
    cond do
      row.adapter_key != key ->
        {:error, :adapter_key_mismatch}

      not is_nil(row.resolved_at) ->
        :already_resolved

      row.state not in ~w(launching running park_requested kill_failed) ->
        {:error, :state_not_recoverable}

      true ->
        :ok
    end
  end

  # The proof was evaluated against these fields; settlement holds only
  # while they are unchanged at commit.
  @proof_fields ~w(state ssh helper_path identity_path os_pid process_group_id
                   boot_identity identity_token preparation_boot_identity)a

  defp guard_unchanged(observed, current) do
    if Map.take(observed, @proof_fields) == Map.take(current, @proof_fields),
      do: :ok,
      else: {:error, :row_changed_since_observation}
  end

  defp guard_successor(txn, row) do
    case DB.Txn.q(
           txn,
           "SELECT launchId FROM harness_processes WHERE adapterKey=?1 AND launchSequence>?2 LIMIT 1",
           [row.adapter_key, row.launch_sequence]
         ) do
      [] -> :ok
      [_ | _] -> {:error, :successor_exists}
    end
  end

  defp recorded_process_absent?(
         %{os_pid: pid, process_group_id: process_group_id},
         %{pids: pids, pgids: pgids}
       )
       when is_integer(pid) and pid > 0 and is_integer(process_group_id) and process_group_id > 0 do
    not MapSet.member?(pids, pid) and not MapSet.member?(pgids, process_group_id)
  end

  defp recorded_process_absent?(_row, _snapshot), do: :identity_missing

  # Each fence row carries a generation written once at creation, so a
  # removal and reinsertion is a different instance even when every other
  # column is identical. A fence without one cannot prove instance identity.
  defp fence_instance(txn, adapter_key) do
    case DB.Txn.q(txn, "SELECT generation FROM harness_park_fences WHERE adapterKey=?1", [
           adapter_key
         ]) do
      [] -> {:ok, :none}
      [[generation]] when is_binary(generation) and generation != "" -> {:ok, generation}
      [_] -> {:error, :fence_identity_unproved}
    end
  end

  defp guard_fence(txn, adapter_key, observed) do
    with {:ok, current} <- fence_instance(txn, adapter_key) do
      if current == observed, do: :ok, else: {:error, :fence_changed_since_observation}
    end
  end

  defp remove_observed_fence(_txn, _adapter_key, :none, _reason), do: :standing

  defp remove_observed_fence(txn, adapter_key, _generation, reason) do
    # guard_fence already checked the exact fence instance in this transaction.
    HarnessProcess.release_process_fence_in_txn(txn, adapter_key, reason)
  end

  defp proof(row, receipt) do
    with :ok <- receipt_matches(row, receipt) do
      case terminal_record(row) do
        {:ok, %{status: status}} ->
          if is_map(receipt) and receipt.status != status,
            do: {:error, :launcher_exit_mismatch},
            else: {:ok, :terminal_pre_identity}

        _ ->
          other_proof(row, receipt)
      end
    end
  end

  defp receipt_matches(_row, nil), do: :ok

  defp receipt_matches(row, %{launch_id: id, status: status})
       when id == row.launch_id and is_integer(status), do: :ok

  defp receipt_matches(_, _), do: {:error, :launcher_exit_mismatch}

  defp other_proof(row, receipt) do
    cond do
      reboot_since_preparation?(row) ->
        {:ok, :reboot_since_preparation}

      never_started?(row, receipt) ->
        {:ok, :launcher_exited_without_start}

      true ->
        case HarnessProcess.read_proved_identity(row) do
          {:ok, identity} ->
            cond do
              identity.ssh == nil and changed_boot?(identity, identity.boot_identity) ->
                {:ok, :identity_boot_ended}

              HarnessProcess.check_identity(identity) == {:ok, :gone} ->
                {:ok, :process_group_absent}

              true ->
                {:error, :termination_unproved}
            end

          {:error, reason} ->
            {:error, {:termination_unproved, reason}}

          {:pending, reason} ->
            {:error, {:termination_unproved, {:pending, reason}}}
        end
    end
  end

  defp reboot_since_preparation?(%{ssh: nil, preparation_boot_identity: boot} = row)
       when is_binary(boot) and boot != "",
       do: changed_boot?(row, boot)

  defp reboot_since_preparation?(_), do: false

  defp changed_boot?(row, recorded) do
    case HarnessProcess.local_boot_identity(row) do
      {:ok, current} -> current != recorded
      _ -> false
    end
  end

  defp never_started?(%{ssh: nil, os_pid: nil} = row, %{direct_launcher: true, launch_id: id})
       when id == row.launch_id do
    File.lstat(row.identity_path) == {:error, :enoent} and
      File.lstat(row.identity_path <> ".authority") == {:error, :enoent}
  end

  # A launch whose close already failed with no recorded process (kill_failed,
  # no osPid) and whose identity, authority and terminal files are all
  # definitively absent on its own host never produced a process. The exit
  # receipt only exists while the launcher's connection is alive, so the
  # scheduled sweep, which runs long after, relies on this file evidence.
  defp never_started?(%{state: "kill_failed", os_pid: nil} = row, _receipt) do
    Enum.all?(["", ".authority", ".failed"], fn suffix ->
      file_absent?(%{row | identity_path: row.identity_path <> suffix})
    end)
  end

  defp never_started?(_, _), do: false

  defp file_absent?(row) do
    case HarnessProcess.read_identity_file(row, 1_000) do
      {:error, {:identity_unavailable, :enoent}} -> true
      {:error, {:identity_unavailable, 1, message}} -> String.contains?(message, "No such file")
      _ -> false
    end
  end

  def terminal_record(row) do
    case HarnessProcess.read_identity_file(
           %{row | identity_path: row.identity_path <> ".failed"},
           1_000
         ) do
      {:ok, bytes} ->
        case String.split(bytes, "\t") do
          ["tightbeam-launch-failed-v1", launch, step, status] when launch == row.launch_id ->
            with true <- step in ~w(fork session leader boot start_time write writer_lock),
                 true <- String.ends_with?(status, "\n"),
                 {code, "\n"} when code > 0 <- Integer.parse(status) do
              {:ok, %{step: step, status: code}}
            else
              _ -> {:error, :terminal_record_invalid}
            end

          _ ->
            {:error, :terminal_record_invalid}
        end

      {:error, _} = error ->
        error

      {:pending, _} = pending ->
        pending
    end
  end
end
