defmodule Tightbeam.HarnessProcess do
  @identity_authority_version "tightbeam-harness-identity-v2"
  @moduledoc """
  Durable identity and lifecycle for OS harness processes.

  A launch writes its row before opening the process. A small POSIX launcher
  creates a new session, records its leader PID, process-group ID, boot marker,
  and per-launch token, then execs the harness. Parking authorizes that durable
  identity immediately before signalling the minted group. The row owns the
  identity file until the launch resolves to a terminal state.
  """

  alias Tightbeam.{DB, ErrorDiagnostic, EventLog, Id, Keyset}

  require Logger

  @ssh_opts ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5"]
  @command_timeout_ms 5_000
  @cursor_account "tightbeam-cursor"
  @cursor_launcher "/usr/local/libexec/tightbeam-cursor-launcher"
  @old_schema_refusal "The database carries a pre-release harness_processes shape; it is not upgraded by design. Reset the database and restart Tightbeam."
  @rest_collection_states ~w(
    launching running park_requested closed_gracefully killed kill_failed exited
  )
  @rest_collection_filters ~w(host harness state)

  @process_ddl """
  CREATE TABLE IF NOT EXISTS harness_processes (
    launchId        TEXT PRIMARY KEY,
    adapterKey      TEXT NOT NULL,
    harness         TEXT NOT NULL,
    preset          TEXT NOT NULL,
    host             TEXT NOT NULL,
    ssh              TEXT,
    helperPath       TEXT NOT NULL,
    identityPath     TEXT NOT NULL,
    launchSequence   INTEGER NOT NULL,
    osPid            INTEGER,
    processGroupId   INTEGER,
    bootIdentity     TEXT,
    identityToken    TEXT,
    state            TEXT NOT NULL CHECK (state IN
                     ('launching','running','park_requested','closed_gracefully',
                      'killed','kill_failed','exited')),
    createdAt        INTEGER NOT NULL,
    parkRequestedAt  INTEGER,
    killAttemptedAt  INTEGER,
    killSentAt       INTEGER,
    resolvedAt       INTEGER,
    lastError        TEXT
  );
  """

  @ddl """
  #{@process_ddl}
  CREATE TABLE IF NOT EXISTS harness_park_fences (
    adapterKey       TEXT PRIMARY KEY,
    requestedAt      INTEGER NOT NULL
  );
  """

  @route_park_ddl """
  CREATE TABLE IF NOT EXISTS account_route_parks (
    adapterKey TEXT PRIMARY KEY REFERENCES harness_park_fences(adapterKey) ON DELETE CASCADE
  );
  CREATE TABLE IF NOT EXISTS account_writer_launches (
    launchId TEXT PRIMARY KEY REFERENCES harness_processes(launchId) ON DELETE CASCADE
  );
  """

  @type row :: %{
          launch_id: String.t(),
          adapter_key: String.t(),
          harness: String.t(),
          preset: String.t(),
          host: String.t(),
          ssh: String.t() | nil,
          helper_path: String.t() | nil,
          identity_path: String.t(),
          launch_sequence: pos_integer(),
          os_pid: pos_integer() | nil,
          process_group_id: pos_integer() | nil,
          boot_identity: String.t() | nil,
          identity_token: String.t() | nil,
          state: String.t(),
          created_at: integer(),
          park_requested_at: integer() | nil,
          kill_attempted_at: integer() | nil,
          kill_sent_at: integer() | nil,
          resolved_at: integer() | nil,
          preparation_boot_identity: String.t() | nil,
          last_error: String.t() | nil
        }

  @spec ensure_schema(DB.server()) :: :ok | {:error, term()}
  def ensure_schema(db \\ DB), do: ensure_schema_version(db, :current)

  @doc false
  def ensure_historical_schema(db), do: ensure_schema_version(db, :historical)

  defp ensure_schema_version(db, version) do
    case DB.transaction(db, &ensure_schema_in_txn(&1, version)) do
      {:ok, :ok} ->
        :ok

      {:error, %MatchError{term: {:error, "no such column: launchSequence"}}} ->
        raise DB.Error, message: @old_schema_refusal

      {:error, error} ->
        {:error, error}
    end
  end

  def ensure_route_park_schema(db), do: DB.execute(db, @route_park_ddl)

  defp ensure_schema_in_txn(txn, version) do
    ddl =
      if version == :current,
        do:
          @ddl
          |> String.replace(
            "lastError        TEXT",
            "lastError        TEXT,\n    preparationBootIdentity TEXT"
          )
          |> String.replace(
            "requestedAt      INTEGER NOT NULL",
            "requestedAt      INTEGER NOT NULL,\n    generation       TEXT"
          ),
        else: @ddl

    DB.Txn.exec(txn, ddl)
    if version == :current, do: DB.Txn.exec(txn, @route_park_ddl)

    DB.Txn.exec(
      txn,
      "CREATE INDEX IF NOT EXISTS harness_processes_adapter_launch_sequence ON harness_processes (adapterKey, state, launchSequence)"
    )

    :ok
  end

  @doc "Insert the durable launch event and wrap the target command to record its identity."
  @spec prepare_launch(keyword(), DB.server(), tuple()) :: keyword()
  def prepare_launch(opts, db, key), do: prepare_launch(opts, db, key, nil)

  @doc false
  def prepare_launch(opts, db, {harness, preset, host} = key, writer_deadline) do
    launch_id = Id.ulid()
    ssh = Keyword.get(opts, :process_ssh)
    helper_path = Keyword.fetch!(opts, :process_helper)

    stderr_path = Keyword.get(opts, :stderr_path, "/dev/null")

    root =
      Keyword.get(opts, :process_identity_dir) || Keyword.get(opts, :home) ||
        Path.dirname(stderr_path)

    identity_path = Path.join([root, "harness-processes", launch_id <> ".identity"])
    dedicated_cursor? = Keyword.get(opts, :cursor_execution_identity, false)
    writer_lock = Keyword.get(opts, :account_writer_lock)

    preparation_boot =
      if is_nil(ssh) do
        case local_boot_identity(%{helper_path: helper_path}) do
          {:ok, boot} ->
            boot

          {:error, reason} ->
            raise "harness launch preparation failed for #{key_name(key)}: #{inspect(reason)}"
        end
      end

    if is_nil(ssh) do
      File.mkdir_p!(Path.dirname(identity_path))
      if dedicated_cursor?, do: File.chmod!(Path.dirname(identity_path), 0o2770)
    end

    target = Keyword.get(opts, :account_writer_target)

    if is_nil(writer_deadline) and target != nil do
      Tightbeam.AccountWriter.reconcile(db, key_name(key), target, account_writer_home(opts))
    end

    admit = fn txn ->
      if Tightbeam.AccountWriter.replacing?(txn, key_name(key)) or
           (writer_lock && Tightbeam.AccountWriter.reserved?(txn, key_name(key))) do
        :writer_active
      else
        case DB.Txn.q(
               txn,
               """
               SELECT 1 FROM harness_processes
                WHERE adapterKey = ?1
                  AND state IN ('launching','running','park_requested','kill_failed')
                  AND resolvedAt IS NULL
               UNION ALL
               SELECT 1 FROM harness_park_fences
               WHERE adapterKey=?1 OR (adapterKey=?2 AND (?3=1 OR EXISTS (
                 SELECT 1 FROM account_route_parks WHERE adapterKey=?2
               )))
               LIMIT 1
               """,
               [
                 key_name(key),
                 key_name({harness, "shared", host}),
                 if(writer_lock, do: 1, else: 0)
               ]
             ) do
          [] ->
            [[launch_sequence]] =
              DB.Txn.q(
                txn,
                "SELECT COALESCE(MAX(launchSequence), 0) + 1 FROM harness_processes"
              )

            DB.Txn.q(
              txn,
              """
              INSERT INTO harness_processes
                (launchId, adapterKey, harness, preset, host, ssh, helperPath,
                 identityPath, launchSequence, state, createdAt, preparationBootIdentity)
              VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 'launching', ?10, ?11)
              """,
              [
                launch_id,
                key_name(key),
                to_string(harness),
                preset,
                host,
                ssh,
                helper_path,
                identity_path,
                launch_sequence,
                now(),
                preparation_boot
              ]
            )

            if writer_lock do
              DB.Txn.q(txn, "INSERT INTO account_writer_launches VALUES (?1)", [launch_id])
            end

            :ok

          [[1]] ->
            :fenced
        end
      end
    end

    case admit_launch(db, key, opts, admit, writer_deadline) do
      {:ok, :ok} ->
        :ok

      {:ok, :fenced} ->
        raise "adapter park in progress for #{key_name(key)}"

      {:ok, :writer_active} when is_nil(writer_deadline) ->
        raise "credential writer active for #{key_name(key)}"

      {:ok, :writer_active} ->
        throw(:credential_writer_busy)
    end

    opts
    |> Keyword.put(
      :cmd,
      wrap_command(
        {key, dedicated_cursor?},
        Keyword.fetch!(opts, :cmd),
        ssh,
        helper_path,
        identity_path,
        launch_id,
        root,
        Keyword.get(opts, :cursor_rails_sha256),
        writer_lock
      )
    )
    |> Keyword.put(:harness_process_launch_id, launch_id)
    |> Keyword.put(:harness_process_direct_launcher, is_nil(ssh) and not dedicated_cursor?)
    |> Keyword.put(:harness_process_satellite_host, if(is_binary(ssh), do: elem(key, 2)))
  end

  defp admit_launch(db, key, opts, admit, deadline) do
    case DB.transaction(db, admit) do
      {:ok, :writer_active} when is_integer(deadline) ->
        wait_for_writer(db, key, opts, admit, deadline)

      result ->
        result
    end
  end

  defp wait_for_writer(db, key, opts, admit, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      if target = Keyword.get(opts, :account_writer_target) do
        Tightbeam.Harness.Support.bounded_run(
          fn _ ->
            Tightbeam.AccountWriter.reconcile(
              db,
              key_name(key),
              target,
              account_writer_home(opts)
            )
          end,
          [],
          min(remaining, 1_500)
        )
      end

      delay = deadline - System.monotonic_time(:millisecond)

      if delay > 0, do: Process.sleep(min(delay, 100))

      case DB.transaction_until(db, admit, deadline) do
        {:ok, :writer_active} ->
          wait_for_writer(db, key, opts, admit, deadline)

        {:error, %DB.DeadlineExceeded{}} ->
          {:ok, :writer_active}

        result ->
          result
      end
    else
      {:ok, :writer_active}
    end
  end

  defp account_writer_home(opts),
    do: Keyword.get_lazy(opts, :account_writer_home, fn -> Keyword.fetch!(opts, :home) end)

  @doc "Read and persist identity within an explicit finite deadline."
  def capture_identity(db, launch_id, timeout_ms \\ 5_000, conn \\ nil)
      when is_integer(timeout_ms) and timeout_ms >= 0 do
    row = fetch!(db, launch_id)

    case await_identity(row, deadline(timeout_ms), conn) do
      {:ok, pid, pgid, boot, token} ->
        persist_identity(db, row, pid, pgid, boot, token, true)

      {:pending, _reason} = pending ->
        pending

      {:error, {:identity_unavailable, :enoent}} ->
        {:pending, :identity_not_answered}

      {:error, reason} ->
        failure = {:launch_identity_failed, launch_id, reason}

        {:ok, :ok} =
          DB.transaction(db, fn txn ->
            DB.Txn.q(
              txn,
              "UPDATE harness_processes SET state='kill_failed', lastError=?2 WHERE launchId=?1 AND resolvedAt IS NULL",
              [launch_id, inspect(failure)]
            )

            if DB.Txn.changes(txn) == 1 do
              ensure_fence_in_txn(txn, row.adapter_key, now())
            end

            :ok
          end)

        {:error, failure}
    end
  end

  @doc "Settle only the named terminated launch, without signalling or starting a replacement."
  def settle(db, launch_id, adapter_key, requester, receipt \\ nil),
    do: Tightbeam.HarnessProcess.Recovery.settle(db, launch_id, adapter_key, requester, receipt)

  @doc "Atomically establish the durable park fence and return the launch it protects."
  @spec begin_park(DB.server(), tuple()) :: {:ok, row() | :no_launch}
  def begin_park(db, key) do
    DB.transaction(db, &begin_park_in_txn(&1, key))
  end

  @doc false
  @spec begin_park_many(DB.server(), [tuple()]) ::
          {:ok, [{tuple(), row() | :no_launch}]} | {:error, term()}
  def begin_park_many(db, keys) do
    DB.transaction(db, fn txn ->
      Enum.map(keys, fn key -> {key, begin_park_in_txn(txn, key)} end)
    end)
  end

  @doc false
  @spec begin_park_many_until(DB.server(), [tuple()], integer()) ::
          {:ok, [{tuple(), row() | :no_launch}]} | {:error, term()}
  def begin_park_many_until(db, keys, deadline) do
    DB.transaction_until(
      db,
      fn txn ->
        Enum.map(keys, fn key ->
          DB.Txn.ensure_before_deadline(txn)
          {key, begin_park_in_txn(txn, key)}
        end)
      end,
      deadline
    )
  end

  @doc "Establish the park fence as part of a caller-owned incident transaction."
  @spec begin_park_in_txn(DB.Txn.t(), tuple()) :: row() | :no_launch
  def begin_park_in_txn(%DB.Txn{} = txn, key) do
    at = now()
    adapter_key = key_name(key)

    ensure_process_fence_in_txn(txn, key, at)

    case latest_unresolved_in_txn(txn, adapter_key) do
      nil ->
        :no_launch

      row ->
        DB.Txn.q(
          txn,
          """
          UPDATE harness_processes
             SET state = 'park_requested', parkRequestedAt = COALESCE(parkRequestedAt, ?2)
           WHERE launchId = ?1 AND resolvedAt IS NULL
          """,
          [row.launch_id, at]
        )

        %{row | state: "park_requested", park_requested_at: row.park_requested_at || at}
    end
  end

  def begin_route_park_in_txn(%DB.Txn{} = txn, {harness, "shared", host} = key) do
    at = now()
    adapter_key = key_name(key)
    ensure_fence_in_txn(txn, adapter_key, at)
    DB.Txn.q(txn, "INSERT OR IGNORE INTO account_route_parks VALUES (?1)", [adapter_key])
    new_park? = DB.Txn.changes(txn) == 1

    DB.Txn.q(
      txn,
      """
      UPDATE harness_processes SET state='park_requested',parkRequestedAt=COALESCE(parkRequestedAt,?3)
      WHERE harness=?1 AND host=?2 AND state IN ('launching','running') AND resolvedAt IS NULL
      """,
      [to_string(harness), host, at]
    )

    if new_park? or DB.Txn.changes(txn) > 0 do
      DB.Txn.handoff(txn, Tightbeam.AdapterCoordinator, {:park_account_route, harness, host})
    end

    :ok
  end

  def begin_dead_account_park_in_txn(txn, key, account_id, signed_in_at) do
    begin_park_in_txn(txn, key)

    DB.Txn.handoff(
      txn,
      Tightbeam.AdapterCoordinator,
      {:park_dead_account, key, account_id, signed_in_at}
    )
  end

  def route_parked?(db, {harness, _slot, host}) do
    {:ok, rows} =
      DB.query(db, "SELECT 1 FROM account_route_parks WHERE adapterKey=?1", [
        key_name({harness, "shared", host})
      ])

    rows != []
  end

  def route_parked_in_txn?(txn, {harness, _slot, host}) do
    DB.Txn.q(txn, "SELECT 1 FROM account_route_parks WHERE adapterKey=?1", [
      key_name({harness, "shared", host})
    ]) != []
  end

  def unresolved_route_keys(db, harness, host) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT DISTINCT preset FROM harness_processes
        WHERE harness=?1 AND host=?2 AND resolvedAt IS NULL
          AND state IN ('launching','running','park_requested','kill_failed')
        """,
        [to_string(harness), host]
      )

    Enum.map(rows, fn [slot] -> {harness, slot, host} end)
  end

  @doc "True only while an explicit durable park request stands for the key."
  @spec parked?(DB.server(), tuple()) :: boolean()
  def parked?(db, key) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM harness_park_fences WHERE adapterKey = ?1", [
        key_name(key)
      ])

    count > 0
  end

  @doc "Read the explicit durable park fence inside a caller-owned transaction."
  @spec parked_in_txn?(DB.Txn.t(), tuple()) :: boolean()
  def parked_in_txn?(%DB.Txn{} = txn, key) do
    [[count]] =
      DB.Txn.q(txn, "SELECT COUNT(*) FROM harness_park_fences WHERE adapterKey = ?1", [
        key_name(key)
      ])

    count > 0
  end

  def route_unresolved_in_txn?(%DB.Txn{} = txn, harness, host) do
    DB.Txn.q(
      txn,
      """
      SELECT 1 FROM harness_processes
      WHERE harness=?1 AND host=?2 AND resolvedAt IS NULL
        AND state IN ('launching','running','park_requested','kill_failed')
      LIMIT 1
      """,
      [harness, host]
    ) != []
  end

  @doc "True while any unresolved durable launch or park request fences the key."
  @spec fenced?(DB.server(), tuple()) :: boolean()
  def fenced?(db, {harness, _slot, host} = key) do
    {:ok, [[count]]} =
      DB.query(
        db,
        """
        SELECT
          (SELECT COUNT(*) FROM harness_processes
            WHERE adapterKey = ?1
              AND state IN ('launching','running','park_requested','kill_failed')
              AND resolvedAt IS NULL) +
          (SELECT COUNT(*) FROM harness_park_fences WHERE adapterKey = ?1) +
          (SELECT COUNT(*) FROM account_route_parks WHERE adapterKey = ?2)
        """,
        [key_name(key), key_name({harness, "shared", host})]
      )

    count > 0
  end

  @doc "Release the per-key fence after the park has reached a terminal state."
  @spec complete_park(DB.server(), tuple()) :: :ok
  def complete_park(db, key) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        if Tightbeam.AccountWriter.replacing?(txn, key_name(key)),
          do: :ok,
          else: complete_park_in_txn(txn, key)
      end)

    :ok
  end

  @doc "Release the park fence as part of a caller-owned recovery transaction."
  @spec complete_park_in_txn(DB.Txn.t(), tuple()) :: :ok
  def complete_park_in_txn(%DB.Txn{} = txn, key) do
    DB.Txn.q(
      txn,
      """
      DELETE FROM harness_park_fences WHERE adapterKey=?1
        AND NOT EXISTS (SELECT 1 FROM account_route_parks WHERE adapterKey=?1)
      """,
      [key_name(key)]
    )

    if DB.Txn.changes(txn) == 1 do
      Tightbeam.HolderProd.changed_in_txn(txn)
      Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
    end

    :ok
  end

  def complete_proven_park_in_txn(txn, {harness, "shared", host} = key) do
    if not route_parked_in_txn?(txn, key) or
         not route_unresolved_in_txn?(txn, to_string(harness), host) do
      DB.Txn.q(txn, "DELETE FROM account_route_parks WHERE adapterKey=?1", [key_name(key)])
      complete_park_in_txn(txn, key)
    end

    :ok
  end

  def resume_queued_in_txn(txn, harness, host) do
    DB.Txn.q(
      txn,
      """
      SELECT DISTINCT s.sessionKey FROM sessions s JOIN turns t ON t.sessionKey=s.sessionKey
      WHERE s.harness=?1 AND s.host=?2 AND s.state='active' AND t.status='queued'
      """,
      [harness, host]
    )
    |> Enum.each(fn [key] -> DB.Txn.handoff(txn, Tightbeam.LaneManager, {:ensure_lane, key}) end)

    :ok
  end

  def refresh_after_route_settlement_in_txn(txn, row) do
    if route_parked_in_txn?(txn, {row.harness, row.preset, row.host}) do
      DB.Txn.handoff(txn, Tightbeam.HarnessHealth.RecoveryScheduler, :refresh)
    end

    :ok
  end

  @doc "Deliver SIGKILL to a parked process group."
  @spec park(DB.server(), row()) :: :ok | :already_resolved | {:error, term()}
  def park(db, row), do: park(db, row, :process_tree)

  @doc false
  @spec park(DB.server(), row(), :process_tree | :credential_replacement) ::
          :ok | :already_resolved | {:error, term()}
  def park(db, row, cleanup_scope)
      when cleanup_scope in [:process_tree, :credential_replacement] do
    with {:ok, row} <- recover_identity_until(db, row, deadline(identity_wait_ms())) do
      kill(db, row, "killed", cleanup_scope)
    else
      {:error, reason} -> unidentified(db, row, reason)
    end
  end

  @doc false
  @spec record_park_failure(DB.server(), row(), term()) :: :already_resolved | {:error, term()}
  def record_park_failure(db, row, reason), do: kill_failed(db, row, reason)

  @doc false
  @spec settle_park_results(DB.server(), [{tuple(), row() | :no_launch, term()}]) :: :ok
  def settle_park_results(db, results) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        Enum.each(results, fn {key, process_row, result} ->
          settle_park_result_in_txn(txn, key, process_row, result)
        end)

        :ok
      end)

    :ok
  end

  @doc false
  @spec settle_park_results_until(
          DB.server(),
          [{tuple(), row() | :no_launch, term()}],
          integer()
        ) :: :ok | {:error, term()}
  def settle_park_results_until(db, results, deadline) do
    case DB.transaction_until(
           db,
           fn txn ->
             Enum.each(results, fn {key, process_row, result} ->
               DB.Txn.ensure_before_deadline(txn)
               settle_park_result_in_txn(txn, key, process_row, result)
             end)

             :ok
           end,
           deadline
         ) do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp settle_park_result_in_txn(txn, key, _process_row, result)
       when result in [:ok, :already_resolved], do: complete_park_in_txn(txn, key)

  defp settle_park_result_in_txn(txn, key, process_row, failure) do
    if is_map(process_row) do
      DB.Txn.q(
        txn,
        "UPDATE harness_processes SET state = 'kill_failed', lastError = CASE WHEN lastError LIKE '{:launch_identity_failed,%' THEN lastError ELSE ?2 END WHERE launchId = ?1 AND resolvedAt IS NULL",
        [process_row.launch_id, inspect(failure)]
      )
    end

    :ok =
      EventLog.lifecycle_in_txn(
        txn,
        "adapter_shutdown_cleanup_failed",
        key_name(key),
        inspect(%{result: failure})
      )

    :ok
  end

  @doc "Retry failed parks and clear orphan fences while preserving open rate-limit incident fences."
  @spec reconcile_failed_parks(DB.server()) :: {:ok, [String.t()]}
  def reconcile_failed_parks(db) do
    recovered =
      for row <- unresolved(db), row.state == "kill_failed", reduce: [] do
        released ->
          :ok = ensure_process_fence(db, {row.harness, row.preset, row.host})

          case reconcile_boot_row(db, row) do
            result when result in [:ok, :settled] ->
              :ok =
                EventLog.lifecycle(
                  db,
                  "harness_failed_park_reconciled",
                  row.adapter_key,
                  inspect(%{launch_id: row.launch_id})
                )

              if result == :ok do
                :ok = complete_reconciled_park_name(db, row.adapter_key)
              end

              if park_fence_exists?(db, row.adapter_key),
                do: released,
                else: [row.adapter_key | released]

            _other_result ->
              released
          end
      end

    {:ok, Enum.uniq(recovered ++ clear_orphan_fence_names(db))}
  end

  @doc "Reconcile every unresolved launch left by an earlier coordinator."
  @spec reconcile(DB.server()) :: :ok
  def reconcile(db) do
    :ok = clear_orphan_fences(db)

    Enum.each(unresolved(db), fn row ->
      :ok = ensure_process_fence(db, {row.harness, row.preset, row.host})

      if reconcile_boot_row(db, row) == :ok do
        :ok = complete_reconciled_park_name(db, row.adapter_key)
      end
    end)

    :ok
  end

  @doc "Reconcile the latest unresolved launch for one adapter after its BEAM owner goes down."
  @spec reconcile_key(DB.server(), tuple()) :: :ok | :already_resolved | {:error, term()}
  def reconcile_key(db, key), do: reconcile_key(db, key, :process_tree)

  @doc false
  @spec reconcile_key(DB.server(), tuple(), :process_tree | :credential_replacement) ::
          :ok | :already_resolved | {:error, term()}
  def reconcile_key(db, key, cleanup_scope)
      when cleanup_scope in [:process_tree, :credential_replacement] do
    case latest_unresolved(db, key) do
      nil ->
        :ok

      row ->
        :ok = ensure_process_fence(db, key)

        terminal_state = if row.state == "park_requested", do: "closed_gracefully", else: "exited"

        case reconcile_row(db, row, terminal_state, cleanup_scope) do
          :settled -> :ok
          :ok -> complete_park(db, key)
          :already_resolved -> :already_resolved
          {:error, _reason} = error -> error
        end
    end
  end

  @doc "Settle cleanup after the coordinator observes its current adapter instance die."
  @spec settle_proven_dead(DB.server(), tuple()) :: :ok | :already_resolved
  def settle_proven_dead(db, key) do
    :ok = ensure_process_fence(db, key)

    result =
      case latest_unresolved(db, key) do
        nil -> :already_resolved
        row -> settle_proven_dead_row(db, row)
      end

    # :settled released the fence inside the settlement transaction; :ok and
    # :already_resolved leave no unresolved launch behind, so the fence taken
    # above must come back out or every untracked-launch death parks the key
    # forever. Only an error keeps the key fenced.
    if result in [:ok, :already_resolved], do: complete_park(db, key)
    if result == :settled, do: :ok, else: result
  end

  @doc "Operator-facing launch ledger, newest first."
  @spec list(DB.server()) :: [row()]
  def list(db \\ DB) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT launchId, adapterKey, harness, preset, host, ssh, helperPath, identityPath,
               launchSequence, osPid, processGroupId, bootIdentity, identityToken,
               state, createdAt, parkRequestedAt,
               killAttemptedAt, killSentAt, resolvedAt,
               lastError, preparationBootIdentity
          FROM harness_processes ORDER BY launchSequence DESC
        """
      )

    Enum.map(rows, &decode_row/1)
  end

  @doc "Read one bounded REST page using only the public HarnessProcess columns."
  def rest_collection_page(db, filters, boundary, limit)
      when is_map(filters) and is_integer(limit) and limit > 0 do
    {where, params} = rest_collection_filters(filters)

    case DB.transaction(db, fn txn ->
           query = fn sql, query_params -> DB.Txn.q(txn, sql, query_params) end

           page =
             Keyset.page(
               query,
               "SELECT launchId, host, harness, osPid, state, createdAt, resolvedAt FROM harness_processes",
               "harness_processes",
               where,
               params,
               ["createdAt", "launchId"],
               boundary,
               limit,
               fn [launch_id, _host, _harness, _pid, _state, created_at, _resolved_at] ->
                 [created_at, launch_id]
               end
             )

           %{
             rows: Enum.map(page.rows, &rest_collection_row/1),
             has_more_before: page.has_more_before,
             has_more_after: page.has_more_after
           }
         end) do
      {:ok, page} -> page
      {:error, error} -> raise error
    end
  end

  defp rest_collection_filters(filters) do
    unless Enum.all?(Map.keys(filters), &(&1 in @rest_collection_filters)) do
      raise ArgumentError, "unsupported HarnessProcess REST filter"
    end

    {clauses, params} =
      Enum.reduce(@rest_collection_filters, {[], []}, fn field, {clauses, params} ->
        values = Map.get(filters, field, [])

        unless is_list(values) and Enum.all?(values, &is_binary/1) do
          raise ArgumentError, "invalid HarnessProcess REST filter"
        end

        values = values |> Enum.uniq() |> Enum.sort()

        if values == [] do
          {clauses, params}
        else
          if field == "state" and not Enum.all?(values, &(&1 in @rest_collection_states)) do
            raise ArgumentError, "invalid HarnessProcess REST state filter"
          end

          placeholders = Enum.map_join(values, ", ", fn _ -> "?" end)
          {["#{rest_collection_column(field)} IN (#{placeholders})" | clauses], params ++ values}
        end
      end)

    where =
      case Enum.reverse(clauses) do
        [] -> nil
        parts -> Enum.join(parts, " AND ")
      end

    {where, params}
  end

  defp rest_collection_column("host"), do: "host"
  defp rest_collection_column("harness"), do: "harness"
  defp rest_collection_column("state"), do: "state"

  defp rest_collection_row([launch_id, host, harness, pid, state, created_at, resolved_at]) do
    %{
      launch_id: launch_id,
      host: host,
      harness: harness,
      pid: pid,
      state: state,
      created_at: created_at,
      resolved_at: resolved_at
    }
  end

  defp reconcile_boot_row(db, %{os_pid: nil, process_group_id: nil} = row) do
    case Tightbeam.HarnessProcess.Recovery.settle(
           db,
           row.launch_id,
           row.adapter_key,
           "automatic-reconcile",
           nil
         ) do
      {:ok, _settled} ->
        :settled

      :already_resolved ->
        :already_resolved

      {:error, {:termination_unproved, _reason}} ->
        recover_boot_identity_and_reconcile(db, row)

      {:error, :termination_unproved} ->
        recover_boot_identity_and_reconcile(db, row)

      {:error, reason} ->
        boot_uncertain(db, row, reason)
    end
  end

  defp reconcile_boot_row(db, row) do
    case Tightbeam.HarnessProcess.Recovery.settle_process_snapshot_absence(
           db,
           row.launch_id,
           row.adapter_key,
           "automatic-reconcile"
         ) do
      {:ok, _settled} ->
        :settled

      :already_resolved ->
        :already_resolved

      {:error, reason}
      when reason in [:process_snapshot_present, :process_identity_missing] ->
        reconcile_row(db, row)

      {:error, reason} ->
        boot_uncertain(db, row, reason)
    end
  end

  # Old identity files can provide PID and process-group values for an absence
  # census without authorizing a signal. Live or ambiguous groups return to the
  # existing authority-checked reconciliation path.
  defp recover_boot_identity_and_reconcile(db, row) do
    case read_identity(row, command_timeout_ms()) do
      {:ok, pid, process_group_id, boot_identity, identity_token} ->
        :ok =
          persist_identity(
            db,
            row,
            pid,
            process_group_id,
            boot_identity,
            identity_token,
            false
          )

        reconcile_boot_row(db, %{
          row
          | os_pid: pid,
            process_group_id: process_group_id,
            boot_identity: boot_identity,
            identity_token: identity_token
        })

      {:error, _identity_reason} ->
        case recover_identity_until(db, row, deadline(identity_wait_ms())) do
          {:ok, recovered} -> reconcile_boot_row(db, recovered)
          {:error, reason} -> unidentified(db, row, reason)
        end
    end
  end

  defp boot_uncertain(db, row, reason) do
    :ok =
      EventLog.lifecycle(
        db,
        "harness_launch_process_state_uncertain",
        row.adapter_key,
        inspect(%{launch_id: row.launch_id, reason: reason})
      )

    {:ok, recorded?} =
      DB.transaction(db, fn txn ->
        DB.Txn.q(
          txn,
          """
          UPDATE harness_processes
             SET state = 'kill_failed', lastError = COALESCE(lastError, ?2)
           WHERE launchId = ?1 AND resolvedAt IS NULL
          """,
          [row.launch_id, inspect(reason)]
        )

        DB.Txn.changes(txn) == 1
      end)

    if recorded?, do: {:error, {:kill_failed, reason}}, else: :already_resolved
  end

  @doc false
  @spec process_snapshot(row()) :: {:ok, map()} | {:error, term()}
  def process_snapshot(%{ssh: nil}) do
    case bounded_command(
           "ps",
           ["-A", "-o", "pid=", "-o", "pgid=", "-o", "stat="],
           command_timeout_ms()
         ) do
      {output, 0} -> parse_process_snapshot(output)
      {:error, :timeout} -> {:error, :process_snapshot_timeout}
      {output, status} -> {:error, {:process_snapshot_failed, status, one_line(output)}}
    end
  end

  def process_snapshot(%{ssh: destination}) do
    case bounded_command(
           "ssh",
           @ssh_opts ++
             [destination, "ps", "-A", "-o", "pid=", "-o", "pgid=", "-o", "stat="],
           command_timeout_ms()
         ) do
      {output, 0} -> parse_process_snapshot(output)
      {:error, :timeout} -> {:error, :process_snapshot_timeout}
      {output, status} -> {:error, {:process_snapshot_failed, status, one_line(output)}}
    end
  end

  defp parse_process_snapshot(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, %{pids: MapSet.new(), pgids: MapSet.new()}}, fn line,
                                                                               {:ok, snapshot} ->
      case String.split(line) do
        [pid, pgid, stat] ->
          with {pid, ""} when pid > 0 <- Integer.parse(pid),
               {pgid, ""} when pgid >= 0 <- Integer.parse(pgid) do
            if live_process_state?(stat) do
              {:cont,
               {:ok,
                %{
                  pids: MapSet.put(snapshot.pids, pid),
                  pgids: MapSet.put(snapshot.pgids, pgid)
                }}}
            else
              {:cont, {:ok, snapshot}}
            end
          else
            _ -> {:halt, {:error, :process_snapshot_invalid}}
          end

        _ ->
          {:halt, {:error, :process_snapshot_invalid}}
      end
    end)
    |> then(fn
      {:ok, %{pids: pids} = snapshot} ->
        if MapSet.size(pids) > 0, do: {:ok, snapshot}, else: {:error, :process_snapshot_empty}

      error ->
        error
    end)
  end

  defp live_process_state?(stat), do: String.first(stat) not in ["Z", "X", "x"]

  defp reconcile_row(
         db,
         row,
         terminal_state \\ "killed",
         cleanup_scope \\ :process_tree
       )

  # A graceful park close keeps its own terminal state and its park
  # completion; settlement always records the launch as exited. Settle only
  # a launch whose identity cannot be recovered, and keep the identity
  # failure as the recorded reason when settlement also refuses.
  defp reconcile_row(db, row, "closed_gracefully" = terminal_state, cleanup_scope) do
    with {:ok, recovered} <- recover_identity_until(db, row, deadline(identity_wait_ms())) do
      kill(db, recovered, terminal_state, cleanup_scope)
    else
      {:error, identity_failure} ->
        case settle(db, row.launch_id, row.adapter_key, "automatic-reconcile") do
          {:ok, _} -> :settled
          :already_resolved -> :already_resolved
          {:error, _} -> unidentified(db, row, identity_failure)
        end
    end
  end

  defp reconcile_row(db, row, terminal_state, cleanup_scope) do
    case settle(db, row.launch_id, row.adapter_key, "automatic-reconcile") do
      {:ok, _} ->
        :settled

      :already_resolved ->
        :already_resolved

      {:error, _} ->
        with {:ok, recovered} <- recover_identity_until(db, row, deadline(identity_wait_ms())) do
          kill(db, recovered, terminal_state, cleanup_scope)
        else
          {:error, reason} -> unidentified(db, row, reason)
        end
    end
  end

  defp settle_proven_dead_row(db, row), do: reconcile_row(db, row, "exited")

  # The comparison value comes from the SAME code that recorded it: the Rust
  # launcher's boot_identity(), via the helper's `boot-identity` subcommand on
  # the row's own helper_path. Deliberately NOT reimplemented in Elixir —
  # darwin's value includes st_birthtime, which the BEAM cannot read, and any
  # format drift would read live processes as reboot orphans and resolve
  # their fences. A helper that is missing or predates the subcommand answers
  # {:error, _}, and the row keeps its fence — refusal stays the default.
  def local_boot_identity(%{helper_path: helper}) when is_binary(helper) do
    case bounded_command(helper, ["boot-identity"], command_timeout_ms()) do
      {output, 0} ->
        case String.trim(output) do
          "" -> {:error, :boot_identity_empty}
          boot -> {:ok, boot}
        end

      {:error, :timeout} ->
        {:error, :boot_identity_timeout}

      {output, status} ->
        {:error, {:boot_identity_unavailable, status, one_line(output)}}
    end
  end

  def local_boot_identity(_row), do: {:error, :no_helper}

  defp unidentified(db, row, reason), do: kill_failed(db, row, reason)

  defp kill(db, row, terminal_state \\ "killed", cleanup_scope \\ :process_tree) do
    attempted_at = now()

    writer_launch? =
      DB.query(db, "SELECT 1 FROM account_writer_launches WHERE launchId=?1", [row.launch_id]) ==
        {:ok, [[1]]}

    cleanup_scope = if writer_launch?, do: :account_writer, else: cleanup_scope

    {:ok, _} =
      DB.query(
        db,
        """
        UPDATE harness_processes
           SET killAttemptedAt = ?2
         WHERE launchId = ?1 AND resolvedAt IS NULL
        """,
        [row.launch_id, attempted_at]
      )

    case send_sigkill(row, cleanup_scope) do
      :ok ->
        sent_at = now()

        {:ok, _} =
          DB.query(
            db,
            """
            UPDATE harness_processes
               SET killSentAt = ?2
             WHERE launchId = ?1 AND resolvedAt IS NULL
            """,
            [row.launch_id, sent_at]
          )

        if writer_launch? and not group_absent_after_signal?(row, deadline(1_000)) do
          kill_failed(db, row, :writer_process_group_unsettled)
        else
          resolve(db, row, terminal_state)
        end

      {:refused, reason} ->
        kill_failed(db, row, {:signal_refused, reason})

      {:error, reason} ->
        kill_failed(db, row, reason)
    end
  end

  defp group_absent_after_signal?(row, proof_deadline) do
    remaining = proof_deadline - System.monotonic_time(:millisecond)

    cond do
      remaining <= 0 ->
        false

      check_identity(row, false, remaining) == {:ok, :gone} ->
        true

      true ->
        Process.sleep(25)
        group_absent_after_signal?(row, proof_deadline)
    end
  end

  defp send_sigkill(row, cleanup_scope) do
    case run_group_command(row, command_timeout_ms()) do
      {_output, 0} ->
        :ok

      {:error, :timeout} ->
        {:error, :sigkill_delivery_unconfirmed}

      {output, status} ->
        reason = one_line(output)

        if cleanup_scope in [:credential_replacement, :account_writer] and
             reason ==
               "harness session leader #{row.process_group_id} disappeared while process group still has members; group left unsignalled" do
          case run_tracked_group_command(row, command_timeout_ms()) do
            {_output, 0} -> :ok
            # The helper's status 4 means the recorded group no longer has live members.
            {_output, 4} -> {:refused, reason}
            result -> classify_signal_result(result, row)
          end
        else
          classify_signal_result({output, status}, row)
        end
    end
  end

  defp classify_signal_result({:error, :timeout}, _row),
    do: {:error, :sigkill_delivery_unconfirmed}

  defp classify_signal_result({output, status}, row) do
    reason = one_line(output)

    mismatch =
      if is_binary(row.ssh) do
        Tightbeam.Harness.Support.satellite_command_version_mismatch(
          output,
          row.host,
          "harness-group"
        )
      end

    cond do
      mismatch -> {:error, mismatch}
      String.starts_with?(reason, "harness ") -> {:refused, reason}
      true -> {:error, {:sigkill_not_delivered, status, reason}}
    end
  end

  defp recover_identity_until(
         _db,
         %{
           os_pid: pid,
           process_group_id: pgid,
           boot_identity: boot_identity,
           identity_token: identity_token
         } = row,
         _deadline
       )
       when is_integer(pid) and is_integer(pgid) and is_binary(boot_identity) and
              is_binary(identity_token),
       do: {:ok, row}

  defp recover_identity_until(db, row, identity_deadline) do
    case await_identity(row, identity_deadline) do
      {:ok, pid, process_group_id, boot_identity, identity_token} ->
        :ok =
          persist_identity(
            db,
            row,
            pid,
            process_group_id,
            boot_identity,
            identity_token,
            false
          )

        {:ok,
         %{
           row
           | os_pid: pid,
             process_group_id: process_group_id,
             boot_identity: boot_identity,
             identity_token: identity_token
         }}

      {:error, reason} ->
        {:error, reason}

      {:pending, reason} ->
        {:error, {:pending, reason}}
    end
  end

  defp await_identity(row, until, conn \\ nil) do
    remaining = max(until - System.monotonic_time(:millisecond), 0)
    receipt = if conn, do: Tightbeam.Acp.Conn.launch_exit(conn, max(remaining, 1)), else: nil

    case receipt do
      %{launch_id: id, status: status} when id == row.launch_id ->
        {:error,
         {:launcher_exited, status, Tightbeam.HarnessProcess.Recovery.terminal_record(row)}}

      _ ->
        case Tightbeam.HarnessProcess.Recovery.terminal_record(row) do
          {:ok, record} ->
            {:error, {:launcher_failed, record}}

          _ ->
            case read_identity(row, min(command_timeout_ms(), remaining)) do
              {:ok, pid, pgid, boot, token} = identity ->
                case check_identity(
                       %{
                         row
                         | os_pid: pid,
                           process_group_id: pgid,
                           boot_identity: boot,
                           identity_token: token
                       },
                       true
                     ) do
                  {:ok, _} -> identity
                  {:pending, _} = pending -> pending
                  {:error, _} = error -> error
                end

              {:pending, _} = pending ->
                pending

              {:error, reason} ->
                if System.monotonic_time(:millisecond) < until do
                  Process.sleep(min(25, remaining))
                  await_identity(row, until, conn)
                else
                  {:error, reason}
                end
            end
        end
    end
  end

  defp read_identity(row, timeout_ms) do
    case read_identity_file(row, timeout_ms) do
      {:ok, output} ->
        parse_identity(output, row.launch_id)

      {:pending, _} = pending ->
        pending

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_identity(output, expected_launch_id) do
    case if String.ends_with?(output, "\n"),
           do: output |> String.trim() |> String.split("\t"),
           else: [] do
      [pid, process_group_id, boot_identity, launch_id] ->
        validate_identity(pid, process_group_id, boot_identity, launch_id, expected_launch_id)

      [pid, process_group_id, start_seconds, start_microseconds, boot_identity, launch_id] ->
        with {_start_seconds, ""} <- Integer.parse(start_seconds),
             {_start_microseconds, ""} <- Integer.parse(start_microseconds) do
          validate_identity(pid, process_group_id, boot_identity, launch_id, expected_launch_id)
        else
          _ -> {:error, :identity_file_invalid}
        end

      _ ->
        {:error, :identity_file_invalid}
    end
  end

  defp validate_identity(pid, process_group_id, boot_identity, launch_id, expected_launch_id) do
    with {pid, ""} when pid > 0 <- Integer.parse(pid),
         {process_group_id, ""} when process_group_id > 0 <- Integer.parse(process_group_id),
         true <- pid == process_group_id and boot_identity != "",
         true <- launch_id == expected_launch_id do
      {:ok, pid, process_group_id, boot_identity, launch_id}
    else
      _ -> {:error, :identity_file_invalid}
    end
  end

  def read_identity_file(%{ssh: nil, identity_path: path}, _timeout_ms) do
    case File.read(path) do
      {:ok, output} -> {:ok, output}
      {:error, reason} -> {:error, {:identity_unavailable, reason}}
    end
  end

  def read_identity_file(%{ssh: destination, identity_path: path}, timeout_ms) do
    case bounded_command(
           "ssh",
           @ssh_opts ++ [destination, "cat", "--", shell_quote(path)],
           timeout_ms
         ) do
      {output, 0} -> {:ok, output}
      {:error, :timeout} -> {:pending, :identity_read_timeout}
      {output, status} -> {:error, {:identity_unavailable, status, one_line(output)}}
    end
  end

  defp run_group_command(%{ssh: nil, harness: "cursor"} = row, timeout_ms),
    do: run_cursor_group_command(row, timeout_ms)

  defp run_group_command(%{ssh: nil} = row, timeout_ms),
    do: run_local_group_command(row, timeout_ms)

  defp run_group_command(%{ssh: destination} = row, timeout_ms) do
    bounded_command(
      "ssh",
      @ssh_opts ++
        [
          destination,
          shell_quote(row.helper_path),
          "harness-group"
          | group_args(row)
        ],
      timeout_ms
    )
  end

  defp run_tracked_group_command(%{ssh: nil, harness: "cursor"} = row, timeout_ms),
    do: run_cursor_group_command(row, timeout_ms, :tracked_group_only)

  defp run_tracked_group_command(%{ssh: nil} = row, timeout_ms) do
    bounded_command(
      row.helper_path,
      ["harness-group", "--tracked-group-only" | group_args(row)],
      timeout_ms
    )
  end

  defp run_tracked_group_command(%{ssh: destination} = row, timeout_ms) do
    bounded_command(
      "ssh",
      @ssh_opts ++
        [
          destination,
          shell_quote(row.helper_path),
          "harness-group",
          "--tracked-group-only"
          | group_args(row)
        ],
      timeout_ms
    )
  end

  defp run_cursor_group_command(row, timeout_ms) do
    run_cursor_group_command(row, timeout_ms, :process_tree)
  end

  defp run_cursor_group_command(row, timeout_ms, cleanup_scope) do
    group_args =
      case cleanup_scope do
        :process_tree -> group_args(row)
        :tracked_group_only -> ["--tracked-group-only" | group_args(row)]
      end

    bounded_command(
      "/usr/bin/sudo",
      cursor_sudo_args() ++
        [
          @cursor_launcher,
          "cursor-exec",
          "group",
          Tightbeam.Harness.Cursor.execution_base(nil),
          cursor_org_base(row.helper_path),
          operator_uid(),
          operator_home()
        ] ++ group_args,
      timeout_ms
    )
  end

  defp run_local_group_command(row, timeout_ms) do
    bounded_command(
      row.helper_path,
      ["harness-group" | group_args(row)],
      timeout_ms
    )
  end

  defp group_args(row) do
    [
      Integer.to_string(row.process_group_id),
      row.identity_path,
      row.boot_identity,
      row.identity_token,
      @identity_authority_version
    ]
  end

  defp wrap_command(
         {{:cursor, _preset, _host}, true},
         _cmd,
         destination,
         _helper_path,
         _identity_path,
         _launch_id,
         _root,
         _rails_sha256,
         _writer_lock
       )
       when not is_nil(destination) do
    raise ArgumentError, "Cursor execution identity is local-only; SSH hosts are unsupported"
  end

  defp wrap_command(
         {{:cursor, _preset, _host}, true},
         cmd,
         nil,
         helper_path,
         identity_path,
         launch_id,
         _root,
         rails_sha256,
         _writer_lock
       ) do
    [
      "/usr/bin/sudo"
      | cursor_sudo_args() ++
          [
            @cursor_launcher,
            "cursor-exec",
            "launch",
            Tightbeam.Harness.Cursor.execution_base(nil),
            cursor_org_base(helper_path),
            operator_uid(),
            operator_home(),
            rails_sha256,
            "--",
            identity_path,
            launch_id,
            "--"
            | cmd
          ]
    ]
  end

  defp wrap_command(
         _key_and_mode,
         cmd,
         nil,
         helper_path,
         identity_path,
         launch_id,
         _root,
         _rails_sha256,
         writer_lock
       ) do
    [helper_path, "harness-exec", identity_path, launch_id] ++
      writer_lock_args(writer_lock) ++ ["--" | cmd]
  end

  defp wrap_command(
         _key_and_mode,
         ["ssh" | rest],
         destination,
         helper_path,
         identity_path,
         launch_id,
         _root,
         _rails_sha256,
         writer_lock
       ) do
    {prefix, remote} = Enum.split_while(rest, &(&1 != destination))

    case remote do
      [^destination | remote_cmd] ->
        remote_cmd = if List.first(remote_cmd) == "exec", do: tl(remote_cmd), else: remote_cmd

        ["ssh" | prefix] ++
          [
            destination,
            "exec",
            helper_path,
            "harness-exec",
            identity_path,
            launch_id
          ] ++ writer_lock_args(writer_lock && shell_quote(writer_lock)) ++ ["--" | remote_cmd]

      _ ->
        raise ArgumentError, "remote harness command does not contain its SSH destination"
    end
  end

  defp writer_lock_args(nil), do: []
  defp writer_lock_args(path), do: ["--writer-lock", path]

  defp cursor_sudo_args, do: ["-n", "-H", "-u", @cursor_account, "--"]

  defp operator_uid do
    {uid, 0} = System.cmd("/usr/bin/id", ["-u"])
    String.trim(uid)
  end

  defp operator_home, do: System.user_home!()

  defp cursor_org_base(helper_path) do
    helper_path
    |> Path.dirname()
    |> Path.dirname()
  end

  defp bounded_command(executable, args, timeout_ms) do
    case Application.get_env(:tightbeam, :harness_process_command_runner_for_test) do
      runner when is_function(runner, 3) -> runner.(executable, args, timeout_ms)
      nil -> bounded_command_real(executable, args, timeout_ms)
    end
  end

  defp bounded_command_real(executable, args, timeout_ms) do
    # `:spawn_executable` NEVER searches PATH -- it wants a real path and raises
    # `:enoent` for a bare name. Callers pass "ssh", so every remote identity read and
    # every remote `harness-group` failed before it was attempted, and the rescue below
    # dressed it as exit 127 with an Erlang message: it read as the SATELLITE refusing a
    # command that had in fact never left this machine. Resolving here keeps every call
    # site able to name its executable the way an operator would.
    case resolve_executable(executable) do
      {:ok, path} ->
        port =
          Port.open({:spawn_executable, path}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            :hide,
            {:args, args}
          ])

        await_command(port, [], deadline(timeout_ms))

      :error ->
        # Named as OURS, not as the remote's. The old shape blamed the far end.
        {"#{executable} is not on this gateway's PATH", 127}
    end
  rescue
    error -> {Exception.message(error), 127}
  end

  @doc false
  # Test seam. `bounded_command/3` is reachable only behind a real ssh or a real satellite
  # CLI, so the rule it depends on -- that a bare name is resolved rather than handed to a
  # spawner that cannot resolve it -- had no way to be proven. That is why the bug survived:
  # the suite was green with it.
  def resolve_executable_for_test(executable), do: resolve_executable(executable)

  defp resolve_executable(executable) do
    cond do
      # An absolute path the caller already resolved (a satellite's own CLI, say) is used
      # as given -- `find_executable` would reject it if it is not on PATH.
      String.contains?(executable, "/") ->
        if File.exists?(executable), do: {:ok, executable}, else: :error

      path = System.find_executable(executable) ->
        {:ok, path}

      true ->
        :error
    end
  end

  defp await_command(port, output, deadline) do
    remaining_ms = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining_ms == 0 do
      terminate_command_port(port)
      {:error, :timeout}
    else
      receive do
        {^port, {:data, bytes}} ->
          await_command(port, [bytes | output], deadline)

        {^port, {:exit_status, status}} ->
          {output |> Enum.reverse() |> IO.iodata_to_binary(), status}

        {:tightbeam_shutdown_cancel, _coordinator} ->
          terminate_command_port(port)
          # The caller's outer deadline, rather than this command's normal
          # five-second command deadline, caused the cancellation. The park
          # path already treats a command timeout as an unconfirmed signal;
          # the coordinator records the more specific durable budget result.
          {:error, :timeout}
      after
        remaining_ms ->
          terminate_command_port(port)
          {:error, :timeout}
      end
    end
  end

  # A coordinator may need to cancel a park task while this process is waiting
  # on a helper port. Closing the port alone does not reliably reap a shebang
  # wrapper on every supported host, so capture and kill the port child before
  # closing it. The pid is owned by this command and is never a harness identity
  # pid; the durable harness group remains governed by park/3's identity checks.
  defp terminate_command_port(port) do
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} when is_integer(pid) and pid > 1 -> pid
        _ -> nil
      end

    if is_integer(os_pid) do
      [os_pid | command_descendants(os_pid)]
      |> Enum.uniq()
      |> Enum.reverse()
      |> Enum.each(&kill_command_pid/1)
    end

    _ = Port.close(port)
    :ok
  rescue
    _ -> :ok
  end

  # command descendants are reaped before a cancelled command port closes.
  defp command_descendants(root_pid) do
    with ps when is_binary(ps) <- System.find_executable("ps"),
         {output, 0} <- System.cmd(ps, ["-axo", "pid=,ppid="], stderr_to_stdout: true) do
      children_by_parent =
        output
        |> String.split("\n", trim: true)
        |> Enum.reduce(%{}, fn line, children ->
          case Regex.run(~r/^\s*(\d+)\s+(\d+)\s*$/, line, capture: :all_but_first) do
            [pid, ppid] ->
              pid = String.to_integer(pid)
              ppid = String.to_integer(ppid)
              Map.update(children, ppid, [pid], &[pid | &1])

            _ ->
              children
          end
        end)

      descendants_from(root_pid, children_by_parent, MapSet.new())
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  defp descendants_from(pid, children_by_parent, seen) do
    Enum.reduce(Map.get(children_by_parent, pid, []), seen, fn child, seen ->
      if MapSet.member?(seen, child) do
        seen
      else
        descendants_from(child, children_by_parent, MapSet.put(seen, child))
      end
    end)
    |> MapSet.to_list()
  end

  defp kill_command_pid(pid) do
    case System.find_executable("kill") do
      nil ->
        :ok

      kill ->
        _ = System.cmd(kill, ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
    end
  rescue
    _ -> :ok
  end

  defp latest_unresolved(db, key) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT launchId, adapterKey, harness, preset, host, ssh, helperPath, identityPath,
               launchSequence, osPid, processGroupId, bootIdentity, identityToken,
               state, createdAt, parkRequestedAt,
               killAttemptedAt, killSentAt, resolvedAt,
               lastError, preparationBootIdentity
          FROM harness_processes
         WHERE adapterKey = ?1 AND state IN ('launching','running','park_requested','kill_failed')
           AND resolvedAt IS NULL
         ORDER BY launchSequence DESC LIMIT 1
        """,
        [key_name(key)]
      )

    case rows do
      [row] -> decode_row(row)
      [] -> nil
    end
  end

  defp latest_unresolved_in_txn(txn, adapter_key) do
    case DB.Txn.q(
           txn,
           """
           SELECT launchId, adapterKey, harness, preset, host, ssh, helperPath, identityPath,
                  launchSequence, osPid, processGroupId, bootIdentity, identityToken,
                  state, createdAt, parkRequestedAt,
                  killAttemptedAt, killSentAt, resolvedAt,
                  lastError, preparationBootIdentity
             FROM harness_processes
            WHERE adapterKey = ?1 AND state IN ('launching','running','park_requested','kill_failed')
              AND resolvedAt IS NULL
            ORDER BY launchSequence DESC LIMIT 1
           """,
           [adapter_key]
         ) do
      [row] -> decode_row(row)
      [] -> nil
    end
  end

  defp unresolved(db) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT launchId, adapterKey, harness, preset, host, ssh, helperPath, identityPath,
               launchSequence, osPid, processGroupId, bootIdentity, identityToken,
               state, createdAt, parkRequestedAt,
               killAttemptedAt, killSentAt, resolvedAt,
               lastError, preparationBootIdentity
          FROM harness_processes
         WHERE state IN ('launching','running','park_requested','kill_failed')
           AND resolvedAt IS NULL
         ORDER BY launchSequence
        """
      )

    Enum.map(rows, &decode_row/1)
  end

  @doc false
  def fetch_in_txn(txn, launch_id) do
    case DB.Txn.q(
           txn,
           """
           SELECT launchId, adapterKey, harness, preset, host, ssh, helperPath, identityPath,
                  launchSequence, osPid, processGroupId, bootIdentity, identityToken,
                  state, createdAt, parkRequestedAt, killAttemptedAt, killSentAt, resolvedAt,
                  lastError, preparationBootIdentity FROM harness_processes WHERE launchId=?1
           """,
           [launch_id]
         ) do
      [row] -> {:ok, decode_row(row)}
      [] -> {:error, :launch_not_found}
    end
  end

  @doc false
  def read_proved_identity(row) do
    with {:ok, pid, pgid, boot, token} <- read_identity(row, command_timeout_ms()),
         identity = %{
           row
           | os_pid: pid,
             process_group_id: pgid,
             boot_identity: boot,
             identity_token: token
         },
         {:ok, _} <- check_identity(identity, true) do
      {:ok, identity}
    end
  end

  @doc false
  def check_identity(row, recorded_only? \\ false, timeout_ms \\ command_timeout_ms()) do
    args = [
      Integer.to_string(row.process_group_id),
      row.identity_path,
      row.boot_identity,
      row.identity_token
    ]

    args = if recorded_only?, do: args ++ ["recorded"], else: args

    result =
      if row.ssh do
        bounded_command(
          "ssh",
          @ssh_opts ++
            [
              row.ssh,
              shell_quote(row.helper_path),
              "harness-check" | Enum.map(args, &shell_quote/1)
            ],
          timeout_ms
        )
      else
        if row.harness == "cursor" do
          bounded_command(
            "/usr/bin/sudo",
            cursor_sudo_args() ++
              [
                @cursor_launcher,
                "cursor-exec",
                "check",
                Tightbeam.Harness.Cursor.execution_base(nil),
                cursor_org_base(row.helper_path),
                operator_uid(),
                operator_home() | args
              ],
            timeout_ms
          )
        else
          bounded_command(row.helper_path, ["harness-check" | args], timeout_ms)
        end
      end

    case result do
      {_, 0} -> {:ok, :gone}
      {_, 3} -> {:ok, :live}
      {:error, :timeout} -> {:pending, :identity_check_timeout}
      other -> {:error, {:identity_authority_unproved, other}}
    end
  end

  defp fetch!(db, launch_id) do
    {:ok, [row]} =
      DB.query(
        db,
        """
        SELECT launchId, adapterKey, harness, preset, host, ssh, helperPath, identityPath,
               launchSequence, osPid, processGroupId, bootIdentity, identityToken,
               state, createdAt, parkRequestedAt,
               killAttemptedAt, killSentAt, resolvedAt,
               lastError, preparationBootIdentity
          FROM harness_processes WHERE launchId = ?1
        """,
        [launch_id]
      )

    decode_row(row)
  end

  defp ensure_process_fence(db, key) do
    {:ok, :ok} = DB.transaction(db, &ensure_process_fence_in_txn(&1, key, now()))

    :ok
  end

  defp ensure_process_fence_in_txn(txn, {_harness, slot, _host} = key, at) do
    unless String.starts_with?(to_string(slot), "acct_") or route_parked_in_txn?(txn, key) or
             Tightbeam.AccountWriter.replacing?(txn, key_name(key)) or
             dead_shared_account_in_txn?(txn, key) do
      ensure_fence_in_txn(txn, key_name(key), at)
    end

    :ok
  end

  defp dead_shared_account_in_txn?(txn, {harness, "shared", host}) do
    DB.Txn.q(txn, "SELECT 1 FROM sqlite_master WHERE name='account_login_failures'") == [[1]] and
      DB.Txn.q(
        txn,
        """
        SELECT 1 FROM provider_accounts account JOIN account_login_failures failure
          ON failure.accountId=account.id AND failure.signedInAt IS account.signedInAt
        WHERE account.harness=?1 AND account.host=?2 AND account.slot='shared'
          AND account.loginState='needs_sign_in' LIMIT 1
        """,
        [to_string(harness), host]
      ) != []
  end

  defp dead_shared_account_in_txn?(_txn, _key), do: false

  defp ensure_fence_in_txn(txn, adapter_key, at) do
    DB.Txn.q(
      txn,
      "INSERT OR IGNORE INTO harness_park_fences (adapterKey, requestedAt, generation) VALUES (?1, ?2, ?3)",
      [adapter_key, at, Id.ulid()]
    )

    if DB.Txn.changes(txn) == 1, do: Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
    :ok
  end

  defp complete_reconciled_park_name(db, adapter_key) do
    incident_guard = rate_limit_incident_guard(db)

    {:ok, deleted} =
      DB.query(
        db,
        """
        DELETE FROM harness_park_fences
         WHERE adapterKey = ?1
         AND NOT EXISTS (SELECT 1 FROM account_route_parks WHERE adapterKey=?1)
         #{incident_guard}
         RETURNING adapterKey
        """,
        [adapter_key]
      )

    if deleted != [], do: Tightbeam.CoordinatorHoldDecisions.changed()
    :ok
  end

  defp park_fence_exists?(db, adapter_key) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM harness_park_fences WHERE adapterKey = ?1", [
        adapter_key
      ])

    count > 0
  end

  defp clear_orphan_fences(db) do
    _released = clear_orphan_fence_names(db)
    :ok
  end

  defp clear_orphan_fence_names(db) do
    incident_guard = rate_limit_incident_guard(db)

    {:ok, released} =
      DB.query(
        db,
        """
        DELETE FROM harness_park_fences
         WHERE NOT EXISTS (
           SELECT 1 FROM account_route_parks park WHERE park.adapterKey=harness_park_fences.adapterKey
         ) AND NOT EXISTS (
           SELECT 1
             FROM harness_processes
            WHERE harness_processes.adapterKey = harness_park_fences.adapterKey
              AND state IN ('launching','running','park_requested','kill_failed')
              AND resolvedAt IS NULL
         )
         #{incident_guard}
         RETURNING adapterKey
        """
      )

    if released != [], do: Tightbeam.CoordinatorHoldDecisions.changed()
    Enum.map(released, fn [adapter_key] -> adapter_key end)
  end

  defp rate_limit_incident_guard(db) do
    if harness_health_schema?(db) do
      """
      AND NOT EXISTS (
        SELECT 1
          FROM harness_health_incidents
         WHERE state = 'open'
           AND failureClass = 'rate-limit-dead'
           AND harness || ':shared@' || host = harness_park_fences.adapterKey
      )
      """
    else
      ""
    end
  end

  defp harness_health_schema?(db) do
    {:ok, [[count]]} =
      DB.query(
        db,
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='harness_health_incidents'"
      )

    count == 1
  end

  defp resolve(db, row, state) do
    {:ok, resolved?} =
      DB.transaction(db, fn txn ->
        DB.Txn.q(
          txn,
          """
          UPDATE harness_processes
             SET state = ?2, resolvedAt = ?3
           WHERE launchId = ?1 AND resolvedAt IS NULL
          """,
          [row.launch_id, state, now()]
        )

        resolved? = DB.Txn.changes(txn) == 1
        if resolved?, do: refresh_after_route_settlement_in_txn(txn, row)
        resolved?
      end)

    if resolved? do
      case remove_identity(row) do
        :ok ->
          :ok

        {:error, reason} ->
          :ok =
            EventLog.lifecycle(
              db,
              "identity_remove_failed",
              row.adapter_key,
              inspect(%{launch_id: row.launch_id, reason: reason})
            )

          :ok
      end
    else
      :already_resolved
    end
  end

  def remove_identity(%{ssh: nil, identity_path: path}) do
    [path, identity_authority_path(path), path <> ".failed"]
    |> Enum.reduce(:ok, fn candidate, result ->
      case File.rm(candidate) do
        :ok -> result
        {:error, :enoent} -> result
        {:error, reason} -> {:error, {:identity_remove_failed, reason}}
      end
    end)
  end

  def remove_identity(%{ssh: destination, identity_path: path}) do
    case bounded_command(
           "ssh",
           @ssh_opts ++
             [
               destination,
               "rm",
               "-f",
               "--",
               shell_quote(path),
               shell_quote(identity_authority_path(path)),
               shell_quote(path <> ".failed")
             ],
           command_timeout_ms()
         ) do
      {_output, 0} -> :ok
      {:error, :timeout} -> {:error, :identity_remove_timeout}
      {output, status} -> {:error, {:identity_remove_failed, status, one_line(output)}}
    end
  end

  defp kill_failed(db, row, reason) do
    {:ok, recorded?} =
      DB.transaction(db, fn txn ->
        DB.Txn.q(
          txn,
          """
          UPDATE harness_processes
             SET state = 'kill_failed', lastError = COALESCE(lastError, ?2)
           WHERE launchId = ?1 AND resolvedAt IS NULL
          """,
          [row.launch_id, inspect(reason)]
        )

        DB.Txn.changes(txn) == 1
      end)

    if recorded?, do: {:error, {:kill_failed, reason}}, else: :already_resolved
  end

  defp persist_identity(
         db,
         row,
         pid,
         process_group_id,
         boot_identity,
         identity_token,
         running?
       ) do
    state_update =
      if running? do
        ", state = CASE WHEN state = 'launching' THEN 'running' ELSE state END, " <>
          "lastError = CASE WHEN state = 'launching' THEN NULL ELSE lastError END"
      else
        ""
      end

    {:ok, _} =
      DB.query(
        db,
        """
        UPDATE harness_processes
           SET osPid = ?2, processGroupId = ?3, bootIdentity = ?4,
               identityToken = ?5#{state_update}
         WHERE launchId = ?1 AND resolvedAt IS NULL
        """,
        [row.launch_id, pid, process_group_id, boot_identity, identity_token]
      )

    :ok
  end

  def decode_row([
        launch_id,
        adapter_key,
        harness,
        preset,
        host,
        ssh,
        helper_path,
        identity_path,
        launch_sequence,
        os_pid,
        process_group_id,
        boot_identity,
        identity_token,
        state,
        created_at,
        park_requested_at,
        kill_attempted_at,
        kill_sent_at,
        resolved_at,
        last_error,
        preparation_boot_identity
      ]) do
    %{
      launch_id: launch_id,
      adapter_key: adapter_key,
      harness: harness,
      preset: preset,
      host: host,
      ssh: ssh,
      helper_path: helper_path,
      identity_path: identity_path,
      launch_sequence: launch_sequence,
      os_pid: os_pid,
      process_group_id: process_group_id,
      boot_identity: boot_identity,
      identity_token: identity_token,
      state: state,
      created_at: created_at,
      park_requested_at: park_requested_at,
      kill_attempted_at: kill_attempted_at,
      kill_sent_at: kill_sent_at,
      resolved_at: resolved_at,
      last_error: last_error,
      preparation_boot_identity: preparation_boot_identity
    }
  end

  defp key_name({harness, preset, host}), do: "#{harness}:#{preset}@#{host}"

  defp command_timeout_ms,
    do: Application.get_env(:tightbeam, :harness_process_command_timeout_ms, @command_timeout_ms)

  defp identity_wait_ms,
    do: Application.get_env(:tightbeam, :harness_process_identity_wait_ms, @command_timeout_ms)

  defp deadline(timeout_ms), do: System.monotonic_time(:millisecond) + timeout_ms
  defp identity_authority_path(path), do: path <> ".authority"
  defp now, do: System.system_time(:millisecond)
  defp one_line(value), do: value |> String.trim() |> String.replace(~r/\s+/, " ")
  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"
end
