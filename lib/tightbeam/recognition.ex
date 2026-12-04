defmodule Tightbeam.Recognition do
  @moduledoc false
  use GenServer
  require Logger
  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.Recognition.{Failure, Kinds}

  defmodule Pending do
    @moduledoc false
    defstruct [:id, :result, :transitions, :payload, stored_data?: false]
  end

  # Row format 1 stores a callback as an Erlang external term, valid for the
  # exact module build that wrote it. An incompatible upgrade is flagged, never
  # guessed at. Row format 2 stores data: a follow-up kind, the version of its
  # facts, a stable source id and the facts as JSON. Installed code looks up the
  # kind's handler (see `Tightbeam.Recognition.Kind`), so any later build that
  # knows the kind can replay it.
  #
  # This is the format-1 definition, kept as it was first created. The data
  # format migration below relaxes only its version check.
  @ddl """
  CREATE TABLE pending_recognition (
    id TEXT PRIMARY KEY,
    version INTEGER NOT NULL CHECK(version = 1),
    payload BLOB NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    nextAt INTEGER NOT NULL,
    flagged INTEGER NOT NULL DEFAULT 0 CHECK(flagged IN (0,1))
  )
  """
  @wait_ddl """
  CREATE TABLE pending_recognition_waits (
    recognitionId TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    scope TEXT NOT NULL,
    FOREIGN KEY (recognitionId) REFERENCES pending_recognition(id) ON DELETE CASCADE
  )
  """
  # Frozen target of the pending-recognition data-format migration.
  @format_2_ddl """
  CREATE TABLE pending_recognition (
    id TEXT PRIMARY KEY,
    version INTEGER NOT NULL CHECK(version IN (1,2)),
    payload BLOB NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    nextAt INTEGER NOT NULL,
    flagged INTEGER NOT NULL DEFAULT 0 CHECK(flagged IN (0,1))
  )
  """
  @wait_index "CREATE INDEX pending_recognition_waits_fact ON pending_recognition_waits(kind,scope)"
  # The last failed attempt of a pending row: when it failed, which attempt it
  # was, the row's kind and an opaque reference to its source, and the class and code of the
  # failure (see `Tightbeam.Recognition.Failure`). It goes with its row.
  @failure_ddl """
  CREATE TABLE pending_recognition_failures (
    recognitionId TEXT PRIMARY KEY,
    attempt INTEGER NOT NULL,
    kind TEXT,
    sourceRef TEXT,
    errorClass TEXT NOT NULL,
    errorCode TEXT,
    failedAt INTEGER NOT NULL,
    FOREIGN KEY (recognitionId) REFERENCES pending_recognition(id) ON DELETE CASCADE
  )
  """
  # A row whose kind this build does not know waits this long between checks.
  @unknown_kind_recheck_ms 60 * 60_000
  @max_attempts 5

  def ensure_sqlite_schema(conn) do
    :ok = Exqlite.Sqlite3.execute(conn, @format_2_ddl)
    :ok = Exqlite.Sqlite3.execute(conn, @wait_ddl)
    :ok = Exqlite.Sqlite3.execute(conn, @wait_index)
    Exqlite.Sqlite3.execute(conn, @failure_ddl)
  end

  @doc false
  def in_memory_owner?(db) do
    owner =
      case db do
        %DB.Migration{server: server} -> server
        server -> server
      end

    # The owner stamps its reader list at initialization. An empty list means
    # its private in-memory table was already created with the connection.
    :persistent_term.get({DB, GenServer.whereis(owner)}) == []
  end

  def ensure_schema(db) do
    in_memory? = in_memory_owner?(db)

    case DB.transaction(db, fn txn ->
           id = "0.1.9/pending-recognition-v1"

           case Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
                  id
                ]) do
             [[1]] ->
               :ok

             [] ->
               unless in_memory?, do: Txn.exec(txn, @ddl)

               Txn.q(
                 txn,
                 "INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal) VALUES(?1,?2,0,'release_upgrade','process:tightbeam')",
                 [id, now()]
               )

               :ok
           end

           wait_id = "0.1.15/pending-recognition-fact-wait-v1"

           case Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
                  wait_id
                ]) do
             [[1]] ->
               :ok

             [] ->
               unless in_memory? do
                 Txn.exec(txn, @wait_ddl)
                 Txn.exec(txn, @wait_index)
               end

               Txn.q(
                 txn,
                 "INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal) VALUES(?1,?2,0,'release_upgrade','process:tightbeam')",
                 [wait_id, now()]
               )
           end

           :ok
         end) do
      {:ok, :ok} ->
        Enum.each(Tightbeam.Schema.recognition_data_format_upgrades(), fn step ->
          :ok = apply(__MODULE__, step.transformation, [db, in_memory?, step])
        end)

      {:error, error} ->
        raise error
    end
  end

  # Row format 2 needs the version check relaxed. Relaxing a CHECK leaves every
  # stored row valid, so the stored definition is rewritten in place rather than
  # the table rebuilt; the waits table and its cascade are untouched. The only
  # accepted predecessor on disk is the exact format-1 text above. An in-memory
  # owner, which creates the current definition with its connection, may also
  # be unmarked with the current definition, or have neither table after a
  # fixture replaced its bootstrap tables; then both are created. The rewrite and its
  # marker commit together or not at all.
  @doc false
  def apply_data_format_upgrade(db, in_memory?, %{predecessor: predecessor, target: marker}) do
    current = String.trim_trailing(@format_2_ddl)

    case DB.migration_transaction(
           db,
           :pending_recognition_data_format,
           [],
           ["PRAGMA writable_schema = OFF"],
           fn txn ->
             case Txn.q(
                    txn,
                    "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1",
                    [marker]
                  ) do
               [[1]] ->
                 :ok

               [] ->
                 case data_format_predecessor!(txn, in_memory?) do
                   :format_2 ->
                     :ok

                   :uninstalled ->
                     Txn.exec(txn, @format_2_ddl)
                     Txn.exec(txn, @wait_ddl)
                     Txn.exec(txn, @wait_index)

                   ^predecessor ->
                     [[version]] = Txn.q(txn, "PRAGMA schema_version")
                     :ok = Txn.exec(txn, "PRAGMA writable_schema = ON")

                     Txn.q(
                       txn,
                       "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='pending_recognition'",
                       [current]
                     )

                     1 = Txn.changes(txn)
                     :ok = Txn.exec(txn, "PRAGMA schema_version = #{version + 1}")
                     :ok = Txn.exec(txn, "PRAGMA writable_schema = RESET")
                 end

                 Txn.q(
                   txn,
                   "INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal) VALUES(?1,?2,0,'release_upgrade','process:tightbeam')",
                   [marker, now()]
                 )

                 :ok
             end
           end
         ) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  # The failure record is a new companion table. Nothing else changes, so the
  # step only creates it. The table and its marker commit together.
  @doc false
  def apply_failure_record_upgrade(db, in_memory?, %{target: marker}) do
    case DB.migration_transaction(db, :pending_recognition_failures, [], [], fn txn ->
           case failure_record_state!(txn, in_memory?, marker) do
             :applied ->
               :ok

             :missing ->
               Txn.exec(txn, @failure_ddl)
               mark_upgrade(txn, marker)

             # A private in-memory database created the table with its
             # connection, so only the marker is owed.
             :unmarked ->
               mark_upgrade(txn, marker)
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  @doc """
  Whether the failure record is in place (`:applied`) or still owed: no table
  and no marker (`:missing`), or, in a private in-memory database, the table its
  connection created without the marker (`:unmarked`). Any other table without
  its marker, a marker without its table, or a table of another shape is
  refused. The upgrade plan and boot both read the state here.
  """
  def failure_record_state!(txn, in_memory?, marker) do
    marked? =
      Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [marker]) ==
        [[1]]

    present =
      Txn.q(txn, "SELECT sql FROM sqlite_master WHERE name='pending_recognition_failures'")

    current = String.trim_trailing(@failure_ddl)

    case {marked?, present} do
      {true, [[^current]]} ->
        :applied

      {false, [[^current]]} when in_memory? ->
        :unmarked

      {false, []} ->
        :missing

      {marked?, rows} ->
        raise Tightbeam.Schema.ShapeError,
          message:
            "incompatible pending_recognition_failures: marked=#{marked?} definition=#{inspect(rows)}"
    end
  end

  defp mark_upgrade(txn, marker) do
    Txn.q(
      txn,
      "INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal) VALUES(?1,?2,0,'release_upgrade','process:tightbeam')",
      [marker, now()]
    )

    :ok
  end

  @doc false
  def data_format_predecessor!(txn, in_memory?) do
    format_1 = String.trim_trailing(@ddl)
    current = String.trim_trailing(@format_2_ddl)

    case Txn.q(
           txn,
           "SELECT sql FROM sqlite_master WHERE type='table' AND name='pending_recognition'"
         ) do
      [[^format_1]] ->
        :format_1

      [[^current]] when in_memory? ->
        :format_2

      [] when in_memory? ->
        case Txn.q(txn, "SELECT name FROM sqlite_master WHERE name='pending_recognition_waits'") do
          [] ->
            :uninstalled

          rows ->
            raise Tightbeam.Schema.ShapeError,
              message:
                "incompatible pending_recognition predecessor: waits without table #{inspect(rows)}"
        end

      rows ->
        raise Tightbeam.Schema.ShapeError,
          message: "incompatible pending_recognition predecessor: #{inspect(rows)}"
    end
  end

  def start_link(owner, ready \\ true), do: GenServer.start_link(__MODULE__, {owner, ready})

  def activate(%DB.Migration{server: db}), do: activate(db)

  def activate(db) do
    GenServer.cast(worker(db), :activate)
    :ok
  end

  defp worker(db), do: :persistent_term.get({__MODULE__, GenServer.whereis(db)}, nil)

  @doc false
  def nudge_in_txn(txn) do
    if pid = :persistent_term.get({__MODULE__, self()}, nil),
      do: Txn.handoff(txn, pid, :reschedule)

    :ok
  end

  defp due_in_txn(txn, due_at) do
    if pid = :persistent_term.get({__MODULE__, self()}, nil),
      do: Txn.handoff(txn, pid, {:due, due_at})

    :ok
  end

  @doc false
  # A domain reconciliation may make a previously flagged work pointer
  # eligible again. Keep its attempts and failure record; only a caller that
  # owns the exact registered kind may make that one pointer due again.
  def rearm_flagged_in_txn(txn, id, kind) when is_binary(id) and is_binary(kind) do
    case Txn.q(txn, "SELECT version,payload,flagged FROM pending_recognition WHERE id=?1", [id]) do
      [[2, payload, 1]] ->
        case JSON.decode(payload) do
          {:ok, %{"kind" => ^kind}} ->
            Txn.q(
              txn,
              "UPDATE pending_recognition SET flagged=0,nextAt=?2 WHERE id=?1 AND flagged=1",
              [id, now()]
            )

            if Txn.changes(txn) == 1, do: nudge_in_txn(txn)

          _ ->
            :ok
        end

      _ ->
        :ok
    end

    :ok
  end

  @doc false
  def fulfill_fact_in_txn(txn, kind, scope) when is_binary(kind) and is_binary(scope) do
    Txn.q(
      txn,
      "UPDATE pending_recognition SET nextAt=?3 WHERE id IN (SELECT recognitionId FROM pending_recognition_waits WHERE kind=?1 AND scope=?2)",
      [kind, scope, now()]
    )

    changed = Txn.changes(txn)
    Txn.q(txn, "DELETE FROM pending_recognition_waits WHERE kind=?1 AND scope=?2", [kind, scope])
    if changed > 0, do: nudge_in_txn(txn)
    :ok
  end

  def record(txn, kind, owed, transitions, opts) when is_atom(kind) do
    module = Kinds.writable!(kind)

    # The caller receives the value; the kind may also read what else is owed.
    result =
      case owed do
        %Tightbeam.Recognition.Owed{value: value} -> value
        result -> result
      end

    case describe(module, owed, transitions) do
      :none ->
        result

      {:owe, source, facts} ->
        record_data(txn, module, module.version(), source, facts, result, opts)

      {:owe, source, facts, version} when is_integer(version) and version > 0 ->
        if version > module.version(),
          do: raise(ArgumentError, "#{module.kind()} cannot write version #{version}")

        record_data(txn, module, version, source, facts, result, opts)
    end
  end

  def record(txn, callback, result, transitions, opts) do
    module = callback |> :erlang.fun_info(:module) |> elem(1)

    payload =
      :erlang.term_to_binary(
        {module, module.module_info(:md5), callback, result, transitions,
         Keyword.get(opts, :retry_deliveries, false)}
      )

    {id, inserted?} = insert_in_txn(txn, 1, payload, opts)

    # A closure never runs over a data row already pending under the same id:
    # that row and any wait stay with the worker. A pending closure row under
    # the same id keeps its existing behaviour.
    stored_data? =
      not inserted? and
        Txn.q(txn, "SELECT version FROM pending_recognition WHERE id=?1", [id]) == [[2]]

    %Pending{id: id, result: result, transitions: transitions, stored_data?: stored_data?}
  end

  # A follow-up that could not be built when its change committed is still
  # owed, and fails at replay with its cause. It is written at the kind's
  # newest version, so a build that predates this one keeps it instead of
  # carrying out nothing.
  defp describe(_module, %Tightbeam.Recognition.Owed{unbuildable: %{} = cause}, _transitions),
    do: {:owe, "unbuildable", %{"unbuildable" => %{"class" => cause.class, "code" => cause.code}}}

  # Only a converted site's commit is kept when its facts cannot be stored:
  # its closure accepted the command. A writer that names a kind directly
  # refuses the commit, as the data format has always done.
  defp describe(module, %Tightbeam.Recognition.Owed{} = owed, transitions) do
    module.describe(owed, transitions)
  rescue
    error ->
      describe(module, %Tightbeam.Recognition.Owed{unbuildable: Failure.describe(error)}, [])
  end

  defp describe(module, result, transitions), do: module.describe(result, transitions)

  defp record_data(txn, module, version, source, facts, result, opts)
       when is_binary(source) and is_map(facts) do
    payload =
      JSON.encode!(%{
        "kind" => module.kind(),
        "kindVersion" => version,
        "source" => source,
        "facts" => facts
      })

    # Store only what replay will read back identically.
    unless JSON.decode!(payload)["facts"] == facts,
      do: raise(ArgumentError, "#{module.kind()} facts are not plain JSON data")

    {id, inserted?} = insert_in_txn(txn, 2, payload, opts)

    # An explicit id that is already pending keeps its stored row, whatever
    # its format or parking state; the worker owns it. Only a row this
    # commit inserted is replayed inline.
    if inserted?,
      do: %Pending{id: id, result: result, transitions: [], payload: payload},
      else: %Pending{id: id, result: result, transitions: []}
  end

  defp insert_in_txn(txn, version, payload, opts) do
    id = Keyword.get_lazy(opts, :id, &Tightbeam.Id.uuid4/0)

    next_at =
      Keyword.get_lazy(opts, :next_at, fn ->
        now() +
          case txn.deadline do
            :infinity -> DB.call_timeout()
            deadline -> max(0, deadline - System.monotonic_time(:millisecond))
          end
      end)

    Txn.q(
      txn,
      "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES(?1,?2,?3,?4) ON CONFLICT(id) DO NOTHING",
      [id, version, {:blob, payload}, next_at]
    )

    inserted? = Txn.changes(txn) == 1

    # The writer tells the worker when the new row first falls due, at commit.
    # A caller that dies before its inline attempt then still gets its retry,
    # and arming that timer needs no database read.
    if Keyword.has_key?(opts, :id), do: nudge_in_txn(txn), else: due_in_txn(txn, next_at)
    {id, inserted?}
  end

  @doc """
  The prepare step and follow-up a commit runs. A caller that names a data kind
  with `data_kind:` also passes the closure it has always stored. The kind is
  stored when follow-up data rows are enabled (`TIGHTBEAM_FOLLOW_UP_DATA_ROWS`);
  otherwise the prepare step, the closure and the remaining options are used
  exactly as before. An unknown kind name is refused before anything commits.

  A closure that carries transitions in its result, or builds them after the
  commit, also passes `data_transitions: fn txn, result -> {value, transitions}
  end`. When the kind is stored, that function runs inside the commit, right
  after the prepare step: its transitions are recorded ahead of the ones the
  commit recorded, the order the closure gives them, and the caller receives
  `value`, as the closure returned it.
  """
  @spec follow_up(function(), function() | module(), keyword()) ::
          {function(), function() | module(), keyword()}
  def follow_up(prepare, after_commit, opts) do
    {name, opts} = Keyword.pop(opts, :data_kind)
    {data_transitions, opts} = Keyword.pop(opts, :data_transitions)

    cond do
      is_nil(name) and is_nil(data_transitions) ->
        {prepare, after_commit, opts}

      not is_binary(name) ->
        raise ArgumentError, "data_transitions: needs a data_kind:"

      Kinds.fetch(name) == :error ->
        raise ArgumentError, "#{inspect(name)} is not a registered follow-up kind"

      not data_rows?() ->
        {prepare, after_commit, opts}

      # A converted site's result is marked, so recording keeps its command
      # accepted even if its facts cannot be stored (see describe/3).
      is_nil(data_transitions) ->
        {:ok, kind} = Kinds.fetch(name)
        {fn txn -> %Tightbeam.Recognition.Owed{value: prepare.(txn)} end, kind, opts}

      is_function(data_transitions, 2) ->
        {:ok, kind} = Kinds.fetch(name)

        fallback = Keyword.get(opts, :fallback, &Function.identity/1)

        recording = fn txn ->
          result = prepare.(txn)

          try do
            case data_transitions.(txn, result) do
              {value, transitions} ->
                DB.record_row_commits_ahead(txn, transitions)
                %Tightbeam.Recognition.Owed{value: value}

              # The condition facts the follow-up recognizes travel to the
              # kind's describe/2 beside the caller's value.
              {value, transitions, fact_ids} when is_list(fact_ids) ->
                DB.record_row_commits_ahead(txn, transitions)
                %Tightbeam.Recognition.Owed{value: value, fact_ids: fact_ids}
            end
          rescue
            error -> unbuildable(result, fallback, error)
          catch
            kind, reason -> unbuildable(result, fallback, {kind, reason})
          end
        end

        {recording, kind, opts}
    end
  end

  # The closure built these transitions after the commit, so a failure to
  # build them failed only the follow-up: the change stayed committed and the
  # owed work failed at replay. Keep both: the caller gets what the closure's
  # fallback gives, and the row owes a follow-up that fails with this cause.
  defp unbuildable(result, fallback, failure),
    do: %Tightbeam.Recognition.Owed{
      value: fallback.(result),
      unbuildable: Failure.describe(failure)
    }

  # Read where it is used, as the feature-flag register describes; the register
  # owns the setting's name, default and parsing.
  defp data_rows?, do: Application.get_env(:tightbeam, :follow_up_data_rows, false) == true

  @doc false
  def inline_result(db, {:ok, %Pending{} = pending}, callback, opts, deadline),
    do: inline(db, pending, callback, opts, deadline)

  def inline_result(_db, result, _callback, _opts, _deadline), do: result

  # A duplicate explicit id: the stored row is authoritative and untouched.
  def inline(_db, %Pending{payload: nil} = pending, kind, _opts, _deadline) when is_atom(kind),
    do: {:ok, pending.result}

  def inline(db, %Pending{payload: payload} = pending, kind, _opts, deadline)
      when is_atom(kind) and is_binary(payload) do
    case settle(db, pending.id, payload, deadline, :inline) do
      {:ok, :settled} ->
        {:ok, pending.result}

      # Inline, the caller completes the deliveries itself, at tuple position
      # 1 of its value, exactly as it does for the closure.
      {:ok, {:inline_deliveries, deliveries}} ->
        {:ok, with_deliveries(pending.result, deliveries)}

      other ->
        if pid = worker(db), do: GenServer.cast(pid, :reschedule)

        Logger.error(
          "post-commit recognition failed; returning committed result; " <>
            "id=#{Failure.reference(pending.id)} #{outcome_fields(other)}"
        )

        {:ok, pending.result}
    end
  end

  def inline(_db, %Pending{stored_data?: true} = pending, _callback, opts, _deadline),
    do: {:ok, Keyword.get(opts, :fallback, &Function.identity/1).(pending.result)}

  def inline(db, pending, callback, opts, deadline) do
    case invoke(db, pending, callback, true, deadline) do
      {:ok, result} ->
        if is_function(callback, 1) or is_function(callback, 3), do: finish(db, pending.id)
        {:ok, result}

      {:error, error} ->
        if pid = worker(db), do: GenServer.cast(pid, :reschedule)

        Logger.error(
          "post-commit recognition failed; returning committed result; " <>
            "id=#{Failure.reference(pending.id)} #{failure_fields(error)}"
        )

        # No failure bookkeeping is needed here: the primary commit already
        # contains the retry row, including a bounded first retry time.
        {:ok, Keyword.get(opts, :fallback, &Function.identity/1).(pending.result)}
    end
  end

  defp invoke(db, pending, callback, clear \\ true, deadline \\ nil)

  defp invoke(db, pending, callback, clear, deadline) when is_function(callback, 2) do
    safely(fn ->
      transaction = fn txn ->
        [[1]] = Txn.q(txn, "SELECT 1 FROM pending_recognition WHERE id=?1", [pending.id])
        Enum.each(pending.transitions, &DB.record_row_commit(txn, &1))
        effect_txn = notice_transaction(txn, pending.id, not clear)

        result =
          recognized_result!(call_callback!(callback, effect_txn, pending.result), pending.result)

        # Clear the durable intent atomically with recognition's changes.
        if clear do
          Txn.q(txn, "DELETE FROM pending_recognition_waits WHERE recognitionId=?1", [pending.id])
          Txn.q(txn, "DELETE FROM pending_recognition WHERE id=?1", [pending.id])
        end

        result
      end

      if deadline,
        do: DB.transaction_until(db, transaction, deadline),
        else: DB.transaction(db, transaction)
    end)
  end

  defp invoke(_db, pending, callback, _clear, _deadline) when is_function(callback, 1),
    do: safely(fn -> {:ok, recognized_result!(callback.(pending.result), pending.result)} end)

  defp invoke(db, pending, callback, _clear, _deadline) when is_function(callback, 3),
    do:
      safely(fn ->
        {:ok, recognized_result!(callback.(db, pending.id, pending.result), pending.result)}
      end)

  defp call_callback!(callback, txn, result) do
    callback.(txn, result)
  catch
    kind, reason when kind in [:throw, :exit] ->
      Failure.raise!("callback-#{kind}", "recognition callback #{kind}", reason)
  end

  defp recognized_result!({:error, reason} = error, original) when error != original,
    do: Failure.raise!("returned-error", "recognition returned an error", reason)

  defp recognized_result!(result, _original), do: result

  defp safely(fun) do
    fun.()
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # Replay one data row: look up the installed handler for its kind and, in one
  # transaction, carry out the work and settle the row. The inline attempt and
  # every retry run this same path from the stored bytes.
  defp with_deliveries(result, deliveries) when is_tuple(result) and tuple_size(result) >= 2,
    do: put_elem(result, 1, deliveries)

  defp settle(db, id, payload, deadline \\ nil, mode \\ :retry) do
    case safely(fn -> resolve!(payload) end) do
      {:ok, module, version, facts} ->
        if Kinds.outside_transaction?(module) do
          run_outside(db, id, module, version, facts)
        else
          case replay_in_transaction(db, id, module, version, facts, deadline, mode) do
            {:ok, {:deliver, deliveries}} -> deliver_then_finish(db, id, module, deliveries)
            outcome -> outcome
          end
        end

      {:unknown, _kind, _version, _source} = unknown ->
        {:ok, unknown}

      {:error, _} = error ->
        error
    end
  end

  defp replay_in_transaction(db, id, module, version, facts, deadline, mode) do
    safely(fn ->
      transaction = fn txn ->
        [[1]] = Txn.q(txn, "SELECT 1 FROM pending_recognition WHERE id=?1", [id])

        effect_txn =
          notice_transaction(txn, id, module == Tightbeam.Recognition.ConditionFactRecognition)

        settle_in_txn(txn, id, replay!(module, effect_txn, version, facts), mode)
      end

      if deadline,
        do: DB.transaction_until(db, transaction, deadline),
        else: DB.transaction(db, transaction)
    end)
  end

  # A condition-delivery retry can commit notices and leave the work pointer
  # owed. The next committed evaluation is a fresh unkeyed occurrence.
  defp notice_transaction(txn, id, per_attempt?) do
    attempt = if per_attempt?, do: Tightbeam.Id.uuid4()
    %{txn | notice_occurrence: {id, attempt, :counters.new(1, [])}}
  end

  # A handler that commits its own effects runs outside any transaction, under
  # the same time limit as a format-1 callback that does, and the row settles
  # afterwards in its own commit. A crash in between runs it again.
  defp run_outside(db, id, module, version, facts) do
    task = Task.async(fn -> safely(fn -> {:ok, module.run(db, id, version, facts)} end) end)

    outcome =
      case Task.yield(task, DB.call_timeout()) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} ->
          result

        # The handler's process ended without replying, for example by exiting
        # normally: report how, not a timeout.
        {:exit, reason} ->
          {:error,
           %Failure{
             code: "task-exit",
             cause: Failure.tag(reason),
             message: "recognition task exited"
           }}

        nil ->
          {:error, %DB.DeadlineExceeded{}}
      end

    case outcome do
      {:ok, :ok} ->
        # The work is done; if its row cannot be deleted, report the failure
        # so the worker backs off instead of selecting the row again at once.
        case finish(db, id) do
          {:error, _} = error -> error
          _ -> {:ok, :settled}
        end

      {:ok, {:await_fact, kind, scope}} when is_binary(kind) and is_binary(scope) ->
        park(db, &await_fact_in_txn(&1, id, kind, scope))

      {:ok, {:defer_until, when_ms}} when is_integer(when_ms) ->
        park(db, &defer_in_txn(&1, id, when_ms))

      # Only the outcome's tag is kept; its value can carry the row's facts.
      {:ok, other} ->
        {:error,
         %Failure{
           code: "unknown-outcome",
           cause: Failure.tag(other),
           message: "recognition replay returned an unknown outcome"
         }}

      {:error, _} = error ->
        error
    end
  end

  defp park(db, park_in_txn) do
    case safely(fn ->
           DB.transaction(db, fn txn ->
             park_in_txn.(txn)
             nudge_in_txn(txn)
           end)
         end) do
      {:ok, _} -> {:ok, :settled}
      {:error, _} = error -> error
    end
  end

  # SQLite accepts any storage type in the payload column; only bytes can be
  # data.
  defp resolve!(payload) when not is_binary(payload),
    do: Failure.raise!("malformed-data", "malformed pending recognition data")

  defp resolve!(payload) do
    case JSON.decode(payload) do
      {:ok, %{"kind" => kind, "kindVersion" => version, "source" => source, "facts" => facts}}
      when is_binary(kind) and is_integer(version) and version > 0 and is_binary(source) and
             is_map(facts) ->
        case Kinds.fetch(kind) do
          {:ok, module} ->
            if version <= module.version(),
              do: {:ok, module, version, facts},
              else: {:unknown, kind, version, source}

          :error ->
            {:unknown, kind, version, source}
        end

      _ ->
        Failure.raise!("malformed-data", "malformed pending recognition data")
    end
  end

  # A handler's deliveries run after its replay commits and before its row
  # settles in a later commit. They are best effort, as a retried closure's
  # are: a stop in between skips them, and a replay does not re-run them.
  defp deliver_then_finish(db, id, module, deliveries) do
    with {:ok, :delivered} <-
           safely(fn ->
             module.deliver(db, deliveries)
             {:ok, :delivered}
           end) do
      case finish(db, id) do
        {:error, _} = error -> error
        _ -> {:ok, :settled}
      end
    end
  end

  defp replay!(module, txn, version, facts) do
    module.replay(txn, version, facts)
  catch
    kind, reason when kind in [:throw, :exit] ->
      Failure.raise!("replay-#{kind}", "recognition replay #{kind}", reason)
  end

  defp settle_in_txn(txn, id, :ok, _mode) do
    Txn.q(txn, "DELETE FROM pending_recognition_waits WHERE recognitionId=?1", [id])
    Txn.q(txn, "DELETE FROM pending_recognition WHERE id=?1", [id])
    :settled
  end

  # A parked row stays pending: tell the worker after commit so it arms its
  # timer for the new due time instead of waiting for the slow sweep.
  defp settle_in_txn(txn, id, {:await_fact, kind, scope}, _mode)
       when is_binary(kind) and is_binary(scope) do
    await_fact_in_txn(txn, id, kind, scope)
    nudge_in_txn(txn)
    :settled
  end

  defp settle_in_txn(txn, id, {:defer_until, when_ms}, _mode) when is_integer(when_ms) do
    defer_in_txn(txn, id, when_ms)
    nudge_in_txn(txn)
    :settled
  end

  # The replay owes deliveries outside the transaction: the row stays until
  # they are made, so a crash before then replays it.
  defp settle_in_txn(_txn, _id, {:deliver, deliveries}, :retry) when is_list(deliveries),
    do: {:deliver, deliveries}

  # Inline, the row settles with the replay, as the closure's effect
  # transaction deletes it, and the caller makes the deliveries.
  defp settle_in_txn(txn, id, {:deliver, deliveries}, :inline) when is_list(deliveries) do
    :settled = settle_in_txn(txn, id, :ok, :inline)
    {:inline_deliveries, deliveries}
  end

  defp settle_in_txn(_txn, _id, outcome, _mode),
    do:
      Failure.raise!(
        "unknown-outcome",
        "recognition replay returned an unknown outcome",
        outcome
      )

  defp await_fact_in_txn(txn, id, kind, scope) do
    Txn.q(
      txn,
      "INSERT INTO pending_recognition_waits(recognitionId,kind,scope) VALUES(?1,?2,?3) ON CONFLICT(recognitionId) DO UPDATE SET kind=excluded.kind,scope=excluded.scope",
      [id, kind, scope]
    )

    defer_in_txn(txn, id, now() + 3 * 60 * 60_000)
  end

  defp defer_in_txn(txn, id, when_ms),
    do: Txn.q(txn, "UPDATE pending_recognition SET nextAt=?2 WHERE id=?1", [id, when_ms])

  defp finish(db, id) do
    # Arity-two deletes in its own commit. Arity-one is at-least-once across a
    # process crash between publication and deletion, as any external outbox is.
    delete = fn ->
      safely(fn ->
        DB.transaction(db, fn txn ->
          Txn.q(txn, "DELETE FROM pending_recognition_waits WHERE recognitionId=?1", [id])
          Txn.q(txn, "DELETE FROM pending_recognition WHERE id=?1", [id])
        end)
      end)
    end

    # Retry deletion once without publishing again. If both deletes fail, later
    # replay is at least once, just as after a crash following publication.
    case delete.() do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "pending recognition delete failed; retrying once; id=#{Failure.reference(id)} #{failure_fields(error)}"
        )

        with {:error, error} = failed <- delete.() do
          Logger.error(
            "pending recognition delete failed twice; it may replay; id=#{Failure.reference(id)} #{failure_fields(error)}"
          )

          failed
        end
    end
  end

  @impl true
  def init({owner, ready}) do
    Process.monitor(owner)
    :persistent_term.put({__MODULE__, owner}, self())
    if ready, do: send(self(), :reschedule)
    Process.send_after(self(), :check_misses, 180_000)
    {:ok, %{db: owner, ready: ready, timer: nil, due_at: nil}}
  end

  @impl true
  def handle_cast(:activate, %{ready: false} = state) do
    {:noreply, schedule_retry(%{state | ready: true})}
  end

  def handle_cast(:activate, state), do: {:noreply, state}

  def handle_cast(:reschedule, state), do: {:noreply, schedule_retry(state)}

  # A committed row's first due time moves the timer earlier, without a read.
  # Before activation, activation reads the earliest due time instead.
  def handle_cast({:due, due_at}, %{ready: true, due_at: current} = state)
      when is_nil(current) or due_at < current do
    if state.timer, do: Process.cancel_timer(state.timer)
    timer = Process.send_after(self(), {:retry, due_at}, max(0, due_at - now()))
    {:noreply, %{state | timer: timer, due_at: due_at}}
  end

  def handle_cast({:due, _due_at}, state), do: {:noreply, state}

  @impl true
  def handle_info(:reschedule, state), do: {:noreply, schedule_retry(state)}

  def handle_info({:retry, due_at}, %{due_at: due_at} = state),
    do: handle_info(:retry, state)

  def handle_info({:retry, _}, state), do: {:noreply, state}

  def handle_info(:retry, %{ready: false} = state), do: {:noreply, state}

  def handle_info(:check_misses, state) do
    if state.ready do
      with {:error, error} <-
             safely(fn ->
               DB.background_pass(fn ->
                 case DB.query(
                        state.db,
                        "SELECT id, nextAt FROM pending_recognition WHERE flagged=0 AND nextAt<?1",
                        [now() - 60_000]
                      ) do
                   {:ok, rows} ->
                     for [id, next_at] <- rows,
                         do:
                           Tightbeam.SchedulerMisses.record(
                             :recognition,
                             Failure.reference(id),
                             max(0, now() - next_at)
                           )

                     retry_pass(state)

                   {:error, error} ->
                     raise error
                 end
               end)
             end),
           do: Logger.error("pending recognition miss check failed; #{failure_fields(error)}")
    end

    Process.send_after(self(), :check_misses, 180_000)
    {:noreply, schedule_retry(state)}
  end

  def handle_info({:DOWN, _, :process, owner, _}, %{db: owner} = state),
    do: {:stop, :normal, state}

  def handle_info(:retry, state) do
    result = safely(fn -> DB.background_pass(fn -> retry_pass(state) end, :deferred) end)
    delay = if result in [:ok, nil], do: 0, else: 1_000

    with {:error, error} <- result,
         do:
           Logger.error(
             "pending recognition scan failed; retry deferred; #{failure_fields(error)}"
           )

    {:noreply, schedule_retry(state, delay)}
  end

  defp schedule_retry(state, delay \\ 0)
  defp schedule_retry(%{ready: false} = state, _delay), do: state

  defp schedule_retry(state, delay) do
    case safely(fn ->
           DB.query(state.db, "SELECT MIN(nextAt) FROM pending_recognition WHERE flagged=0")
         end) do
      {:ok, [[due_at]]} ->
        if state.timer, do: Process.cancel_timer(state.timer)

        timer =
          if due_at, do: Process.send_after(self(), {:retry, due_at}, max(delay, due_at - now()))

        %{state | timer: timer, due_at: due_at}

      {:error, error} ->
        Logger.warning(
          "pending recognition schedule read failed; retrying in 1s; #{failure_fields(error)}"
        )

        Process.send_after(self(), :reschedule, 1_000)
        state
    end
  end

  @impl true
  def terminate(_, %{db: db}) do
    if :persistent_term.get({__MODULE__, db}, nil) == self(),
      do: :persistent_term.erase({__MODULE__, db})
  end

  defp retry_pass(%{db: db}), do: retry_due(db, System.monotonic_time(:millisecond) + 900)

  defp retry_due(db, deadline) do
    if System.monotonic_time(:millisecond) < deadline, do: retry_due_one(db, deadline)
  end

  defp retry_due_one(db, deadline) do
    case DB.query(
           db,
           "SELECT id,version,payload,attempts FROM pending_recognition WHERE flagged=0 AND nextAt<=?1 ORDER BY nextAt LIMIT 1",
           [now()]
         ) do
      {:ok, [[id, version, payload, attempts]]} ->
        case retry_one(db, id, version, payload, attempts) do
          {:error, error} -> raise error
          _ -> retry_due(db, deadline)
        end

      {:ok, []} ->
        :ok

      {:error, error} ->
        raise error
    end
  end

  defp retry_one(db, id, 2, payload, attempts) do
    case settle(db, id, payload) do
      {:ok, :settled} ->
        :ok

      {:ok, {:unknown, kind, version, source}} ->
        # Written by another build: keep it for a build that knows the kind,
        # without spending attempts. Every deferral is logged and counted on the
        # recognition event path, which `tightbeam doctor` reports, so a row
        # whose kind is never installed stays visible.
        kept = kept_fields(kind, version, source)

        Logger.error(
          "pending recognition kept for another build; id=#{Failure.reference(id)} #{kept}"
        )

        Tightbeam.SchedulerMisses.record(:recognition, "#{Failure.reference(id)} kept: #{kept}")

        DB.transaction(db, &defer_in_txn(&1, id, now() + @unknown_kind_recheck_ms))

      {:error, error} ->
        retry_failed(db, id, attempts, error, data_label(payload))
    end
  end

  defp retry_one(db, id, 1, payload, attempts) do
    outcome =
      safely(fn ->
        {module, md5, callback, result, transitions, deliveries?} =
          :erlang.binary_to_term(payload)

        if module.module_info(:md5) != md5,
          do: Failure.raise!("build-changed", "recognition callback build changed")

        case retry_invoke(
               db,
               %Pending{id: id, result: result, transitions: transitions},
               callback,
               deliveries?
             ) do
          {:ok, recognized} = success ->
            if deliveries?,
              do: Tightbeam.ConditionFacts.complete_deliveries(db, elem(recognized, 1))

            success

          error ->
            error
        end
      end)

    case outcome do
      {:ok, {:await_fact, kind, scope}} ->
        DB.transaction(db, &await_fact_in_txn(&1, id, kind, scope))

      {:ok, {:defer_until, when_ms}} when is_integer(when_ms) ->
        DB.transaction(db, &defer_in_txn(&1, id, when_ms))

      {:ok, _result} ->
        finish(db, id)

      {:error, error} ->
        retry_failed(db, id, attempts, error, closure_label(payload))
    end
  end

  # What a failed row is, for the attempt record: a data row's registered kind
  # and an opaque reference to its source, or the loaded module a closure row's
  # callback belongs to. Never the facts, the source text or captured values.
  defp data_label(payload) when not is_binary(payload), do: %{kind: nil, source_ref: nil}

  defp data_label(payload) do
    case JSON.decode(payload) do
      {:ok, %{"kind" => kind, "source" => source}} when is_binary(kind) and is_binary(source) ->
        %{
          kind: if(match?({:ok, _}, Kinds.fetch(kind)), do: kind, else: "unregistered"),
          source_ref: Failure.digest("src", source)
        }

      _ ->
        %{kind: nil, source_ref: nil}
    end
  end

  defp closure_label(payload) do
    case safely(fn -> :erlang.binary_to_term(payload) end) do
      {module, _md5, _callback, _result, _transitions, _deliveries?} when is_atom(module) ->
        %{
          kind: "closure:" <> (Failure.loaded_module_name(module) || "unloaded"),
          source_ref: nil
        }

      _ ->
        %{kind: nil, source_ref: nil}
    end
  end

  # Why a data row is kept for another build: a kind this build registers at a
  # later version, or a kind it does not register. A registered kind is named;
  # an unregistered kind and the source are opaque references, since another
  # build or a caller wrote them.
  defp kept_fields(kind, version, source) do
    {code, kind_label} =
      case Kinds.fetch(kind) do
        {:ok, _module} -> {"later-kind-version", kind}
        :error -> {"unknown-kind", Failure.digest("kind", kind)}
      end

    "code=#{code} kind=#{kind_label} kindVersion=#{version} source=#{Failure.digest("src", source)}"
  end

  # The sanitised class and code of a failure, for a log line.
  defp failure_fields(error) do
    %{class: class, code: code} = Failure.describe(error)
    "class=#{class} code=#{code || "none"}"
  end

  # Why an inline data-row settlement did not settle: a failure, or a row kept
  # because this build does not know its kind.
  defp outcome_fields({:error, error}), do: failure_fields(error)
  defp outcome_fields({:ok, _kept}), do: "class=recognition code=kept-unknown-kind"
  defp outcome_fields(other), do: "class=recognition code=unknown-outcome:#{Failure.tag(other)}"

  defp retry_failed(db, id, attempts, error, label) do
    case error do
      %Tightbeam.Wakes.RuleEvaluationUnavailable{} ->
        # Gateway law loads after schema activation. Keep the committed filing
        # intent pending until Rules can evaluate it after a restart.
        DB.transaction(db, fn txn ->
          Txn.q(txn, "UPDATE pending_recognition SET nextAt=?2 WHERE id=?1", [
            id,
            now() + 60_000
          ])
        end)

      %DB.Overloaded{} = error ->
        raise error

      _ ->
        attempts = attempts + 1
        flagged = if attempts >= @max_attempts, do: 1, else: 0
        %{class: class, code: code} = Failure.describe(error)

        fields =
          "id=#{Failure.reference(id)} kind=#{label.kind || "unknown"} " <>
            "source=#{label.source_ref || "none"} attempt=#{attempts}"

        cause = "class=#{class} code=#{code || "none"}"

        # The attempt count, the flag and the failure record commit together;
        # the log reports only what committed.
        result =
          DB.transaction(db, fn txn ->
            Txn.q(
              txn,
              "UPDATE pending_recognition SET attempts=?2,nextAt=?3,flagged=?4 WHERE id=?1",
              [id, attempts, now() + trunc(:math.pow(2, attempts - 1)) * 1_000, flagged]
            )

            # Kept with the row, so a flagged row says why without the logs.
            Txn.q(
              txn,
              """
              INSERT INTO pending_recognition_failures
                (recognitionId,attempt,kind,sourceRef,errorClass,errorCode,failedAt)
              SELECT ?1,?2,?3,?4,?5,?6,?7 WHERE EXISTS (SELECT 1 FROM pending_recognition WHERE id=?1)
              ON CONFLICT(recognitionId) DO UPDATE SET
                attempt=excluded.attempt,kind=excluded.kind,sourceRef=excluded.sourceRef,
                errorClass=excluded.errorClass,errorCode=excluded.errorCode,failedAt=excluded.failedAt
              """,
              [id, attempts, label.kind, label.source_ref, class, code, now()]
            )
          end)

        case result do
          {:ok, _} ->
            Logger.error("pending recognition failed; #{fields} flagged=#{flagged} #{cause}")

          {:error, record_error} ->
            %{class: record_class, code: record_code} = Failure.describe(record_error)

            Logger.error(
              "pending recognition failed and the attempt was not recorded; #{fields} " <>
                "#{cause} recordClass=#{record_class} recordCode=#{record_code || "none"}"
            )
        end

        result
    end
  end

  defp retry_invoke(db, pending, callback, deliveries?) when is_function(callback, 2),
    do: invoke(db, pending, callback, not deliveries?)

  defp retry_invoke(db, pending, callback, _deliveries?) do
    task = Task.async(fn -> invoke(db, pending, callback) end)

    case Task.yield(task, DB.call_timeout()) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      # The callback's process ended without replying, for example by exiting
      # normally: report how, not a timeout. An abnormal exit of the linked
      # task still stops the worker before this point, as it did before.
      {:exit, reason} ->
        {:error,
         %Failure{
           code: "task-exit",
           cause: Failure.tag(reason),
           message: "recognition task exited"
         }}

      nil ->
        {:error, %DB.DeadlineExceeded{}}
    end
  end

  defp now, do: System.system_time(:millisecond)
end
