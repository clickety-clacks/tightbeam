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

  alias Tightbeam.{DB, ErrorDiagnostic, EventLog, Id, Keyset, Sandbox}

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

  # Additive ownership evidence. An existing fence without a row here has
  # unknown provenance, so a timer alone cannot release it.
  @fence_owners_ddl """
  CREATE TABLE IF NOT EXISTS harness_park_fence_owners (
    adapterKey TEXT PRIMARY KEY REFERENCES harness_park_fences(adapterKey) ON DELETE CASCADE,
    closePending INTEGER NOT NULL DEFAULT 0 CHECK (closePending IN (0,1))
  );
  """

  @route_park_ddl """
  CREATE TABLE IF NOT EXISTS account_route_parks (
    adapterKey TEXT PRIMARY KEY REFERENCES harness_park_fences(adapterKey) ON DELETE CASCADE
  );
  """

  @doc false
  def ensure_fence_owners_schema(db), do: DB.execute(db, @fence_owners_ddl)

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
    if version == :current, do: DB.Txn.exec(txn, @fence_owners_ddl)

    DB.Txn.exec(
      txn,
      "CREATE INDEX IF NOT EXISTS harness_processes_adapter_launch_sequence ON harness_processes (adapterKey, state, launchSequence)"
    )

    :ok
  end

  @doc false
  def recovery_key({harness, slot, host}) do
    {harness, "recovery:#{slot}:#{Id.uuid4()}", host}
  end

  @doc false
  def prepare_recovery_launch(opts, db, key, route, deadline) do
    opts
    |> Keyword.put(:harness_recovery_route, route)
    |> prepare_launch(db, key, deadline)
  end

  # Recovery owns a separate tracked process, while its writer key still names
  # the held account home. Only a currently running recovery obligation may
  # pass its quota fence; close/park work keeps priority over the probe.
  defp recovery_admitted_in_txn?(txn, {harness, identity, host}, route) when is_map(route) do
    case String.split(identity, ":", parts: 3) do
      ["recovery", slot, _nonce] ->
        if to_string(harness) == route["harness"] and host == route["host"] and
             slot == route["sharedAccount"] do
          checks =
            DB.Txn.q(
              txn,
              """
              SELECT 1 FROM harness_health_recovery_checks check_row
              JOIN harness_health_incidents hold ON hold.id=check_row.holdId
              WHERE check_row.routeKey=?1 AND check_row.outcome='running'
                AND hold.state='open' AND hold.failureClass='rate-limit-dead'
                AND hold.harness=?2 AND hold.host=?3
              LIMIT 1
              """,
              [Tightbeam.HarnessHealth.RecoveryCheck.route_key(route), route["harness"], host]
            )

          checks != [] or
            (Tightbeam.AccountSelectionReads.recovery_storage?(txn) and
               DB.Txn.q(
                 txn,
                 """
                 SELECT 1 FROM account_fence_probe_runs run
                 JOIN provider_accounts account ON account.id=run.accountId
                 WHERE account.id=?1 AND account.harness=?2 AND account.host=?3
                   AND account.slot=?4 AND account.rowVersion=?5
                   AND account.enabled=1 AND account.loginState='signed_in'
                 LIMIT 1
                 """,
                 [route["accountId"], route["harness"], host, slot, route["accountVersion"]]
               ) != [])
        else
          false
        end

      _ ->
        false
    end
  end

  defp recovery_admitted_in_txn?(_txn, _key, _route), do: false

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
    writer_launch? = writer_lock != nil or Keyword.get(opts, :account_writer_shared_home, false)
    writer_key = Tightbeam.AccountWriter.home_key(key)
    shared_key = key_name({harness, "shared", host})
    shared_writer_launch? = writer_launch? and writer_key == shared_key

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

    if is_nil(writer_deadline), do: reconcile_writer(db, key, opts)

    admit = fn txn ->
      recovery? = recovery_admitted_in_txn?(txn, key, opts[:harness_recovery_route])

      recovery_account_key =
        if recovery?,
          do: key_name({harness, opts[:harness_recovery_route]["sharedAccount"], host}),
          else: key_name(key)

      cond do
        opts[:harness_recovery_route] != nil and not recovery? ->
          :fenced

        Tightbeam.AccountWriter.replacing?(txn, writer_key) or
            (writer_launch? and Tightbeam.AccountWriter.reserved?(txn, writer_key)) ->
          :writer_active

        true ->
          case DB.Txn.q(
                 txn,
                 """
                 SELECT 1 FROM harness_processes
                  WHERE adapterKey = ?1
                    AND state IN ('launching','running','park_requested','kill_failed')
                    AND resolvedAt IS NULL
                 UNION ALL
                 SELECT 1 FROM harness_park_fences
                 WHERE (adapterKey=?1 OR (adapterKey=?2 AND ?3=1) OR (?4=1 AND adapterKey=?5))
                   AND (?4=0 OR EXISTS (
                     SELECT 1 FROM harness_park_fence_owners owner
                     WHERE owner.adapterKey=harness_park_fences.adapterKey AND owner.closePending=1
                   ) OR EXISTS (
                     SELECT 1 FROM harness_processes process
                     WHERE process.adapterKey=harness_park_fences.adapterKey
                       AND process.resolvedAt IS NULL
                       AND process.state IN ('park_requested','kill_failed')
                   ))
                 LIMIT 1
                 """,
                 [
                   key_name(key),
                   shared_key,
                   if(shared_writer_launch? or route_parked_in_txn?(txn, key) or recovery?,
                     do: 1,
                     else: 0
                   ),
                   if(recovery?, do: 1, else: 0),
                   recovery_account_key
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

              if writer_launch? do
                Tightbeam.AccountWriter.track_launch(txn, launch_id)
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
        writer_lock,
        Keyword.get(opts, :sandbox_spec)
      )
    )
    |> Keyword.put(:harness_process_launch_id, launch_id)
    |> Keyword.put(:harness_process_direct_launcher, is_nil(ssh) and not dedicated_cursor?)
    |> Keyword.put(:harness_process_satellite_host, if(is_binary(ssh), do: elem(key, 2)))
  end

  @doc false
  def verify_direct_launch(db, opts, harness, expected) do
    with id when is_binary(id) and byte_size(id) > 0 <- opts[:harness_process_launch_id],
         true <- opts[:harness_process_direct_launcher],
         nil <- opts[:process_ssh],
         {:ok, {:ok, row}} <- DB.transaction(db, &fetch_in_txn(&1, id)),
         %{harness: ^harness, ssh: nil, state: "launching", resolved_at: nil} <- row,
         true <- row.helper_path == opts[:process_helper],
         command =
           direct_command(
             row.helper_path,
             row.identity_path,
             id,
             expected,
             opts[:account_writer_lock],
             opts[:sandbox_spec]
           ),
         true <- command == opts[:cmd] do
      {:ok, command}
    else
      _ -> {:error, :unverified_direct_launch}
    end
  end

  @doc false
  def verify_satellite_launch(db, opts, harness, expected, destination) do
    with id when is_binary(id) and byte_size(id) > 0 <- opts[:harness_process_launch_id],
         false <- opts[:harness_process_direct_launcher],
         ^destination <- opts[:process_ssh],
         {:ok, {:ok, row}} <- DB.transaction(db, &fetch_in_txn(&1, id)),
         %{harness: ^harness, ssh: ^destination, state: "launching", resolved_at: nil} <- row,
         true <- row.helper_path == opts[:process_helper],
         command =
           wrap_command(
             :satellite,
             expected,
             destination,
             row.helper_path,
             row.identity_path,
             id,
             nil,
             nil,
             opts[:account_writer_lock],
             opts[:sandbox_spec]
           ),
         true <- command == opts[:cmd] do
      {:ok, command}
    else
      _ -> {:error, :unverified_satellite_launch}
    end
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
      Tightbeam.Harness.Support.bounded_run(
        fn _ -> reconcile_writer(db, key, opts) end,
        [],
        min(remaining, 1_500)
      )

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

  defp reconcile_writer(db, key, opts) do
    if target = Keyword.get(opts, :account_writer_target) do
      slot_home = Keyword.get_lazy(opts, :account_writer_home, fn -> Keyword.fetch!(opts, :home) end)
      Tightbeam.AccountWriter.reconcile(
        db,
        Tightbeam.AccountWriter.home_key(key),
        target,
        slot_home
      )
    end
  end

  @doc "Read and persist identity within an explicit finite deadline."
  def capture_identity(db, launch_id, timeout_ms \\ 5_000, conn \\ nil, runner \\ nil)
      when is_integer(timeout_ms) and timeout_ms >= 0 do
    row = db |> fetch!(launch_id) |> Map.put(:command_runner, runner)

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

  @doc "Establish a fence for a direct park, whose outstanding stop is tracked by the launch."
  @spec begin_park(DB.server(), tuple()) :: {:ok, row() | :no_launch}
  def begin_park(db, key) do
    DB.transaction(db, &begin_park_in_txn(&1, key))
  end

  @doc "Hold admission until the coordinator finishes retiring the adapter, even without a launch."
  @spec begin_close(DB.server(), tuple()) :: {:ok, row() | :no_launch}
  def begin_close(db, key) do
    DB.transaction(db, &begin_close_in_txn(&1, key))
  end

  @doc false
  @spec begin_close_many(DB.server(), [tuple()]) ::
          {:ok, [{tuple(), row() | :no_launch}]} | {:error, term()}
  def begin_close_many(db, keys) do
    DB.transaction(db, fn txn ->
      Enum.map(keys, fn key -> {key, begin_close_in_txn(txn, key)} end)
    end)
  end

  @doc false
  @spec begin_close_many_until(DB.server(), [tuple()], integer()) ::
          {:ok, [{tuple(), row() | :no_launch}]} | {:error, term()}
  def begin_close_many_until(db, keys, deadline) do
    DB.transaction_until(
      db,
      fn txn ->
        Enum.map(keys, fn key ->
          DB.Txn.ensure_before_deadline(txn)
          {key, begin_close_in_txn(txn, key)}
        end)
      end,
      deadline
    )
  end

  @doc "Establish a direct park fence inside a caller-owned transaction."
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

  defp begin_close_in_txn(txn, key) do
    launch = begin_park_in_txn(txn, key)
    adapter_key = key_name(key)
    ensure_fence_in_txn(txn, adapter_key, now())
    claim_close_in_txn(txn, adapter_key)
    launch
  end

  defp claim_close_in_txn(txn, adapter_key) do
    DB.Txn.q(
      txn,
      """
      INSERT INTO harness_park_fence_owners (adapterKey,closePending) VALUES (?1,1)
      ON CONFLICT(adapterKey) DO UPDATE SET closePending=1 WHERE closePending=0
      """,
      [adapter_key]
    )

    DB.Txn.changes(txn) == 1
  end

  @doc """
  Establish only the durable park fence, inside a caller-owned transaction.

  A rate-limit incident holds new turns without stopping the live launch, so
  it claims no launch: any `park_requested` row stays the mark of a park that
  will stop its process (an adapter close or shutdown) and that park's own
  completion releases the fence.
  """
  @spec fence_in_txn(DB.Txn.t(), tuple()) :: :ok
  def fence_in_txn(%DB.Txn{} = txn, key), do: ensure_fence_in_txn(txn, key_name(key), now())

  @doc false
  def release_rate_limit_fence_in_txn(%DB.Txn{} = txn, key),
    do: release_owned_fence_in_txn(txn, key_name(key), :recovery)

  @doc false
  def release_reset_fence_in_txn(%DB.Txn{} = txn, adapter_key, wake_id),
    do: release_owned_fence_in_txn(txn, adapter_key, {:reset, wake_id})

  @doc false
  def release_process_fence_in_txn(txn, adapter_key, reason \\ :process)

  def release_process_fence_in_txn(%DB.Txn{} = txn, adapter_key, :boot) do
    # Only startup can take over a previous coordinator's close. For proved
    # absence this runs inside the exact launch settlement transaction, so a
    # failed fence deletion rolls back the terminal launch and owner together.
    clear_close_in_txn(txn, adapter_key)
    release_owned_fence_in_txn(txn, adapter_key, :process)
  end

  def release_process_fence_in_txn(%DB.Txn{} = txn, adapter_key, reason)
      when reason in [:process, :sweep],
      do: release_owned_fence_in_txn(txn, adapter_key, reason)

  defp release_owned_fence_in_txn(txn, adapter_key, reason) do
    with false <- route_park_marker_in_txn?(txn, adapter_key),
         [[known_owner]] <- releasable_fence(txn, adapter_key, reason),
         {:ok, reset} <- admission_release(txn, adapter_key, reason, known_owner) do
      # The failed-park sweep owns its own post-commit resumes (LaneManager).
      delete_fence_in_txn(txn, adapter_key, reason != :sweep)

      if reset do
        Tightbeam.RateLimitReset.released_in_txn(txn, reset)
        {:timed, queued_shared_lanes_in_txn(txn, adapter_key)}
      else
        :released
      end
    else
      _ -> :standing
    end
  end

  defp releasable_fence(txn, adapter_key, reason) do
    # A running launch is compatible with a quota release. Process
    # settlement still requires that the launch ledger is clear.
    process_guard =
      if reason in [:process, :sweep],
        do: "",
        else: "AND state IN ('park_requested','kill_failed')"

    DB.Txn.q(
      txn,
      """
      SELECT owner.adapterKey IS NOT NULL FROM harness_park_fences f
      LEFT JOIN harness_park_fence_owners owner USING (adapterKey)
      WHERE f.adapterKey=?1 AND COALESCE(owner.closePending,0)=0
        AND NOT EXISTS (
          SELECT 1 FROM harness_processes
          WHERE adapterKey=?1 AND resolvedAt IS NULL #{process_guard}
        )
      """,
      [adapter_key]
    )
  end

  defp admission_release(txn, adapter_key, reason, known_owner) do
    case {open_quota_incident_in_txn(txn, adapter_key), reason, known_owner} do
      {[], reason, _} when reason in [:process, :sweep, :recovery] ->
        {:ok, nil}

      {[[incident_id]], reason, 1} when reason in [:process, :sweep] ->
        fired_reset(txn, incident_id, nil)

      {[[incident_id]], {:reset, wake_id}, 1} ->
        fired_reset(txn, incident_id, wake_id)

      _ ->
        :standing
    end
  end

  defp fired_reset(txn, incident_id, expected_wake_id) do
    case Tightbeam.RateLimitReset.fired_reset_in_txn(txn, incident_id, expected_wake_id) do
      nil -> :standing
      reset -> {:ok, reset}
    end
  end

  # Migration and other ownerless transactions have no post-commit outbox; the
  # lane manager's startup and sweep passes resume what they release. Without a
  # running lane manager the cast goes nowhere and its reconcile resumes them.
  defp resume_route_in_txn(%DB.Txn{outbox: token, outbox_owner: owner} = txn, adapter_key)
       when is_reference(token) and owner == self() do
    DB.Txn.handoff(
      txn,
      Tightbeam.LaneManager,
      Tightbeam.LaneManager.resume_route_message(adapter_key)
    )
  end

  defp resume_route_in_txn(%DB.Txn{}, _adapter_key), do: :ok

  defp queued_route_sql do
    """
    SELECT s.sessionKey FROM sessions s
    JOIN turns t ON t.sessionKey=s.sessionKey
    WHERE s.harness=?1 AND s.host=?2 AND s.state='active' AND t.status='queued'
    GROUP BY s.sessionKey ORDER BY MIN(t.seq)
    """
  end

  defp queued_shared_lanes_in_txn(txn, adapter_key) do
    [harness, host] = String.split(adapter_key, ":shared@", parts: 2)

    DB.Txn.q(txn, queued_route_sql(), [harness, host])
    |> Enum.map(&hd/1)
  end

  defp open_quota_incident_in_txn(txn, adapter_key) do
    if DB.Txn.q(
         txn,
         "SELECT 1 FROM sqlite_master WHERE type='table' AND name='harness_health_incidents'"
       ) == [[1]] do
      DB.Txn.q(
        txn,
        """
        SELECT id FROM harness_health_incidents
        WHERE state='open' AND failureClass='rate-limit-dead'
          AND harness || ':shared@' || host=?1
        """,
        [adapter_key]
      )
    else
      []
    end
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
  defdelegate parked_in_txn?(txn, key), to: Tightbeam.HarnessRouteCustody

  @doc false
  def begin_account_route_park_in_txn(txn, harness, host) do
    begin_route_park_in_txn(txn, {Tightbeam.Harness.parse!(harness).id(), "shared", host})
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

  def route_parked?(db, key) do
    {harness, _slot, host} = key

    DB.query(db, "SELECT 1 FROM sqlite_schema WHERE name='account_route_parks'") == {:ok, [[1]]} and
      DB.query(
        db,
        "SELECT 1 FROM account_route_parks WHERE adapterKey=?1",
        [key_name({harness, "shared", host})]
      ) == {:ok, [[1]]}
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

  defdelegate route_parked_in_txn?(txn, key), to: Tightbeam.HarnessRouteCustody

  defp route_park_marker_in_txn?(txn, adapter_key),
    do: Tightbeam.HarnessRouteCustody.route_park_marker_in_txn?(txn, adapter_key)

  @doc "True while any unresolved durable launch or park request fences the key."
  @spec fenced?(DB.server(), tuple()) :: boolean()
  def fenced?(db, key) do
    {:ok, [[count]]} =
      DB.query(
        db,
        """
        SELECT
          (SELECT COUNT(*) FROM harness_processes
            WHERE adapterKey = ?1
              AND state IN ('launching','running','park_requested','kill_failed')
              AND resolvedAt IS NULL) +
          (SELECT COUNT(*) FROM harness_park_fences WHERE adapterKey = ?1)
        """,
        [key_name(key)]
      )

    count > 0 or route_parked?(db, key)
  end

  @doc "Explicitly lift the fence for an authorized operator repair."
  @spec complete_park(DB.server(), tuple()) :: :ok
  def complete_park(db, key) do
    {:ok, :ok} =
      DB.transaction(db, &delete_fence_in_txn(&1, key_name(key), true, "operator_repair"))

    :ok
  end

  # With a rate-limit incident still open, a lifted fence can only be that
  # incident's reset (or an operator's repair): its hold is lifted.
  defp delete_fence_in_txn(txn, adapter_key, resume? \\ true, lift_reason \\ "reset_passed") do
    DB.Txn.q(txn, "DELETE FROM harness_park_fences WHERE adapterKey = ?1", [adapter_key])

    if DB.Txn.changes(txn) == 1 do
      Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
      Tightbeam.RowReactions.CapacityEvents.fence_lifted_in_txn(txn, adapter_key, lift_reason)

      # Every lift of a shared route's park, whatever released it, resumes the
      # sessions it held at the paced rate; none waits for the lane manager's
      # next consistency pass, which would start them all at once. The lane
      # manager reads the route's queued sessions after commit.
      if resume? and String.contains?(adapter_key, ":shared@"),
        do: resume_route_in_txn(txn, adapter_key)
    end

    :ok
  end

  def complete_proven_park_in_txn(txn, {harness, "shared", host} = key) do
    adapter_key = key_name(key)

    ready? =
      if route_park_marker_in_txn?(txn, adapter_key) do
        Tightbeam.HarnessRouteCustody.route_settled_in_txn?(txn, harness, host)
      else
        DB.Txn.q(txn, """
        SELECT 1 FROM harness_park_fence_owners WHERE adapterKey=?1 AND closePending=1
        """, [adapter_key]) == []
      end

    if ready?, do: delete_fence_in_txn(txn, adapter_key)
    :ok
  end

  def resume_queued_in_txn(txn, harness, host) do
    resume_route_in_txn(txn, "#{harness}:shared@#{host}")
    :ok
  end

  @doc false
  # Active sessions on a shared route with queued work, oldest waiting first.
  def queued_route_sessions(db, adapter_key) do
    [harness, host] = String.split(adapter_key, ":shared@", parts: 2)

    with {:ok, rows} <- DB.query(db, queued_route_sql(), [harness, host]),
         do: {:ok, Enum.map(rows, &hd/1)}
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

  @doc false
  def finish_close(db, key, process_row, result) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        finish_close_in_txn(txn, key_name(key), process_row, result)
      end)

    :ok
  end

  defp finish_close_in_txn(txn, adapter_key, process_row, result) do
    # A failed launch-backed close leaves kill_failed in the launch ledger.
    # With no launch, there is no such evidence and failure keeps the owner.
    if result in [:ok, :already_resolved] or is_map(process_row) do
      clear_close_in_txn(txn, adapter_key)

      if result in [:ok, :already_resolved] do
        release_process_fence_in_txn(txn, adapter_key)
      end
    end

    :ok
  end

  defp clear_close_in_txn(txn, adapter_key) do
    DB.Txn.q(
      txn,
      "UPDATE harness_park_fence_owners SET closePending=0 WHERE adapterKey=?1",
      [adapter_key]
    )
  end

  defp settle_park_result_in_txn(txn, key, process_row, result)
       when result in [:ok, :already_resolved],
       do: finish_close_in_txn(txn, key_name(key), process_row, result)

  defp settle_park_result_in_txn(txn, key, process_row, failure) do
    if is_map(process_row) do
      DB.Txn.q(
        txn,
        "UPDATE harness_processes SET state = 'kill_failed', lastError = CASE WHEN lastError LIKE '{:launch_identity_failed,%' THEN lastError ELSE ?2 END WHERE launchId = ?1 AND resolvedAt IS NULL",
        [process_row.launch_id, inspect(failure)]
      )
    end

    :ok = finish_close_in_txn(txn, key_name(key), process_row, failure)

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
  @spec reconcile_failed_parks(DB.server()) :: {:ok, [String.t() | {:timed, [String.t()]}]}
  def reconcile_failed_parks(db) do
    recovered =
      for row <- unresolved(db), row.state == "kill_failed", reduce: [] do
        released ->
          :ok = ensure_process_fence(db, {row.harness, row.preset, row.host})

          case reconcile_boot_row(db, row, :sweep) do
            result when result == :ok or elem(result, 0) == :settled ->
              :ok =
                EventLog.lifecycle(
                  db,
                  "harness_failed_park_reconciled",
                  row.adapter_key,
                  inspect(%{launch_id: row.launch_id})
                )

              release =
                case result do
                  {:settled, release} ->
                    release

                  :ok ->
                    {:ok, release} =
                      DB.transaction(
                        db,
                        &release_process_fence_in_txn(&1, row.adapter_key, :sweep)
                      )

                    release
                end

              record_sweep_release(release, row.adapter_key, released)

            _other_result ->
              released
          end
      end

    {:ok, Enum.uniq(recovered ++ clear_orphan_fence_names(db, :sweep))}
  end

  defp record_sweep_release(:standing, _key, releases), do: releases
  defp record_sweep_release(:released, key, releases), do: [key | releases]
  defp record_sweep_release({:timed, _} = release, _key, releases), do: [release | releases]

  @doc "Reconcile every unresolved launch left by an earlier coordinator."
  @spec reconcile(DB.server()) :: :ok
  def reconcile(db) do
    # A former coordinator's no-launch close cannot continue through boot.
    # Launch-backed cleanup below takes over ownership until termination proof.
    {:ok, _} =
      DB.query(
        db,
        """
        UPDATE harness_park_fence_owners AS owner SET closePending=0
        WHERE closePending=1 AND NOT EXISTS (
          SELECT 1 FROM harness_processes
          WHERE adapterKey=owner.adapterKey AND resolvedAt IS NULL
        )
        """
      )

    Enum.each(unresolved(db), fn row ->
      hold_cleanup_fence(db, row.adapter_key)

      case reconcile_boot_row(db, row, :boot) do
        :settled ->
          :ok

        result ->
          case DB.transaction(db, &finish_close_in_txn(&1, row.adapter_key, row, result)) do
            {:ok, :ok} -> :ok
            {:error, reason} -> Logger.error("boot park settlement failed: #{inspect(reason)}")
          end
      end
    end)

    :ok = clear_orphan_fences(db)
  end

  @doc "Reconcile the latest unresolved launch for one adapter after its BEAM owner goes down."
  @spec reconcile_key(DB.server(), tuple()) :: :ok | :already_resolved | {:error, term()}
  def reconcile_key(db, key), do: reconcile_key(db, key, :process_tree)

  @doc false
  @spec reconcile_key(DB.server(), tuple(), :process_tree | :credential_replacement, function() | nil) ::
          :ok | :already_resolved | {:error, term()}
  def reconcile_key(db, key, cleanup_scope, runner \\ nil)
      when cleanup_scope in [:process_tree, :credential_replacement] do
    case latest_unresolved(db, key) do
      nil ->
        :ok

      row ->
        with_cleanup_fence(db, row.adapter_key, row, fn ->
          terminal_state =
            if row.state == "park_requested", do: "closed_gracefully", else: "exited"

          reconcile_row(db, Map.put(row, :command_runner, runner), terminal_state, cleanup_scope)
        end)
    end
  end

  @doc "Settle cleanup after the coordinator observes its current adapter instance die."
  @spec settle_proven_dead(DB.server(), tuple(), function() | nil) :: :ok | :already_resolved | {:error, term()}
  def settle_proven_dead(db, key, runner \\ nil) do
    row = latest_unresolved(db, key)

    with_cleanup_fence(db, key_name(key), row, fn ->
      if row do
        reconcile_row(db, Map.put(row, :command_runner, runner), "exited")
      else
        :already_resolved
      end
    end)
  end

  defp hold_cleanup_fence(db, adapter_key) do
    {:ok, claimed?} =
      DB.transaction(db, fn txn ->
        ensure_fence_in_txn(txn, adapter_key, now())
        claim_close_in_txn(txn, adapter_key)
      end)

    claimed?
  end

  defp with_cleanup_fence(db, adapter_key, row, cleanup) do
    claimed? = hold_cleanup_fence(db, adapter_key)
    result = cleanup.()
    result = if result == :settled, do: :ok, else: result

    # Cleanup invoked inside a close leaves the outer close's owner in place
    # until the coordinator retires its adapter.
    if claimed? do
      {:ok, :ok} =
        DB.transaction(db, &finish_close_in_txn(&1, adapter_key, row, result))
    end

    result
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

    case DB.read_transaction(db, fn txn ->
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
      {:error, error} -> DB.raise_read_error!(error)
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

  defp reconcile_boot_row(db, %{os_pid: nil, process_group_id: nil} = row, reason) do
    case settle_for_reconcile(db, row, reason) do
      {:ok, settled} ->
        reconcile_settlement(settled)

      :already_resolved ->
        :already_resolved

      {:error, {:termination_unproved, _reason}} ->
        recover_boot_identity_and_reconcile(db, row, reason)

      {:error, :termination_unproved} ->
        recover_boot_identity_and_reconcile(db, row, reason)

      {:error, reason} ->
        boot_uncertain(db, row, reason)
    end
  end

  defp reconcile_boot_row(db, row, reason) do
    case Tightbeam.HarnessProcess.Recovery.settle_process_snapshot_absence(
           db,
           row.launch_id,
           row.adapter_key,
           "automatic-reconcile",
           reason
         ) do
      {:ok, settled} ->
        reconcile_settlement(settled)

      :already_resolved ->
        :already_resolved

      {:error, error}
      when error in [:process_snapshot_present, :process_identity_missing] ->
        reconcile_row(db, row, "killed", :process_tree, reason)

      {:error, reason} ->
        boot_uncertain(db, row, reason)
    end
  end

  # Old identity files can provide PID and process-group values for an absence
  # census without authorizing a signal. Live or ambiguous groups return to the
  # existing authority-checked reconciliation path.
  defp recover_boot_identity_and_reconcile(db, row, reason) do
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

        reconcile_boot_row(
          db,
          %{
            row
            | os_pid: pid,
              process_group_id: process_group_id,
              boot_identity: boot_identity,
              identity_token: identity_token
          },
          reason
        )

      {:error, identity_reason} ->
        # An identity file not yet written is the ordinary boot shape.
        unless identity_not_yet_written?(identity_reason) do
          log_cause("boot identity first read", :error, identity_reason)
        end

        recover_boot_identity_until(db, row, reason)

      # A read that timed out is no more an identity than one that failed;
      # both wait out the identity window before the row is left unidentified.
      {:pending, _identity_read} ->
        recover_boot_identity_until(db, row, reason)
    end
  end

  defp recover_boot_identity_until(db, row, reason) do
    case recover_identity_until(db, row, deadline(identity_wait_ms())) do
      {:ok, recovered} -> reconcile_boot_row(db, recovered, reason)
      {:error, reason} -> unidentified(db, row, reason)
    end
  end

  # The same absence test HarnessProcess.Recovery uses: locally enoent, and
  # over ssh a status-1 read whose message names the missing file.
  defp identity_not_yet_written?({:identity_unavailable, :enoent}), do: true

  defp identity_not_yet_written?({:identity_unavailable, 1, message}) when is_binary(message),
    do: String.contains?(message, "No such file")

  defp identity_not_yet_written?(_reason), do: false

  defp termination_unproved?(:termination_unproved), do: true
  defp termination_unproved?({:termination_unproved, _reason}), do: true
  defp termination_unproved?(_reason), do: false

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
  def process_snapshot(%{ssh: nil} = row) do
    case run_command(
           row,
           "ps",
           ["-A", "-o", "pid=", "-o", "pgid=", "-o", "stat="],
           command_timeout_ms()
         ) do
      {output, 0} -> parse_process_snapshot(output)
      {:error, :timeout} -> {:error, :process_snapshot_timeout}
      {output, status} -> {:error, {:process_snapshot_failed, status, one_line(output)}}
    end
  end

  def process_snapshot(%{ssh: destination} = row) do
    case run_command(
           row,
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

  defp reconcile_row(db, row, terminal_state, cleanup_scope \\ :process_tree, reason \\ :process)

  # A graceful park close keeps its own terminal state and its park
  # completion; settlement always records the launch as exited. Settle only
  # a launch whose identity cannot be recovered, and keep the identity
  # failure as the recorded reason when settlement also refuses.
  defp reconcile_row(db, row, "closed_gracefully" = terminal_state, cleanup_scope, reason) do
    with {:ok, recovered} <- recover_identity_until(db, row, deadline(identity_wait_ms())) do
      kill(db, recovered, terminal_state, cleanup_scope)
    else
      {:error, identity_failure} ->
        case settle_for_reconcile(db, row, reason) do
          {:ok, settled} ->
            reconcile_settlement(settled)

          :already_resolved ->
            :already_resolved

          {:error, settle_reason} ->
            log_cause("reconcile settlement after identity failure", :error, settle_reason)
            unidentified(db, row, identity_failure)
        end
    end
  end

  defp reconcile_row(db, row, terminal_state, cleanup_scope, reason) do
    case settle_for_reconcile(db, row, reason) do
      {:ok, settled} ->
        reconcile_settlement(settled)

      :already_resolved ->
        :already_resolved

      {:error, settle_reason} ->
        # An unproved termination is the expected refusal for a live process,
        # which the kill below then handles.
        unless termination_unproved?(settle_reason) do
          log_cause("reconcile settlement", :error, settle_reason)
        end

        with {:ok, recovered} <- recover_identity_until(db, row, deadline(identity_wait_ms())) do
          kill(db, recovered, terminal_state, cleanup_scope)
        else
          {:error, reason} -> unidentified(db, row, reason)
        end
    end
  end

  defp settle_for_reconcile(db, row, reason) do
    Tightbeam.HarnessProcess.Recovery.settle(
      db,
      row.launch_id,
      row.adapter_key,
      "automatic-reconcile",
      nil,
      reason
    )
  end

  defp reconcile_settlement(%{sweep_release: release}), do: {:settled, release}
  defp reconcile_settlement(_settled), do: :settled

  # The comparison value comes from the SAME code that recorded it: the Rust
  # launcher's boot_identity(), via the helper's `boot-identity` subcommand on
  # the row's own helper_path. Deliberately NOT reimplemented in Elixir —
  # darwin's value includes st_birthtime, which the BEAM cannot read, and any
  # format drift would read live processes as reboot orphans and resolve
  # their fences. A helper that is missing or predates the subcommand answers
  # {:error, _}, and the row keeps its fence — refusal stays the default.
  def local_boot_identity(%{helper_path: helper} = row) when is_binary(helper) do
    case run_command(row, helper, ["boot-identity"], command_timeout_ms()) do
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

  defp kill(db, row, terminal_state, cleanup_scope) do
    attempted_at = now()

    writer_launch? = Tightbeam.AccountWriter.managed_launch?(db, row.launch_id)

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
    case signal_output(run_group_command(row, command_timeout_ms())) do
      {_output, 0} ->
        :ok

      {:error, :timeout} ->
        {:error, :sigkill_delivery_unconfirmed}

      {output, status} ->
        reason = one_line(output)

        if cleanup_scope in [:credential_replacement, :account_writer] and
             reason ==
               "harness session leader #{row.process_group_id} disappeared while process group still has members; group left unsignalled" do
          case signal_output(run_tracked_group_command(row, command_timeout_ms())) do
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

  # The helper writes these controlled warnings to stderr before its terminal
  # result. Local and SSH runners combine the streams, so log the warnings
  # separately and leave the existing result classification intact.
  defp signal_output({output, status}) when is_binary(output) do
    {warnings, result} =
      output
      |> String.split("\n")
      |> Enum.split_with(
        &Regex.match?(
          ~r/\Aprocess identity: invalid stat (parent PID|process group|start time) \((Empty|InvalidDigit|PosOverflow|NegOverflow)\)\z/,
          &1
        )
      )

    Enum.each(warnings, fn warning -> Logger.warning(warning) end)
    {Enum.join(result, "\n"), status}
  end

  defp signal_output(result), do: result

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

  def read_identity_file(%{ssh: destination, identity_path: path} = row, timeout_ms) do
    case run_command(
           row,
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
    run_command(
      row,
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
    run_command(
      row,
      row.helper_path,
      ["harness-group", "--tracked-group-only" | group_args(row)],
      timeout_ms
    )
  end

  defp run_tracked_group_command(%{ssh: destination} = row, timeout_ms) do
    run_command(
      row,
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

    run_command(
      row,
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
    run_command(
      row,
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
         _writer_lock,
         _sandbox_spec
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
         _writer_lock,
         sandbox_spec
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
            launch_id
          ] ++
          if(sandbox_spec, do: ["--sandbox", sandbox_spec], else: []) ++ ["--" | cmd]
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
         writer_lock,
         sandbox_spec
       ) do
    direct_command(helper_path, identity_path, launch_id, cmd, writer_lock, sandbox_spec)
  end

  # `ssh` is the bare name, or the absolute path Pi resolves it to.
  defp wrap_command(
         _key_and_mode,
         [ssh | rest],
         destination,
         helper_path,
         identity_path,
         launch_id,
         _root,
         _rails_sha256,
         writer_lock,
         sandbox_spec
       ) do
    {prefix, remote} = Enum.split_while(rest, &(&1 != destination))

    case remote do
      [^destination | remote_cmd] ->
        remote_cmd = if List.first(remote_cmd) == "exec", do: tl(remote_cmd), else: remote_cmd
        remote_cmd = Sandbox.wrap_command(remote_cmd, helper_path, sandbox_spec, &shell_quote/1)

        [ssh | prefix] ++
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

  defp direct_command(helper_path, identity_path, launch_id, cmd, writer_lock, sandbox_spec) do
    [helper_path, "harness-exec", identity_path, launch_id] ++
      writer_lock_args(writer_lock) ++
      ["--" | Sandbox.wrap_command(cmd, helper_path, sandbox_spec)]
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

  defp run_command(row, executable, args, timeout_ms) do
    runner = Map.get(row, :command_runner) || (&bounded_command/3)
    runner.(executable, args, timeout_ms)
  end

  defp bounded_command(executable, args, timeout_ms) do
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
      command_deadline_passed(port, output)
    else
      receive do
        {^port, {:data, bytes}} ->
          await_command(port, [bytes | output], deadline)

        {^port, {:exit_status, status}} ->
          {output |> Enum.reverse() |> IO.iodata_to_binary(), status}

        {:tightbeam_shutdown_cancel, _coordinator} ->
          terminate_command_port(port)
          _ = drain_command_port(port, output)
          # The caller's outer deadline, rather than this command's normal
          # five-second command deadline, caused the cancellation. The park
          # path already treats a command timeout as an unconfirmed signal;
          # the coordinator records the more specific durable budget result.
          {:error, :timeout}
      after
        remaining_ms ->
          command_deadline_passed(port, output)
      end
    end
  end

  # The port belongs to the calling process, which at boot is the adapter
  # coordinator. Output the command produced around its deadline (a remote
  # `cat` reporting a missing identity file, say) is already in that process's
  # mailbox, and closing the port does not remove it; left there it reaches the
  # coordinator's handle_info/2 as an unknown message. Take it here.
  #
  # Whether the command finished is decided before the kill is sent. A command
  # that finished by then keeps its own result. An exit that arrives after the
  # kill is the kill's own doing (status 137), not an answer, so everything
  # after it is taken and discarded and the command timed out.
  defp command_deadline_passed(port, output) do
    pids = command_port_pids(port)

    case drain_command_port(port, output) do
      {:exited, output, status} ->
        {output, status}

      :stopped ->
        stop_command_port(port, pids)
        _ = drain_command_port(port, [])
        {:error, :timeout}
    end
  end

  defp drain_command_port(port, output) do
    receive do
      {^port, {:data, bytes}} ->
        drain_command_port(port, [bytes | output])

      {^port, {:exit_status, status}} ->
        drain_command_port_messages(port)
        {:exited, output |> Enum.reverse() |> IO.iodata_to_binary(), status}
    after
      0 -> :stopped
    end
  end

  defp drain_command_port_messages(port) do
    receive do
      {^port, _message} -> drain_command_port_messages(port)
    after
      0 -> :ok
    end
  end

  # A coordinator may need to cancel a park task while this process is waiting
  # on a helper port. Closing the port alone does not reliably reap a shebang
  # wrapper on every supported host, so capture and kill the port child before
  # closing it. The pid is owned by this command and is never a harness identity
  # pid; the durable harness group remains governed by park/3's identity checks.
  defp terminate_command_port(port), do: stop_command_port(port, command_port_pids(port))

  defp command_port_pids(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} when is_integer(pid) and pid > 1 ->
        [pid | command_descendants(pid)]
        |> Enum.uniq()
        |> Enum.reverse()

      _ ->
        []
    end
  end

  defp stop_command_port(port, pids) do
    Enum.each(pids, &kill_command_pid/1)
    _ = Port.close(port)
    :ok
  rescue
    error ->
      log_cause("command port cleanup", :error, error)
      :ok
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
    error ->
      log_cause("command descendant census", :error, error)
      []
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
    error ->
      log_cause("command process kill", :error, error)
      :ok
  end

  # A class summary only: no process IDs, paths, identity records or output.
  # Code-defined reason atoms are named directly.
  defp log_cause(operation, kind, reason) do
    Logger.warning("harness process #{operation} failed (#{cause_summary(kind, reason)})")
  end

  defp cause_summary(kind, reason) when is_atom(reason) and not is_nil(reason),
    do: "#{kind} #{reason}"

  # The posix code or remote exit status, never the remote output.
  defp cause_summary(kind, {:identity_unavailable, posix}) when is_atom(posix),
    do: "#{kind} identity_unavailable #{posix}"

  defp cause_summary(kind, {:identity_unavailable, status, _output}) when is_integer(status),
    do: "#{kind} identity_unavailable status #{status}"

  defp cause_summary(kind, {tag, _detail}) when is_atom(tag) and not is_nil(tag),
    do: "#{kind} #{tag}"

  defp cause_summary(kind, reason), do: ErrorDiagnostic.log_summary(kind, reason)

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
        run_command(
          row,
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
          run_command(
            row,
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
          run_command(row, row.helper_path, ["harness-check" | args], timeout_ms)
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
             Tightbeam.AccountWriter.replacing?(txn, Tightbeam.AccountWriter.home_key(key)) or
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

    if DB.Txn.changes(txn) == 1 do
      DB.Txn.q(txn, "INSERT INTO harness_park_fence_owners (adapterKey) VALUES (?1)", [
        adapter_key
      ])

      Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
    end

    :ok
  end

  defp clear_orphan_fences(db) do
    _released = clear_orphan_fence_names(db, :process)
    :ok
  end

  defp clear_orphan_fence_names(db, reason) do
    {:ok, released} =
      DB.transaction(db, fn txn ->
        rows =
          DB.Txn.q(txn, """
          SELECT f.adapterKey FROM harness_park_fences f
          LEFT JOIN harness_park_fence_owners owner USING (adapterKey)
          WHERE COALESCE(owner.closePending,0)=0 AND NOT EXISTS (
            SELECT 1 FROM harness_processes
            WHERE adapterKey=f.adapterKey AND resolvedAt IS NULL
          )
          """)

        Enum.reduce(rows, [], fn [adapter_key], released ->
          release = release_owned_fence_in_txn(txn, adapter_key, reason)
          record_sweep_release(release, adapter_key, released)
        end)
      end)

    released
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

  def remove_identity(%{ssh: destination, identity_path: path} = row) do
    case run_command(
           row,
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
