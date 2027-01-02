defmodule Tightbeam.Ledger do
  @moduledoc """
  The durable turn ledger — the keystone (spec: The keystone). One row per
  accepted prompt; a closed one-way state machine
  `queued → running → (delivered | canceled | failed | failed_unknown)`.

  Invariants enforced HERE, in SQL, not in callers:
  - Ordering: `seq` (AUTOINCREMENT, assigned in-transaction) is THE execution
    order; process message ordering is irrelevant.
  - One turn per session: `claim_next/2` refuses while a running row exists.
  - Exactly-one durable terminal transition: guarded UPDATE (CAS on status).
  - Wake dedupe: `wakeId` UNIQUE — at-least-once delivery attempts yield
    exactly-once enqueue.
  - Conservation: every accepted prompt reaches exactly one terminal state;
    `non_terminal_older_than/1` must return [] in steady state (audited by
    tests and the soak).
  - No automatic retries: `failed_unknown` is terminal; nothing here re-sends.
  """

  alias Tightbeam.{DB, HarnessHealth, Org, QueuedMessageSuppression}
  alias Tightbeam.{NoticeTransition, TurnLifecycle}
  alias Tightbeam.DB.Txn
  alias Tightbeam.Firehose.Publisher

  @default_callbacks Application.compile_env!(:tightbeam, :ledger_callbacks)

  require Logger

  @typedoc "A queued/claimed turn as returned by claim_next/3."
  @type turn :: %{
          seq: integer(),
          message_id: String.t(),
          origin: String.t(),
          prompt: String.t(),
          wake_id: String.t() | nil
        }

  defmodule ClaimRejected do
    @moduledoc false
    defexception [:seq, :reason]
    def message(error), do: Exception.message(error.reason)
  end

  @claim_hold_prefix "claim-refused/v1:"

  @typedoc "Terminal states — one-way; no transition leaves them."
  @type terminal :: String.t()

  @type db :: GenServer.server()

  @historical_ddl """
  CREATE TABLE IF NOT EXISTS turns (
    seq        INTEGER PRIMARY KEY AUTOINCREMENT,
    sessionKey TEXT NOT NULL,
    messageId  TEXT NOT NULL,
    wakeId     TEXT UNIQUE,
    origin     TEXT NOT NULL,
    prompt     TEXT NOT NULL,
    roleRef    TEXT,
    roleFallback INTEGER NOT NULL DEFAULT 0,
    assignmentId TEXT,
    jobRef     TEXT,
    model      TEXT,
    thinkingLevel TEXT,
    modelContext  TEXT,
    harness    TEXT,
    provider   TEXT,
    replyAttention INTEGER NOT NULL DEFAULT 0,
    status     TEXT NOT NULL DEFAULT 'queued'
               CHECK (status IN ('queued','running','delivered','canceled',
                                 'failed','failed_unknown')),
    owner      TEXT,
    adapterGen INTEGER,
    requestRef TEXT,
    error      TEXT,
    createdAt  INTEGER NOT NULL,
    startedAt  INTEGER,
    endedAt    INTEGER,
    publishedAt INTEGER,
    triggerSource TEXT CHECK (
      triggerSource IS NULL OR triggerSource IN ('batch','human','agent','process','other')
    ),
    batchMemberCount INTEGER CHECK (
      batchMemberCount IS NULL OR batchMemberCount >= 0
    ),
    isBatchCarrier INTEGER CHECK (isBatchCarrier IS NULL OR isBatchCarrier=1)
  );
  CREATE INDEX IF NOT EXISTS turns_pending
    ON turns (status, sessionKey, seq)
    WHERE status IN ('queued','running');
  CREATE INDEX IF NOT EXISTS turns_session ON turns (sessionKey, seq);
  CREATE INDEX IF NOT EXISTS turns_unpublished
    ON turns (endedAt) WHERE endedAt IS NOT NULL AND publishedAt IS NULL;
  CREATE INDEX IF NOT EXISTS turns_job_ref ON turns (jobRef);
  CREATE INDEX IF NOT EXISTS turns_assignment_id ON turns (assignmentId);

  CREATE TABLE IF NOT EXISTS turn_repair_attempts (
    id            TEXT PRIMARY KEY,
    repairKey     TEXT NOT NULL,
    sourceSeq     INTEGER NOT NULL REFERENCES turns(seq),
    attemptSeq    INTEGER NOT NULL UNIQUE REFERENCES turns(seq),
    assignmentId TEXT NOT NULL REFERENCES assignments(id),
    principal     TEXT NOT NULL CHECK(length(trim(principal)) > 0),
    createdAt     INTEGER NOT NULL CHECK(createdAt >= 0),
    UNIQUE (assignmentId, repairKey)
  );
  CREATE INDEX IF NOT EXISTS turn_repair_source
    ON turn_repair_attempts (sourceSeq, createdAt, id);

  CREATE TABLE IF NOT EXISTS assignment_repair_attempts (
    id                 TEXT PRIMARY KEY,
    assignmentId       TEXT NOT NULL REFERENCES assignments(id),
    repairKey          TEXT NOT NULL,
    requestFingerprint TEXT NOT NULL CHECK(length(trim(requestFingerprint)) > 0),
    action             TEXT NOT NULL CHECK(action IN
                       ('tune','restart','rerun','resume','relaunch')),
    principal          TEXT NOT NULL CHECK(length(trim(principal)) > 0),
    state              TEXT NOT NULL CHECK(state IN ('claimed','succeeded','failed')),
    resultJson         TEXT,
    createdAt          INTEGER NOT NULL CHECK(createdAt >= 0),
    completedAt        INTEGER,
    UNIQUE (assignmentId, repairKey),
    CHECK(
      (state = 'claimed' AND resultJson IS NULL AND completedAt IS NULL)
      OR
      (state IN ('succeeded','failed') AND resultJson IS NOT NULL AND completedAt >= createdAt)
    )
  );
  CREATE INDEX IF NOT EXISTS assignment_repair_history
    ON assignment_repair_attempts (assignmentId, createdAt, id);

  """

  @clear_attempts_ddl """
  CREATE TABLE IF NOT EXISTS turn_clear_attempts (
    sessionKey         TEXT NOT NULL,
    idempotencyKey     TEXT NOT NULL,
    turnSeq            INTEGER NOT NULL REFERENCES turns(seq),
    requestFingerprint TEXT NOT NULL CHECK(length(trim(requestFingerprint)) > 0),
    principal          TEXT NOT NULL CHECK(length(trim(principal)) > 0),
    createdAt          INTEGER NOT NULL CHECK(createdAt >= 0),
    PRIMARY KEY (sessionKey, idempotencyKey)
  );
  CREATE INDEX IF NOT EXISTS turn_clear_attempts_turn
    ON turn_clear_attempts (turnSeq, createdAt);
  """

  @ddl @historical_ddl <>
         @clear_attempts_ddl <>
         "CREATE INDEX IF NOT EXISTS turns_message_id ON turns(messageId);"

  @doc false
  @spec ensure_historical_schema(db()) :: :ok | {:error, term()}
  def ensure_historical_schema(db \\ Tightbeam.DB), do: DB.execute(db, @historical_ddl)

  @spec ensure_schema(db()) :: :ok | {:error, term()}
  def ensure_schema(db \\ Tightbeam.DB), do: DB.execute(db, @ddl)

  # Additive and nullable. A turn claimed before the upgrade keeps null: its
  # provider was not recorded.
  @doc false
  @spec ensure_provider_column(db()) :: :ok
  def ensure_provider_column(db) do
    {:ok, columns} = DB.query(db, "PRAGMA table_info(turns)")

    unless Enum.any?(columns, &(Enum.at(&1, 1) == "provider")),
      do: :ok = DB.execute(db, "ALTER TABLE turns ADD COLUMN provider TEXT")

    :ok
  end

  # Additive and nullable, added after the base table exists. A turn that
  # ended before the upgrade, or whose snapshot failed, keeps null: its tool
  # coverage was not recorded.
  @doc false
  @spec ensure_tool_coverage_column(db()) :: :ok
  def ensure_tool_coverage_column(db) do
    {:ok, columns} = DB.query(db, "PRAGMA table_info(turns)")

    unless Enum.any?(columns, &(Enum.at(&1, 1) == "toolCoverage")),
      do: :ok = DB.execute(db, "ALTER TABLE turns ADD COLUMN toolCoverage TEXT")

    # Only open calls are read at turn end, so the index stays small.
    :ok =
      DB.execute(db, """
      CREATE INDEX IF NOT EXISTS tool_calls_open_turn ON tool_calls(turnSeq)
      WHERE status IN ('pending','in_progress')
      """)

    :ok
  end

  @doc """
  Transactionally enqueue a turn (call inside the same DB.transaction that
  persists the message row, so message+turn commit together).

  Refuses, as a VALUE, a turn addressed to a sessionKey with NO ROW. Such a key
  is composed, never read — `Org.personal_session_key/1` builds one from a user
  id — and a turn addressed to one is work nobody can ever claim: the prompt is
  lost while the ledger reports it pending. The refusal is a value and not a
  raise deliberately: the caller's transaction carries other committed effects
  (a wake's `fired` mark, an episode transition), and rolling those back would
  re-deliver the same undeliverable notice forever.

  Existence, deliberately, and not `state = 'active'`: a `targetGate = 0`
  decision notice delivers to a HELD OR RETIRED target by design and an
  active-session gate here is forbidden (spec escalation-delivery-v1). A retired
  target's turn is still unclaimable, and `claim_next/3` names it rather than
  this write refusing routing that a live spec requires.

  Raises on wakeId conflict (caller treats as already-enqueued).
  """
  @spec enqueue_in_txn(Txn.t(), map()) :: {:ok, integer()} | {:error, :no_session}
  def enqueue_in_txn(%Txn{} = txn, attrs) do
    now = System.system_time(:millisecond)
    session_key = Map.fetch!(attrs, :session_key)

    trigger_source =
      case Map.fetch(attrs, :trigger_source) do
        {:ok, trigger_source} -> trigger_source
        :error -> inferred_trigger_source(txn, attrs)
      end

    batch_member_count = Map.get(attrs, :batch_member_count)
    is_batch_carrier = if Map.get(attrs, :is_batch_carrier, false), do: 1, else: nil

    eligibility = enqueue_eligibility_in_txn(txn, session_key)

    if eligibility == :ok do
      Txn.q(
        txn,
        """
          INSERT INTO turns
            (sessionKey, messageId, wakeId, origin, prompt, roleRef, roleFallback,
             assignmentId, jobRef, requestRef, createdAt, triggerSource, batchMemberCount,
             isBatchCarrier)
          VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
        """,
        [
          session_key,
          Map.fetch!(attrs, :message_id),
          Map.get(attrs, :wake_id),
          Map.fetch!(attrs, :origin),
          Map.fetch!(attrs, :prompt),
          Map.get(attrs, :role_ref),
          if(Map.get(attrs, :role_fallback, false), do: 1, else: 0),
          Map.get(attrs, :assignment_id),
          Map.get(attrs, :job_ref),
          Map.get(attrs, :request_ref),
          now,
          trigger_source,
          batch_member_count,
          is_batch_carrier
        ]
      )

      [[seq]] = Txn.q(txn, "SELECT last_insert_rowid()")

      if Tightbeam.Ephemeral.available?(txn),
        do:
          Txn.q(txn, "UPDATE ephemeral_sessions SET turnUsed=1 WHERE sessionKey=?1", [session_key])

      if wake_id = Map.get(attrs, :wake_id) do
        NoticeTransition.apply_in_txn(txn, :record_delivery, [wake_id, seq])
        Tightbeam.HarnessRecoveryNotice.sync_attempt_turn_in_txn(txn, wake_id)
      end

      QueuedMessageSuppression.replace_own_queued_in_txn(txn, seq, attrs)
      Tightbeam.PathNotes.enqueued_in_txn(txn, seq)

      if transition =
           turn_row_commit_transition_in_txn(
             txn,
             seq,
             "queued_turn",
             nil,
             "queued",
             attrs.origin
           ) do
        DB.record_row_commit(txn, transition)
        %{assignmentId: assignment_id, workItemId: work_item_id} = transition.bindings
        Publisher.breathing_changed_in_txn(txn, assignment_id, work_item_id, session_key)
      end

      Org.sync_mechanical_status_in_txn(txn, session_key)
      {:ok, seq}
    else
      {:error, eligibility}
    end
  end

  defp inferred_trigger_source(txn, attrs) do
    origin = Map.fetch!(attrs, :origin)

    if digest_wake?(txn, Map.get(attrs, :wake_id)) do
      nil
    else
      cond do
        String.starts_with?(origin, "user:") -> "human"
        String.starts_with?(origin, "agent:") -> "agent"
        String.starts_with?(origin, "process:") -> "process"
        true -> "other"
      end
    end
  end

  defp digest_wake?(_txn, wake_id) when not is_binary(wake_id), do: false

  defp digest_wake?(txn, wake_id),
    do: Txn.q(txn, "SELECT digest FROM wakes WHERE wakeId=?1", [wake_id]) == [[1]]

  @doc """
  Would `enqueue_in_txn/2` accept a turn for this key? The SAME question the
  guard asks, so a caller with work to do BEFORE the enqueue (the projection
  echo, which commits in the same transaction and cannot be taken back) can
  decline without duplicating the rule or provoking a rollback.
  """
  @spec enqueueable_in_txn?(Txn.t(), String.t()) :: boolean()
  def enqueueable_in_txn?(%Txn{} = txn, session_key),
    do: enqueue_eligibility_in_txn(txn, session_key) == :ok

  defp enqueue_eligibility_in_txn(txn, session_key) do
    sql =
      if Tightbeam.Ephemeral.available?(txn) do
        "SELECT COALESCE(e.turnUsed,0) FROM sessions s LEFT JOIN ephemeral_sessions e ON e.sessionKey=s.sessionKey WHERE s.sessionKey=?1"
      else
        "SELECT 0 FROM sessions WHERE sessionKey=?1"
      end

    case Txn.q(txn, sql, [session_key]) do
      [[0]] -> :ok
      [[1]] -> :ephemeral_turn_used
      [] -> :no_session
    end
  end

  @doc "Convenience: enqueue outside an existing transaction."
  @spec enqueue(db(), map()) ::
          {:ok, integer()} | {:error, :duplicate_wake | :no_session | term()}
  def enqueue(db \\ Tightbeam.DB, attrs) do
    # The follow-up is stored as data (row-commit-effects), so a later build
    # replays it even after this module changes.
    case DB.transaction_then(
           db,
           fn txn -> enqueue_in_txn(txn, attrs) end,
           Tightbeam.Recognition.RowCommitEffects
         ) do
      {:ok, {:ok, seq}} ->
        {:ok, seq}

      {:ok, {:error, reason}} ->
        {:error, reason}

      {:error, %{message: msg} = e} ->
        if is_binary(msg) and String.contains?(msg, "UNIQUE") do
          {:error, :duplicate_wake}
        else
          {:error, e}
        end

      {:error, e} ->
        {:error, e}
    end
  end

  @doc """
  Claim one assignment repair before any external side effect.

  The assignment scopes the caller key. An exact replay returns the persisted
  terminal result; a conflicting request is refused, and an interrupted claim
  remains claimed so recovery never repeats an outcome-unknown side effect.
  """
  @spec begin_assignment_repair(
          db(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t()
        ) ::
          {:ok, {:claimed, String.t()} | {:replay, map()} | {:in_progress, String.t()}}
          | {:error, :repair_key_conflict | term()}
  def begin_assignment_repair(
        db \\ Tightbeam.DB,
        assignment_id,
        repair_key,
        request_fingerprint,
        action,
        principal
      ) do
    case DB.transaction(db, fn txn ->
           case Txn.q(
                  txn,
                  """
                  SELECT id,requestFingerprint,state,resultJson
                  FROM assignment_repair_attempts
                  WHERE assignmentId=?1 AND repairKey=?2
                  """,
                  [assignment_id, repair_key]
                ) do
             [[id, ^request_fingerprint, "claimed", nil]] ->
               {:in_progress, id}

             [[_id, ^request_fingerprint, state, result_json]]
             when state in ["succeeded", "failed"] and is_binary(result_json) ->
               {:replay, decode_repair_result(result_json)}

             [[_id, _other_fingerprint, _state, _result_json]] ->
               {:error, :repair_key_conflict}

             [] ->
               id = "ara_" <> Tightbeam.Id.uuid4()

               Txn.q(
                 txn,
                 """
                 INSERT INTO assignment_repair_attempts
                   (id,assignmentId,repairKey,requestFingerprint,action,principal,state,createdAt)
                 VALUES (?1,?2,?3,?4,?5,?6,'claimed',?7)
                 """,
                 [
                   id,
                   assignment_id,
                   repair_key,
                   request_fingerprint,
                   action,
                   principal,
                   System.system_time(:millisecond)
                 ]
               )

               {:claimed, id}
           end
         end) do
      {:ok, {:error, reason}} -> {:error, reason}
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Persist the terminal repair result that every exact replay returns."
  @spec finish_assignment_repair(db(), String.t(), map()) :: :ok | {:error, term()}
  def finish_assignment_repair(db \\ Tightbeam.DB, attempt_id, result) when is_map(result) do
    state = if result[:ok] == true, do: "succeeded", else: "failed"
    result_json = JSON.encode!(result)

    case DB.transaction(db, fn txn ->
           Txn.q(
             txn,
             """
             UPDATE assignment_repair_attempts
             SET state=?2,resultJson=?3,completedAt=?4
             WHERE id=?1 AND state='claimed'
             """,
             [attempt_id, state, result_json, System.system_time(:millisecond)]
           )

           if Txn.changes(txn) == 1, do: :ok, else: {:error, :repair_attempt_not_claimed}
         end) do
      {:ok, :ok} -> :ok
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, error} -> {:error, error}
    end
  end

  defp decode_repair_result(result_json) do
    result_json
    |> JSON.decode!()
    |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)
  end

  @doc """
  Append one explicit retry attempt for a terminal failed turn.

  The terminal source row remains immutable. The new queued row carries the
  same prompt, assignment, work-item reference, and visible message identity;
  `turn_repair_attempts` gives the attempt its own durable identity and makes a
  caller-supplied repair key replay-safe.
  """
  @spec repair_terminal(db(), integer(), String.t(), String.t(), String.t()) ::
          {:ok, {:appended | :duplicate, integer(), String.t()}} | {:error, atom() | term()}
  def repair_terminal(db \\ Tightbeam.DB, source_seq, assignment_id, repair_key, principal) do
    case DB.transaction_then(
           db,
           fn txn ->
             case Txn.q(
                    txn,
                    """
                    SELECT attemptSeq,id FROM turn_repair_attempts
                    WHERE assignmentId=?1 AND repairKey=?2
                    """,
                    [assignment_id, repair_key]
                  ) do
               [[attempt_seq, attempt_id]] ->
                 {:duplicate, attempt_seq, attempt_id}

               [] ->
                 append_repair_attempt(txn, source_seq, assignment_id, repair_key, principal)
             end
           end,
           fn txn, result ->
             Tightbeam.Wakes.row_commit_in_txn(txn, [])
             result
           end,
           data_kind: "row-commit-effects"
         ) do
      {:ok, {:error, reason}} -> {:error, reason}
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, error}
    end
  end

  @doc false
  @spec repair_delivery_outcomes_in_txn(DB.Txn.t(), integer(), String.t()) :: [map()]
  def repair_delivery_outcomes_in_txn(%DB.Txn{} = txn, source_seq, assignment_id)
      when is_integer(source_seq) and is_binary(assignment_id) do
    DB.Txn.q(
      txn,
      """
      SELECT r.id,t.seq,t.status,r.principal
      FROM turn_repair_attempts r
      JOIN turns t ON t.seq=r.attemptSeq
      WHERE r.sourceSeq=?1 AND r.assignmentId=?2
      ORDER BY r.createdAt,r.id
      """,
      [source_seq, assignment_id]
    )
    |> Enum.map(fn [attempt_id, attempt_seq, status, principal] ->
      %{attempt_id: attempt_id, attempt_seq: attempt_seq, status: status, principal: principal}
    end)
  end

  defp append_repair_attempt(txn, source_seq, assignment_id, repair_key, principal) do
    case Txn.q(
           txn,
           """
           SELECT sessionKey,messageId,origin,prompt,roleRef,roleFallback,assignmentId,jobRef
           FROM turns
           WHERE seq=?1 AND assignmentId=?2 AND status IN ('failed','failed_unknown')
           """,
           [source_seq, assignment_id]
         ) do
      [
        [
          session_key,
          message_id,
          origin,
          prompt,
          role_ref,
          role_fallback,
          ^assignment_id,
          job_ref
        ]
      ] ->
        {:ok, attempt_seq} =
          enqueue_in_txn(txn, %{
            session_key: session_key,
            message_id: message_id,
            origin: origin,
            prompt: prompt,
            role_ref: role_ref,
            role_fallback: role_fallback == 1,
            assignment_id: assignment_id,
            job_ref: job_ref,
            request_ref: repair_key,
            principal: principal
          })

        attempt_id = "tra_" <> Tightbeam.Id.uuid4()

        Txn.q(
          txn,
          """
          INSERT INTO turn_repair_attempts
            (id,repairKey,sourceSeq,attemptSeq,assignmentId,principal,createdAt)
          VALUES (?1,?2,?3,?4,?5,?6,?7)
          """,
          [
            attempt_id,
            repair_key,
            source_seq,
            attempt_seq,
            assignment_id,
            principal,
            System.system_time(:millisecond)
          ]
        )

        Tightbeam.ReminderDelivery.rebind_turn_in_txn(txn, assignment_id, source_seq, attempt_seq)

        {:appended, attempt_seq, attempt_id}

      [] ->
        {:error, :terminal_turn_not_found}
    end
  end

  @typedoc """
  Why queued work exists that no claim can ever reach.
  """
  @type unclaimable :: :no_session | :session_retired

  @doc """
  Claim the next queued turn for a session — refuses if one is running
  (one-turn-per-session in SQL). Returns {:ok, %{seq:, prompt:, ...}}, :busy,
  :none, :claim_head_changed, {:unclaimable, reason}, or {:claim_refused, durable_hold}.

  `:claim_head_changed` means the writer found a different queued head for an
  active session, including a head queued after an empty candidate read. A
  fresh claim must check the new head for prior claim effects before it can run.
  """
  @spec claim_next(db(), String.t(), String.t()) ::
          {:ok, turn()}
          | :busy
          | :none
          | :held
          | :claim_head_changed
          | {:unclaimable, unclaimable()}
          | {:claim_refused, map()}
          | {:claim_stale, map()}
          | {:claim_reconcile, integer()}
          | {:error, term()}
  def claim_next(db \\ Tightbeam.DB, session_key, owner, retry_target \\ nil)

  def claim_next(db, session_key, owner, enabled) when is_boolean(enabled),
    do: claim_next(db, session_key, owner, nil, enabled)

  def claim_next(db, session_key, owner, retry_target),
    do: claim_next(db, session_key, owner, retry_target, false)

  def claim_next(db, session_key, owner, retry_target, provider_accounts_enabled) do
    case claim_candidate(db, session_key) do
      {:ok, {:inconclusive, seq, reason}} ->
        park_claim(db, session_key, seq, %RuntimeError{message: reason}, true)

      {:ok, expected_seq} ->
        claim_expected(db, session_key, owner, retry_target, expected_seq, provider_accounts_enabled)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def admit_assignment_start_in_txn(
        txn,
        seq,
        admit \\ &Tightbeam.RowReactions.turn_started_in_txn/2
      ) do
    admit.(txn, seq)
  rescue
    reason in Tightbeam.RowReactions.Store.SourceIdentityConflict ->
      if reason.source_kind == "turn" and reason.source_id == seq do
        raise ClaimRejected, seq: seq, reason: reason
      else
        reraise reason, __STACKTRACE__
      end

    reason in Tightbeam.RowReactions.CapturedAssignmentStartInvalid ->
      if reason.selected_turn_seq == seq and is_binary(reason.assignment_id) and
           Txn.q(txn, "SELECT assignmentId FROM turns WHERE seq=?1", [seq]) == [
             [reason.assignment_id]
           ] do
        raise ClaimRejected, seq: seq, reason: reason
      else
        reraise reason, __STACKTRACE__
      end
  end

  defp claim_candidate(db, session_key) do
    # Every entry, including lane recreation after an uncertain response,
    # proves the queued head has no prior claim effects through the writer.
    # A failed writer fence cannot authorize another claim.
    DB.transaction(db, fn txn ->
      case Txn.q(
             txn,
             "SELECT seq,status,owner,startedAt FROM turns INDEXED BY turns_pending WHERE sessionKey=?1 AND status IN ('queued','running') ORDER BY seq LIMIT 1",
             [session_key]
           ) do
        [[seq, "queued", nil, nil]] ->
          if queued_claim_clear_in_txn?(txn, seq) do
            seq
          else
            {:inconclusive, seq, "queued head has prior claim evidence; requires reconciliation"}
          end

        [[seq, "queued", _, _]] ->
          {:inconclusive, seq,
           "queued head has unresolved ownership or start evidence; requires reconciliation"}

        [[_seq, "running", _, _]] ->
          nil

        [] ->
          nil

        _ ->
          raise DB.Error, message: "queued claim head has unresolved prior claim effects"
      end
    end)
  end

  defp claim_expected(db, session_key, owner, retry_target, expected_seq, provider_accounts_enabled) do
    recovery_principal =
      case retry_target && retry_target[:principal] do
        {kind, id} -> "#{kind}:#{id}"
        _ -> nil
      end

    now = System.system_time(:millisecond)
    owner_lease = "ol_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    result =
      DB.transaction_then(
        db,
        fn txn ->
          hold = claim_hold_in_txn(txn, session_key)

          cond do
            retry_target && not matching_claim_hold?(hold, retry_target) ->
              {:claim_stale, %{reason: "held claim changed or its diagnostic is unreadable"}}

            hold && is_nil(retry_target) ->
              {:claim_refused, hold}

            hold && hold.requiresReconciliation && not queued_claim_clear_in_txn?(txn, hold.seq) ->
              {:claim_refused, hold}

            true ->
              running =
                Txn.q(
                  txn,
                  "SELECT seq FROM turns WHERE sessionKey = ?1 AND status = 'running' " <>
                    "AND status IN ('queued','running') LIMIT 1",
                  [session_key]
                )

              case running do
                [_ | _] ->
                  :busy

                [] ->
                  route = claim_account_route(txn, session_key, provider_accounts_enabled)

                  route =
                    if provider_accounts_enabled and route != :held do
                      account_id =
                        case route do
                          {id, _slot, _signed_in_at} -> id
                          :legacy -> nil
                        end

                      if Tightbeam.AccountSelectionReads.replay_claim_allowed?(
                           txn,
                           expected_seq,
                           account_id
                         ),
                        do: route,
                        else: :held
                    else
                      route
                    end

                  selected_mind =
                    case Txn.q(
                           txn,
                           """
                           SELECT model, thinkingLevel, modelContext, harness, provider
                           FROM sessions WHERE sessionKey = ?1
                           """,
                           [session_key]
                         ) do
                      [[model, effort, context, harness, provider]] ->
                        {model, effort, context, harness, provider}

                      [] ->
                        {nil, nil, nil, nil, nil}
                    end

                  # The redundant IN term lets SQLite use the partial index
                  # `turns_pending`; without it the lookup walks every turn the
                  # session ever had, in the writer, at every turn end.
                  Txn.q(
                    txn,
                    """
                      UPDATE turns
                      SET status = 'running', owner = ?2, startedAt = ?3,
                          model = ?4, harness = ?5, thinkingLevel = ?6, modelContext = ?7,
                          provider = ?10
                      WHERE seq = (SELECT t.seq FROM turns AS t
                                   WHERE t.sessionKey = ?1 AND t.status = 'queued'
                                     AND t.status IN ('queued','running')
                                     AND EXISTS (
                                       SELECT 1 FROM sessions AS s
                                       WHERE s.sessionKey = t.sessionKey AND s.state = 'active'
                                     )
                                   ORDER BY seq LIMIT 1)
                        AND status = 'queued' AND seq = ?8 AND ?9 = 1
                    """,
                    [
                      session_key,
                      owner,
                      now,
                      elem(selected_mind, 0),
                      elem(selected_mind, 3),
                      elem(selected_mind, 1),
                      elem(selected_mind, 2),
                      expected_seq,
                      if(route == :held, do: 0, else: 1),
                      elem(selected_mind, 4)
                    ]
                  )

                  if Txn.changes(txn) == 1 do
                    [
                      [
                        seq,
                        message_id,
                        origin,
                        prompt,
                        wake_id,
                        trigger_source,
                        assignment_id,
                        job_ref,
                        request_ref
                      ]
                    ] =
                      Txn.q(
                        txn,
                        """
                          SELECT seq, messageId, origin, prompt, wakeId, triggerSource, assignmentId,
                                 jobRef, requestRef FROM turns
                          WHERE sessionKey = ?1 AND status = 'running'
                            AND status IN ('queued','running')
                        """,
                        [session_key]
                      )

                    if is_tuple(route) do
                      {account_id, _slot, _signed_in_at} = route
                      Txn.q(txn, "UPDATE turns SET accountId = ?2 WHERE seq = ?1", [seq, account_id])
                      ledger_callback(:claim_account_trial, [txn, account_id, seq])
                    end

                    decorated_prompt =
                      ledger_callback(:decorate_prompt, [txn, wake_id, prompt])

                    if decorated_prompt != prompt do
                      Txn.q(txn, "UPDATE turns SET prompt=?2 WHERE seq=?1", [
                        seq,
                        decorated_prompt
                      ])
                    end

                    prompt = decorated_prompt

                    TurnLifecycle.append_in_txn(txn, seq, %{
                      event_key: "claimed",
                      producer_event_id: "ledger:claimed",
                      kind: "claimed",
                      cause:
                        if(recovery_principal,
                          do: "resume-claim",
                          else: "session-lane:claim"
                        ),
                      principal: recovery_principal || "process:tightbeam",
                      owner_lease: owner_lease,
                      detail: %{v: 1, owner: owner},
                      at: now
                    })

                    if retry_target && retry_target[:principal] do
                      # This is a present recovery action, including for a turn
                      # predating the lifecycle epoch. Never fabricate its history.
                      Tightbeam.EventLog.append_event_in_txn(
                        txn,
                        "verb",
                        "resume-claim-committed",
                        recovery_principal,
                        session_key,
                        JSON.encode!(%{v: 1, turnSeq: seq, ownerLease: owner_lease}),
                        retry_target.principal,
                        now
                      )
                    end

                    if transition =
                         turn_row_commit_transition_in_txn(
                           txn,
                           seq,
                           "running_turn",
                           "queued",
                           "running",
                           "process:tightbeam"
                         ) do
                      DB.record_row_commit(txn, transition)
                    end

                    admit_assignment_start_in_txn(txn, seq)

                    if hold do
                      Txn.q(txn, "UPDATE turns SET error=NULL WHERE seq=?1", [seq])
                    end

                    Publisher.turn_in_txn(txn, "turn.started", seq)
                    Org.sync_mechanical_status_in_txn(txn, session_key)

                    {:ok,
                     %{
                       seq: seq,
                       message_id: message_id,
                       origin: origin,
                       prompt: prompt,
                       wake_id: wake_id,
                       trigger_source: trigger_source,
                       assignment_id: assignment_id,
                       job_ref: job_ref,
                       request_ref: request_ref,
                       owner_lease: owner_lease
                     }
                     |> put_claim_account(route)}
                  else
                    no_claim(txn, session_key, expected_seq, route)
                  end
              end
          end
        end,
        fn txn, result ->
          Tightbeam.Wakes.row_commit_in_txn(txn, [])
          result
        end,
        data_kind: "row-commit-effects",
        rollback_receipt: true
      )

    case result do
      {:ok, outcome} ->
        outcome

      {:error, %DB.NotStarted{reason: reason}} ->
        {:error, reason}

      {:error, %DB.Overloaded{} = reason} ->
        {:error, reason}

      {:error, %DB.RolledBack{reason: reason, phase: phase}} ->
        case Tightbeam.ErrorDiagnostic.classified(reason) do
          %ClaimRejected{seq: ^expected_seq, reason: local} when phase == :callback ->
            park_claim(db, session_key, expected_seq, local)

          _ ->
            {:error, reason}
        end

      {:error, reason} ->
        reconcile_claim_outcome(db, session_key, expected_seq, owner, owner_lease, reason)
    end
  end

  defp reconcile_claim_outcome(db, session_key, seq, owner, lease, reason) do
    readback =
      DB.transaction(db, fn txn ->
        row =
          Txn.q(txn, "SELECT status,owner,startedAt FROM turns WHERE seq=?1 AND sessionKey=?2", [
            seq,
            session_key
          ])

        claims =
          Txn.q(
            txn,
            """
            SELECT ownerLease FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='claimed'
            UNION
            SELECT json_extract(payload,'$.ownerLease') FROM events
            WHERE sessionKey=?2 AND verb='resume-claim-committed'
              AND json_extract(payload,'$.turnSeq')=?1
            """,
            [seq, session_key]
          )

        case {row, claims} do
          {[["queued", nil, nil]], []} ->
            if Txn.q(
                 txn,
                 "SELECT seq FROM turns INDEXED BY turns_pending WHERE sessionKey=?1 AND status IN ('queued','running') ORDER BY seq LIMIT 1",
                 [session_key]
               ) == [[seq]], do: :not_committed, else: :changed

          {[["queued", _, _]], _} ->
            :inconclusive_head

          {[["running", ^owner, started]], [[^lease]]} when is_integer(started) ->
            diagnostic =
              Tightbeam.ErrorDiagnostic.redact_text(inspect(reason)) |> String.slice(0, 512)

            Txn.q(txn, "UPDATE turns SET error=?2 WHERE seq=?1", [
              seq,
              "claim response unconfirmed: " <> diagnostic
            ])

            :committed

          {[[status, _, _]], _}
          when status in ["delivered", "failed", "failed_unknown", "canceled"] ->
            :changed

          _ ->
            :unresolved
        end
      end)

    case readback do
      {:ok, :not_committed} ->
        case Tightbeam.ErrorDiagnostic.classified(reason) do
          %ClaimRejected{seq: ^seq, reason: local} -> park_claim(db, session_key, seq, local)
          _ -> {:error, reason}
        end

      {:ok, :inconclusive_head} ->
        park_claim(
          db,
          session_key,
          seq,
          %RuntimeError{message: "claim evidence requires reconciliation: " <> inspect(reason)},
          true
        )

      {:ok, :committed} ->
        {:claim_reconcile, seq}

      {:ok, :changed} ->
        {:claim_stale, %{reason: "claim outcome changed; no retry is authorized"}}

      {:ok, :unresolved} ->
        raise DB.Error,
          message:
            "claim outcome does not match its selected head and lease; no retry authorized: #{inspect(reason)}"

      {:error, fence_error} ->
        raise DB.Error,
          message:
            "claim reconciliation writer fence failed; no retry authorized: #{inspect(reason)}; #{inspect(fence_error)}"
    end
  end

  defp queued_claim_clear_in_txn?(txn, seq) do
    Txn.q(
      txn,
      "SELECT 1 FROM turns WHERE seq=?1 AND status='queued' AND owner IS NULL AND startedAt IS NULL",
      [seq]
    ) == [[1]] and
      Txn.q(
        txn,
        "SELECT 1 FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='claimed' LIMIT 1",
        [seq]
      ) == [] and
      Txn.q(
        txn,
        """
        SELECT 1 FROM events WHERE sessionKey=(SELECT sessionKey FROM turns WHERE seq=?1)
          AND verb='resume-claim-committed' AND json_extract(payload,'$.turnSeq')=?1 LIMIT 1
        """,
        [seq]
      ) == []
  end

  @doc "Read the present recovery receipt without crossing the lifecycle epoch."
  def claim_resume_receipt(db, session_key, seq) do
    DB.query(
      db,
      """
      SELECT t.status,t.error,e.principal FROM events e JOIN turns t
        ON t.seq=json_extract(e.payload,'$.turnSeq') AND t.sessionKey=e.sessionKey
      WHERE e.sessionKey=?1 AND e.verb='resume-claim-committed'
        AND json_extract(e.payload,'$.turnSeq')=?2 AND t.seq=?2 AND t.assignmentId IS NULL
      ORDER BY e.id DESC LIMIT 1
      """,
      [session_key, seq]
    )
  end

  def claim_hold(db, session_key) do
    {:ok, hold} = DB.transaction(db, &claim_hold_in_txn(&1, session_key))
    hold
  end

  defp matching_claim_hold?(
         %{seq: seq, assignmentId: assignment_id, readable: true},
         %{seq: seq, assignment_id: assignment_id}
       ),
       do: true

  defp matching_claim_hold?(_, _), do: false

  defp claim_hold_in_txn(txn, session_key) do
    case Txn.q(
           txn,
           "SELECT seq,error,assignmentId FROM turns WHERE sessionKey=?1 AND status='queued' AND status IN ('queued','running') ORDER BY seq LIMIT 1",
           [session_key]
         ) do
      [[seq, "claim-refused/" <> _ = encoded, assignment_id]] ->
        basic = %{
          seq: seq,
          sessionKey: session_key,
          assignmentId: assignment_id,
          recovery: if(is_nil(assignment_id), do: "resume-claim", else: "resume"),
          readable: false,
          requiresReconciliation: true,
          reason: "claim refusal diagnostic is unreadable; queued head remains held",
          since: nil
        }

        case encoded do
          @claim_hold_prefix <> body ->
            case JSON.decode(body) do
              {:ok, %{"reason" => reason, "since" => since} = data}
              when is_binary(reason) and byte_size(reason) > 0 and is_integer(since) and
                     since >= 0 ->
                reconciliation = Map.get(data, "requiresReconciliation", false)

                if is_boolean(reconciliation) do
                  %{
                    basic
                    | reason: String.slice(reason, 0, 512),
                      since: since,
                      readable: true,
                      requiresReconciliation: reconciliation
                  }
                else
                  basic
                end

              _ ->
                basic
            end

          _ ->
            basic
        end

      _ ->
        nil
    end
  end

  defp park_claim(db, session_key, seq, reason, reconciliation \\ false) do
    {:ok, hold} =
      DB.transaction(db, fn txn ->
        [[^seq, "queued"]] =
          Txn.q(
            txn,
            "SELECT seq,status FROM turns INDEXED BY turns_pending WHERE sessionKey=?1 AND status IN ('queued','running') ORDER BY seq LIMIT 1",
            [session_key]
          )

        previous = claim_hold_in_txn(txn, session_key)

        if reconciliation && previous && previous.requiresReconciliation do
          previous
        else
          [[original_error]] = Txn.q(txn, "SELECT error FROM turns WHERE seq=?1", [seq])

          original_error =
            case original_error do
              @claim_hold_prefix <> body ->
                case JSON.decode(body) do
                  {:ok, data} when is_map(data) ->
                    case Map.get(data, "previousDiagnostic", original_error) do
                      nil when reconciliation -> original_error
                      prior -> prior
                    end

                  _ ->
                    original_error
                end

              _ ->
                original_error
            end

          hold = %{
            reason:
              String.slice(
                Tightbeam.ErrorDiagnostic.redact_text(Exception.message(reason)),
                0,
                512
              ),
            since: System.system_time(:millisecond),
            requiresReconciliation: reconciliation,
            previousDiagnostic: original_error
          }

          Txn.q(txn, "UPDATE turns SET error=?2 WHERE seq=?1 AND status='queued'", [
            seq,
            @claim_hold_prefix <> JSON.encode!(hold)
          ])

          1 = Txn.changes(txn)
          claim_hold_in_txn(txn, session_key)
        end
      end)

    {:claim_refused, hold}
  end

  defp claim_account_route(_txn, _session_key, false), do: :legacy

  defp claim_account_route(txn, session_key, true) do
    # A pinned session runs on its pinned account; others on the serving one.
    account_column = Tightbeam.SessionAccountPins.effective_sql("sessions", "serving.accountId")

    {trial_seq, trial_join} =
      case Txn.q(
             txn,
             "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='account_reset_trials'"
           ) do
        [[1]] ->
          {"trial.firstTurnSeq",
           "LEFT JOIN account_reset_trials AS trial ON trial.accountId = account.id"}

        [] ->
          {"NULL", ""}
      end

    case Txn.q(
           txn,
           """
           SELECT #{account_column}, account.slot, account.signedInAt, account.loginState,
                  account.enabled, #{trial_seq}, sessions.harness, sessions.host
           FROM sessions LEFT JOIN account_serving AS serving
             ON sessions.harness = serving.harness AND sessions.host = serving.host
           LEFT JOIN provider_accounts AS account ON account.id = #{account_column}
           #{trial_join}
           WHERE sessions.sessionKey = ?1
             AND (serving.harness IS NOT NULL OR #{account_column} IS NOT NULL)
           """,
           [session_key]
         ) do
      [[id, slot, signed_in_at, "signed_in", 1, nil, harness, host]]
      when is_binary(id) and is_binary(slot) ->
        if Tightbeam.HarnessRouteCustody.turn_parked_in_txn?(txn, {harness, slot, host}),
          do: :held,
          else: {id, slot, signed_in_at}

      [] ->
        :legacy

      _ ->
        :held
    end
  end

  defp put_claim_account(turn, {id, slot, signed_in_at}),
    do: Map.merge(turn, %{account_id: id, account_slot: slot, account_signed_in_at: signed_in_at})

  defp put_claim_account(turn, _route), do: turn

  @doc """
  Cancel one queued turn. A winning cancel hands the turn to the lane
  manager's terminal publication at commit.
  """
  @spec cancel_queued_in_txn(Txn.t(), integer(), String.t()) :: boolean()
  def cancel_queued_in_txn(%Txn{} = txn, seq, reason)
      when is_integer(seq) and is_binary(reason) do
    transition = turn_terminal_transition_in_txn(txn, seq, "queued", "canceled")

    Txn.q(
      txn,
      "UPDATE turns SET status='canceled',endedAt=?2,error=?3 WHERE seq=?1 AND status='queued'",
      [seq, System.system_time(:millisecond), "queued-message-suppressed: " <> reason]
    )

    won = Txn.changes(txn) == 1

    if won do
      Tightbeam.LaneManager.publish_terminals_in_txn(txn, [seq])

      end_turns_in_txn(
        txn,
        [seq],
        "canceled",
        :queued_suppression,
        transitions: [transition],
        cause: "queued-message-suppressed"
      )
    end

    won
  end

  defp no_claim(%Txn{} = txn, session_key, expected_seq, route) do
    case Txn.q(
           txn,
           """
           SELECT t.seq, s.state FROM turns AS t
           LEFT JOIN sessions AS s ON s.sessionKey = t.sessionKey
           WHERE t.sessionKey = ?1 AND t.status = 'queued'
             AND t.status IN ('queued','running')
           ORDER BY t.seq LIMIT 1
           """,
           [session_key]
         ) do
      [[seq, "active"]] when seq != expected_seq ->
        # The candidate and its account replay check belong to the old head.
        :claim_head_changed

      _ when route == :held ->
        :held

      [] ->
        :none

      [[_seq, nil]] ->
        {:unclaimable, :no_session}

      [[_seq, "retired"]] ->
        {:unclaimable, :session_retired}

      [[_seq, state]] ->
        # An eligible, unchanged head should have matched the UPDATE in this
        # transaction. Keep the diagnostic for a genuine invariant violation.
        Logger.error(
          "claim_next: #{session_key} is #{state} with queued work that the claim " <>
            "UPDATE did not match, in one transaction — reporting :none, but this " <>
            "is an invariant violation, not an idle queue"
        )

        :none
    end
  end

  @doc """
  Age a session's queued turns into `failed` under a named cause — the backstop
  for work no claim can ever reach. Returns the seqs transitioned. They carry
  `endedAt` with no `publishedAt`, and the commit hands them to the lane
  manager, which publishes them like any other terminal.

  The CAUSE is a predicate of the UPDATE, not a fact sampled beforehand. The
  diagnosis in `claim_next/3` and the failure here are separate transactions, so
  a session created in between would otherwise see its now-claimable turn forced
  to `failed` on the strength of a reading that had already expired. Deciding
  and acting in one statement is what makes that window unrepresentable.

  The seqs come from `RETURNING` for the same reason. Re-reading them afterwards
  identifies rows by the error string this function itself wrote, so a session
  aged twice reports its first batch again as newly aged — the statement that
  did the work is the only thing that knows what it did.
  """
  @spec fail_unclaimable(db(), String.t(), unclaimable()) :: [integer()]
  def fail_unclaimable(db \\ Tightbeam.DB, session_key, reason) do
    {:ok, result} =
      DB.transaction_then(
        db,
        fn txn ->
          candidates =
            Txn.q(
              txn,
              """
              SELECT seq FROM turns
              WHERE sessionKey=?1 AND status='queued'
                AND NOT EXISTS (
                  SELECT 1 FROM sessions AS s
                  WHERE s.sessionKey=?1 AND s.state='active'
                )
              ORDER BY seq
              """,
              [session_key]
            )

          transitions =
            candidates
            |> Enum.map(fn [seq] ->
              turn_terminal_transition_in_txn(txn, seq, "queued", "failed")
            end)
            |> Enum.reject(&is_nil/1)

          seqs =
            txn
            |> Txn.q(
              """
              UPDATE turns SET status = 'failed', endedAt = ?2, error = ?3
              WHERE sessionKey = ?1 AND status = 'queued'
                AND NOT EXISTS (
                  SELECT 1 FROM sessions AS s
                  WHERE s.sessionKey = ?1 AND s.state = 'active'
                )
              RETURNING seq
              """,
              [session_key, System.system_time(:millisecond), unclaimable_error(reason)]
            )
            |> Enum.map(&hd/1)
            |> Enum.sort()

          Tightbeam.LaneManager.publish_terminals_in_txn(txn, seqs)

          end_turns_in_txn(
            txn,
            seqs,
            "failed",
            :unclaimable,
            transitions: transitions,
            session_keys: [session_key],
            cause: "unclaimable:#{reason}"
          )

          route_publications =
            seqs
            |> Enum.map(fn seq ->
              HarnessHealth.settle_other_route_in_txn(
                txn,
                seq,
                "target_retired",
                System.system_time(:millisecond)
              )
            end)
            |> Enum.reject(&is_nil/1)

          {seqs, route_publications}
        end,
        fn txn, result ->
          Tightbeam.Wakes.row_commit_in_txn(txn, [])
          result
        end,
        data_kind: "row-commit-effects"
      )

    {seqs, _route_publications} = result

    seqs
  end

  defp unclaimable_error(:no_session),
    do: "unclaimable: no session row exists for this turn's sessionKey"

  defp unclaimable_error(:session_retired),
    do: "unclaimable: the session retired before this turn was claimed"

  defp ledger_callback!(name) do
    :tightbeam
    |> Application.get_env(:ledger_callbacks, @default_callbacks)
    |> Keyword.fetch!(name)
  end

  @doc false
  @spec measure_finish(db(), (-> {boolean(), result})) :: result when result: var
  def measure_finish(db \\ Tightbeam.DB, finish) when is_function(finish, 0) do
    {measurer, measure} = ledger_callback!(:measure_finish)
    ref = make_ref()

    try do
      apply(measurer, measure, [
        db,
        fn ->
          {won, result} = finish.()
          Process.put(ref, result)
          won == true
        end
      ])

      Process.get(ref)
    after
      Process.delete(ref)
    end
  end

  @doc """
  Exactly-one durable terminal transition (CAS). Returns :ok if this caller
  won the transition, :already_terminal otherwise.
  """
  @spec finish(db(), integer(), terminal(), String.t() | nil) :: :ok | :already_terminal
  def finish(db \\ Tightbeam.DB, seq, terminal, error \\ nil, opts \\ [])
      when terminal in ~w(delivered canceled failed failed_unknown) do
    won =
      measure_finish(db, fn ->
        {:ok, won} =
          DB.transaction_then(
            db,
            fn txn -> finish_in_txn(txn, seq, terminal, error, opts) end,
            fn txn, won ->
              Tightbeam.Wakes.row_commit_in_txn(txn, [])
              won
            end,
            data_kind: "row-commit-effects"
          )

        {won, won}
      end)

    if won, do: :ok, else: :already_terminal
  end

  @doc "Terminal transition inside the caller's transaction."
  @spec finish_in_txn(Txn.t(), integer(), terminal(), String.t() | nil) :: boolean()
  def finish_in_txn(%Txn{} = txn, seq, terminal, error \\ nil, opts \\ [])
      when terminal in ~w(delivered canceled failed failed_unknown) do
    evidence = Keyword.get(opts, :prewrite_evidence)

    if not is_nil(evidence) and
         Txn.q(txn, "SELECT 1 FROM turns WHERE seq=?1 AND status='running'", [seq]) == [[1]] do
      unless terminal == "failed",
        do: raise(ArgumentError, "prewrite refusal requires a failed terminal")

      :ok =
        Tightbeam.NoticeSubmission.assert_owner_in_txn!(
          txn,
          seq,
          Keyword.get(opts, :owner_lease),
          evidence,
          "running"
        )
    end

    now = System.system_time(:millisecond)
    transition = turn_terminal_transition_in_txn(txn, seq, "running", terminal)
    restoration_lease = if evidence, do: Keyword.get(opts, :owner_lease), else: nil

    Txn.q(
      txn,
      """
      UPDATE turns SET status = ?2, endedAt = ?3, error = ?4
      WHERE seq = ?1 AND status = 'running'
        AND (?5 IS NULL OR EXISTS (
          SELECT 1 FROM turn_lifecycle_events c
          WHERE c.turnSeq=turns.seq AND c.kind='claimed' AND c.ownerLease=?5))
      """,
      [seq, terminal, now, error, restoration_lease]
    )

    won = Txn.changes(txn) == 1

    if won do
      end_turns_in_txn(
        txn,
        [seq],
        terminal,
        :normal_finish,
        [transitions: [transition], settled_at: now] ++ opts
      )
    end

    won
  end

  @doc false
  def turn_terminal_transition_in_txn(txn, seq, old_status, terminal) do
    case Txn.q(
           txn,
           """
           SELECT t.wakeId, t.origin, t.assignmentId, a.workItemId, s.ownerUserId
           FROM turns t
           JOIN sessions s ON s.sessionKey=t.sessionKey
           LEFT JOIN assignments a ON a.id=t.assignmentId
           WHERE t.seq=?1 AND t.status=?2
           """,
           [seq, old_status]
         ) do
      [[wake_id, origin, assignment_id, work_item_id, owner_user_id]] ->
        %{
          verb: if(is_binary(wake_id), do: "wake", else: "post"),
          domain: "turn",
          row_id: seq,
          owner_user_id: owner_user_id,
          principal: origin,
          bindings: %{assignmentId: assignment_id, workItemId: work_item_id},
          field: %{name: "status", old: old_status, new: terminal}
        }

      [] ->
        nil
    end
  end

  defp turn_row_commit_transition_in_txn(
         txn,
         seq,
         domain,
         old_status,
         new_status,
         principal
       ) do
    # The runtime consumes this transient event after commit and recomputes its
    # queue or session facts from the durable row.
    case Txn.q(
           txn,
           """
           SELECT t.sessionKey,t.wakeId,t.origin,t.assignmentId,a.workItemId,s.ownerUserId
           FROM turns t
           JOIN sessions s ON s.sessionKey=t.sessionKey
           LEFT JOIN assignments a ON a.id=t.assignmentId
           WHERE t.seq=?1 AND t.status=?2
           """,
           [seq, new_status]
         ) do
      [[session_key, wake_id, origin, assignment_id, work_item_id, owner_user_id]] ->
        %{
          verb: if(is_binary(wake_id), do: "wake", else: "post"),
          domain: domain,
          row_id: seq,
          owner_user_id: owner_user_id,
          principal: principal,
          bindings: %{
            sessionKey: session_key,
            callerOrigin: origin,
            assignmentId: assignment_id,
            workItemId: work_item_id
          },
          field: %{name: "status", old: old_status, new: new_status}
        }

      [] ->
        nil
    end
  end

  @doc """
  Cancel every queued turn when a session retires, inside the retire transaction.

  Invariant (newly minted): a retired session can never execute, so its queued
  turns are canceled, not failed; this is the single drain point for every retire.
  The commit hands the drained seqs to the lane manager, which publishes them;
  rows left unpublished by a crash are published by its startup pass.
  """
  @spec drain_queued_for_retire_in_txn(Txn.t(), String.t(), String.t()) :: [integer()]
  def drain_queued_for_retire_in_txn(%Txn{} = txn, session_key, reason) do
    rows =
      Txn.q(
        txn,
        "SELECT seq FROM turns WHERE sessionKey = ?1 AND status = 'queued' ORDER BY seq",
        [session_key]
      )

    transitions =
      rows
      |> Enum.map(fn [seq] -> turn_terminal_transition_in_txn(txn, seq, "queued", "canceled") end)
      |> Enum.reject(&is_nil/1)

    Txn.q(
      txn,
      """
      UPDATE turns SET status = 'canceled', endedAt = ?2, error = ?3
      WHERE sessionKey = ?1 AND status = 'queued'
      """,
      [session_key, System.system_time(:millisecond), reason]
    )

    seqs = Enum.map(rows, &hd/1)
    Tightbeam.LaneManager.publish_terminals_in_txn(txn, seqs)

    end_turns_in_txn(
      txn,
      seqs,
      "canceled",
      :retirement_drain,
      transitions: transitions,
      session_keys: [session_key],
      cause: "session-retired"
    )

    seqs
  end

  @doc """
  Boot/periodic recovery: every running turn has UNKNOWN outcome → terminal
  failed_unknown (never auto-retried; tools may have executed). Returns the
  seqs transitioned, for exactly-one terminal publication by the caller.
  """
  @spec recover_running(db()) :: [integer()]
  def recover_running(db \\ Tightbeam.DB) do
    recover_running_where(db, "1=1", [], false)
  end

  @doc "Recover abandoned running turns for one replacement lane."
  @spec recover_running_for_session(db(), String.t(), String.t()) :: [integer()]
  def recover_running_for_session(db \\ Tightbeam.DB, session_key, replacement_owner) do
    recover_running_for_session(db, session_key, replacement_owner, [])
  end

  @doc false
  def recover_running_for_session(db, session_key, replacement_owner, opts) do
    recover_running_where(
      db,
      "sessionKey = ?1 AND (owner IS NULL OR owner <> ?2)",
      [session_key, replacement_owner],
      Keyword.get(opts, :retry_interrupted, false),
      Keyword.get(opts, :publish_to),
      Keyword.get(opts, :raise_refusal, false)
    )
  end

  # `publish_to` names a lane manager that publishes the recovered turns. The
  # handoff rides the recovery's own COMMIT, so a reply lost after the commit
  # cannot lose it.
  defp recover_running_where(
         db,
         predicate,
         predicate_params,
         retry_interrupted_notices?,
         publish_to \\ nil,
         raise_refusal? \\ false
       ) do
    {:ok, rows} = DB.query(db, recover_running_rows_sql(predicate), predicate_params)

    Enum.flat_map(rows, fn [seq, _session] ->
      try do
        recover_running_turn(db, "seq = ?1", [seq], retry_interrupted_notices?, publish_to)
      rescue
        error ->
          # A caller that retries (the lane repair) asks for the failure to be
          # raised rather than read as "nothing to recover": a refusal or a
          # rollback leaves the turn running, and a lost reply after a commit
          # is found settled on the next attempt.
          if raise_refusal?, do: reraise(error, __STACKTRACE__)

          Logger.warning(
            "turn #{seq} recovery unresolved: #{Tightbeam.ErrorDiagnostic.log_summary(:error, error)}"
          )

          []
      end
    end)
  end

  defp recover_running_turn(
         db,
         predicate,
         predicate_params,
         retry_interrupted_notices?,
         publish_to
       ) do
    now = System.system_time(:millisecond)

    {:ok, {seqs, publications}} =
      DB.transaction_then(
        db,
        fn txn ->
          update_predicate = shift_sql_params(predicate)

          rows =
            Txn.q(
              txn,
              recover_running_rows_sql(predicate),
              predicate_params
            )

          seqs = Enum.map(rows, fn [seq, _session_key] -> seq end)

          if publish_to != nil,
            do: Tightbeam.LaneManager.publish_terminals_in_txn(txn, seqs, publish_to)

          transitions =
            Enum.map(seqs, &turn_terminal_transition_in_txn(txn, &1, "running", "failed_unknown"))

          Txn.q(
            txn,
            """
              UPDATE turns SET status = 'failed_unknown', endedAt = ?1,
                               error = COALESCE(error, 'interrupted: outcome unknown')
              WHERE status = 'running' AND status IN ('queued','running')
                AND #{update_predicate}
            """,
            [now | predicate_params]
          )

          publications =
            end_turns_in_txn(
              txn,
              seqs,
              "failed_unknown",
              :interrupted_recovery,
              transitions: transitions,
              session_keys: rows |> Enum.map(fn [_seq, key] -> key end) |> Enum.uniq(),
              settled_at: now,
              cause: "boot-recovery",
              retry_interrupted: retry_interrupted_notices?
            )

          {seqs, publications}
        end,
        fn txn, result ->
          Tightbeam.Wakes.row_commit_in_txn(txn, [])
          result
        end,
        data_kind: "row-commit-effects"
      )

    Enum.each(publications, fn publication ->
      cond do
        is_function(publication, 0) -> publication.()
        true -> :ok
      end
    end)

    seqs
  end

  @doc false
  def recover_running_rows_sql(predicate) do
    "SELECT seq, sessionKey FROM turns WHERE status = 'running' " <>
      "AND status IN ('queued','running') AND " <> predicate
  end

  defp shift_sql_params(sql) do
    Regex.replace(~r/\?(\d+)/, sql, fn _, index ->
      "?" <> Integer.to_string(String.to_integer(index) + 1)
    end)
  end

  @doc "Check a committed stranded-clear idempotency result without changing state."
  @spec clear_attempt(db(), String.t(), integer(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :idempotency_conflict | term()} | :none
  def clear_attempt(db \\ Tightbeam.DB, session_key, seq, reason, idempotency_key) do
    fingerprint = clear_fingerprint(session_key, seq, reason)

    case DB.query(
           db,
           "SELECT turnSeq, requestFingerprint FROM turn_clear_attempts WHERE sessionKey=?1 AND idempotencyKey=?2",
           [session_key, idempotency_key]
         ) do
      {:ok, [[^seq, ^fingerprint]]} ->
        {:ok, %{seq: seq, replayed: true}}

      {:ok, [[_other_seq, _other_fingerprint]]} ->
        {:error, :idempotency_conflict}

      {:ok, []} ->
        :none

      {:error, reason} ->
        {:error, {:storage, reason}}
    end
  end

  @doc "Clear an abandoned running turn without contacting its provider."
  @spec clear_stranded(db(), String.t(), integer(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def clear_stranded(db \\ Tightbeam.DB, session_key, seq, reason, idempotency_key, principal) do
    result =
      DB.transaction_then(
        db,
        fn txn ->
          clear_stranded_in_txn(
            txn,
            session_key,
            seq,
            reason,
            idempotency_key,
            principal
          )
        end,
        fn txn, result ->
          Tightbeam.Wakes.row_commit_in_txn(txn, [])
          result
        end,
        data_kind: "row-commit-effects"
      )

    case result do
      {:ok, {:ok, %{publications: publications} = detail}} ->
        Enum.each(publications, fn publication ->
          cond do
            is_function(publication, 0) -> publication.()
            true -> :ok
          end
        end)

        {:ok, Map.delete(detail, :publications)}

      {:ok, {:error, reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, {:storage, reason}}
    end
  end

  @doc "Clear one running row inside the caller's transaction."
  @spec clear_stranded_in_txn(Txn.t(), String.t(), integer(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def clear_stranded_in_txn(%Txn{} = txn, session_key, seq, reason, idempotency_key, principal) do
    fingerprint = clear_fingerprint(session_key, seq, reason)

    case Txn.q(
           txn,
           "SELECT turnSeq, requestFingerprint FROM turn_clear_attempts WHERE sessionKey=?1 AND idempotencyKey=?2",
           [session_key, idempotency_key]
         ) do
      [[^seq, ^fingerprint]] ->
        {:ok, %{seq: seq, replayed: true, publications: []}}

      [[_other_seq, _other_fingerprint]] ->
        {:error, :idempotency_conflict}

      [] ->
        case Txn.q(
               txn,
               "SELECT messageId,status FROM turns WHERE seq=?1 AND sessionKey=?2",
               [seq, session_key]
             ) do
          [[message_id, "running"]] ->
            transition = turn_terminal_transition_in_txn(txn, seq, "running", "failed_unknown")

            clear_error = "operator cleared stranded turn: " <> reason

            Txn.q(
              txn,
              "UPDATE turns SET status='failed_unknown',endedAt=?3,error=?4 WHERE seq=?1 AND sessionKey=?2 AND status='running'",
              [
                seq,
                session_key,
                System.system_time(:millisecond),
                clear_error
              ]
            )

            if Txn.changes(txn) == 1 do
              end_turns_in_txn(
                txn,
                [seq],
                "failed_unknown",
                :clear_stranded,
                transitions: [transition],
                session_keys: [session_key],
                cause: "operator:clear-stranded",
                principal: principal
              )

              health_publication =
                HarnessHealth.observe_terminal_in_txn(
                  txn,
                  seq,
                  "interrupted-outcome-unknown",
                  "operator cleared a stranded turn; outcome unknown",
                  principal
                )

              route_publication =
                HarnessHealth.settle_other_route_in_txn(
                  txn,
                  seq,
                  "failed_unknown",
                  System.system_time(:millisecond)
                )

              Tightbeam.EventLog.lifecycle_in_txn(
                txn,
                "stranded_turn_cleared",
                "#{session_key}:#{seq}",
                "principal=#{principal} idempotency=#{fingerprint}"
              )

              Txn.q(
                txn,
                "INSERT INTO turn_clear_attempts(sessionKey,idempotencyKey,turnSeq,requestFingerprint,principal,createdAt) VALUES(?1,?2,?3,?4,?5,?6)",
                [
                  session_key,
                  idempotency_key,
                  seq,
                  fingerprint,
                  principal,
                  System.system_time(:millisecond)
                ]
              )

              {:ok,
               %{
                 seq: seq,
                 message_id: message_id,
                 error: clear_error,
                 replayed: false,
                 publications: [health_publication, route_publication]
               }}
            else
              {:error, :not_running}
            end

          [[_message_id, _status]] ->
            {:error, :not_running}

          [] ->
            {:error, :not_found}
        end
    end
  end

  defp clear_fingerprint(session_key, seq, reason) do
    :crypto.hash(:sha256, JSON.encode!([session_key, seq, reason]))
    |> Base.encode16(case: :lower)
  end

  @doc "Sessions with pending work — the Reconciler's feed (liveness scan)."
  @spec pending_sessions(db()) :: [String.t()]
  def pending_sessions(db \\ Tightbeam.DB) do
    {:ok, rows} =
      DB.query(db, "SELECT DISTINCT sessionKey FROM turns WHERE status IN ('queued','running')")

    Enum.map(rows, fn [k] -> k end)
  end

  @doc "Count queued or running turns for a session."
  @spec pending_count(db(), String.t()) :: non_neg_integer()
  def pending_count(db \\ Tightbeam.DB, session_key) do
    {:ok, [[count]]} =
      DB.query(
        db,
        "SELECT count(*) FROM turns WHERE sessionKey = ?1 AND status IN ('queued','running')",
        [session_key]
      )

    count
  end

  @doc """
  Is a turn RUNNING for this session — started and not yet terminal?

  `claim_next/3` sets `status = 'running'` and `startedAt` in one UPDATE, so this
  single predicate IS that conjunction, and it is the same line the smoke's
  isolation check reads (`Tightbeam.ClientE2E.Substrate.running_by_session/1`).
  Deliberately not `pending_count/2`, which counts queued turns too.
  """
  @spec running?(db(), String.t()) :: boolean()
  def running?(db \\ Tightbeam.DB, session_key) do
    {:ok, [[count]]} =
      DB.query(
        db,
        "SELECT count(*) FROM turns WHERE sessionKey = ?1 AND status = 'running' " <>
          "AND status IN ('queued','running')",
        [session_key]
      )

    count > 0
  end

  @doc "Newest terminal turn sequence for a session, or nil."
  @spec last_terminal_seq(db(), String.t()) :: integer() | nil
  def last_terminal_seq(db \\ Tightbeam.DB, session_key) do
    {:ok, [[seq]]} =
      DB.query(
        db,
        "SELECT max(seq) FROM turns WHERE sessionKey = ?1 AND status IN ('delivered','canceled','failed','failed_unknown')",
        [session_key]
      )

    seq
  end

  @doc """
  The `messages.id` of a session's running turn, or nil when none is running.

  The lane serializes a session to at most one running turn, so there is never a
  choice to make here. What this is NOT is proof that the running turn fired the
  caller: the request carries no turn identity, so this is CONCURRENCY in exactly
  the sense core-causality-fixes-v1 §C1 names — a separate request on the same
  session token while a turn runs reads that turn, and a request arriving after a
  cancel (which terminalizes before the kill) reads none. Callers record the
  answer under a label that says so.
  """
  @spec running_turn_message_id(db(), String.t()) :: String.t() | nil
  def running_turn_message_id(db \\ Tightbeam.DB, session_key) do
    {:ok, rows} =
      DB.query(db, running_turn_message_id_sql(), [session_key])

    case rows do
      [[message_id]] -> message_id
      [] -> nil
    end
  end

  @doc false
  def running_turn_message_id_sql do
    "SELECT messageId FROM turns WHERE sessionKey = ?1 AND status = 'running' " <>
      "AND status IN ('queued','running') LIMIT 1"
  end

  @doc false
  # `+seq` keeps ORDER BY from steering the planner off turns_unpublished and
  # onto a full scan of turns in rowid order; the sort is over the few
  # unpublished rows.
  def unpublished_terminals_sql do
    """
    SELECT seq, sessionKey, messageId, status, error, endedAt FROM turns
    WHERE endedAt IS NOT NULL AND publishedAt IS NULL ORDER BY +seq
    """
  end

  @doc "Terminal rows not yet published (at-least-once publication feed)."
  @spec unpublished_terminals(db()) :: [map()]
  def unpublished_terminals(db \\ Tightbeam.DB) do
    {:ok, rows} = DB.query(db, unpublished_terminals_sql())

    Enum.map(rows, fn [seq, sk, mid, status, error, ended_at] ->
      %{
        seq: seq,
        session_key: sk,
        message_id: mid,
        status: status,
        error: error,
        ended_at: ended_at
      }
    end)
  end

  @spec mark_published(db(), integer()) :: :ok
  def mark_published(db \\ Tightbeam.DB, seq) do
    now = System.system_time(:millisecond)
    {:ok, _} = DB.query(db, "UPDATE turns SET publishedAt = ?2 WHERE seq = ?1", [seq, now])
    :ok
  end

  @doc "Stamp the adapter generation selected for a running turn."
  @spec stamp_adapter(db(), integer(), non_neg_integer()) :: :ok
  def stamp_adapter(db \\ Tightbeam.DB, seq, generation) do
    {:ok, _} =
      DB.query(db, "UPDATE turns SET adapterGen = ?2 WHERE seq = ?1 AND status = 'running'", [
        seq,
        generation
      ])

    :ok
  end

  @doc false
  # Run the follow-ups only for turns whose terminal update won. The order
  # preserves each transition's row reactions and publication order. For a
  # batch, each step runs for every turn before the next step starts.
  def end_turns_in_txn(_txn, [], _terminal, _kind, _opts), do: []

  def end_turns_in_txn(%Txn{} = txn, seqs, terminal, kind, opts) do
    Enum.each(seqs, &record_tool_coverage_in_txn(txn, &1))

    run = fn
      :history ->
        Enum.each(seqs, &append_terminal_in_txn(txn, &1, terminal, opts))
        []

      :work_item_followthrough ->
        Enum.each(seqs, fn seq ->
          Tightbeam.RowReactions.work_item_terminal_in_txn(txn, seq, terminal, opts[:work_outcome])
        end)

        []

      :stale_settlement_history ->
        event = Keyword.fetch!(opts, :stale_settlement_event)
        Enum.each(seqs, &append_stale_settlement_terminal_in_txn(txn, &1, terminal, event))
        []

      :row_commit ->
        opts
        |> Keyword.fetch!(:transitions)
        |> Enum.each(fn transition ->
          if transition, do: DB.record_row_commit(txn, transition)
        end)

        []

      :publish ->
        Enum.each(seqs, &Publisher.turn_in_txn(txn, "turn.ended", &1))
        []

      :session_status ->
        session_keys =
          Keyword.get_lazy(opts, :session_keys, fn ->
            for seq <- seqs,
                [session_key] <- Txn.q(txn, "SELECT sessionKey FROM turns WHERE seq=?1", [seq]),
                do: session_key
          end)

        Enum.each(session_keys, &Org.sync_mechanical_status_in_txn(txn, &1))
        []

      :retired_session_status ->
        # A drain can be called before an active session is retired. Only
        # correct the public status once the retirement state has been set.
        for session_key <- Keyword.fetch!(opts, :session_keys),
            %{state: "retired"} <- [Org.get_in_txn(txn, session_key)] do
          Org.sync_mechanical_status_in_txn(txn, session_key)
        end

        []

      :recovery_notice ->
        Enum.each(seqs, fn seq ->
          at = Keyword.get_lazy(opts, :settled_at, fn -> System.system_time(:millisecond) end)

          Tightbeam.HarnessRecoveryNotice.settle_turn_in_txn(txn, seq, terminal, at,
            prompt_received: opts[:work_outcome] == :did_not_perform,
            retry_interrupted: Keyword.get(opts, :retry_interrupted, false)
          )
        end)

        []

      :interrupted_health ->
        interrupted_health_in_txn(txn, seqs, terminal, Keyword.fetch!(opts, :settled_at))
    end

    Enum.flat_map(terminal_effects(kind), fn effect ->
      Txn.side_record(txn, "turn end #{effect}", fn -> run.(effect) end) || []
    end)
  end

  # The tool calls this turn started and had not ended when it ended, read from
  # committed rows. Written once; a later tool.ended is still exact evidence.
  # A failed snapshot never stops the turn from ending: its own savepoint is
  # rolled back and the column stays null, which reads as no record.
  defp record_tool_coverage_in_txn(txn, seq) do
    :ok = Txn.exec(txn, "SAVEPOINT tool_coverage")

    try do
      Txn.q(
        txn,
        """
        UPDATE turns SET toolCoverage = json_object('v', 1, 'openCalls', json(COALESCE((
          SELECT json_group_array(harnessToolCallId) FROM (
            SELECT c.harnessToolCallId FROM tool_calls c
            WHERE c.turnSeq = turns.seq AND c.sessionKey = turns.sessionKey
              AND c.status IN ('pending', 'in_progress')
            ORDER BY c.harnessToolCallId)), '[]')))
        WHERE seq = ?1 AND toolCoverage IS NULL
        """,
        [seq]
      )

      :ok = Txn.exec(txn, "RELEASE tool_coverage")
    rescue
      error ->
        :ok = Txn.exec(txn, "ROLLBACK TO tool_coverage")
        :ok = Txn.exec(txn, "RELEASE tool_coverage")

        Logger.error(
          "turn #{seq} tool coverage was not recorded: " <>
            Tightbeam.ErrorDiagnostic.safe_log_summary(error)
        )
    end
  end

  # These sequences preserve the established ordering of row reactions and
  # publications for each terminal transition.
  defp terminal_effects(:queued_suppression),
    do: [:history, :row_commit, :publish, :recovery_notice, :session_status]

  defp terminal_effects(:unclaimable),
    do: [:recovery_notice, :history, :row_commit, :publish, :session_status]

  defp terminal_effects(:normal_finish),
    do: [:row_commit, :history, :work_item_followthrough, :publish, :session_status, :recovery_notice]

  defp terminal_effects(:retirement_drain),
    do: [:row_commit, :recovery_notice, :history, :publish, :retired_session_status]

  defp terminal_effects(:interrupted_recovery),
    do: [:history, :recovery_notice, :interrupted_health, :publish, :session_status, :row_commit]

  defp terminal_effects(:clear_stranded),
    do: [:recovery_notice, :history, :row_commit, :publish, :session_status]

  defp terminal_effects(:stale_settlement),
    do: [:row_commit, :recovery_notice, :stale_settlement_history, :publish, :session_status]

  defp interrupted_health_in_txn(txn, seqs, terminal, at) do
    publications =
      Enum.map(seqs, fn seq ->
        HarnessHealth.observe_terminal_in_txn(
          txn,
          seq,
          "interrupted-outcome-unknown",
          "boot recovery interrupted the running turn; outcome unknown",
          "process:tightbeam"
        )
      end)

    route_publications =
      seqs
      |> Enum.map(&HarnessHealth.settle_other_route_in_txn(txn, &1, terminal, at))
      |> Enum.reject(&is_nil/1)

    publications ++ route_publications
  end

  defp append_stale_settlement_terminal_in_txn(txn, seq, terminal, event) do
    # Operator settlement records its own event before cleanup and does not
    # request another delivery of the Harklight discussion.
    TurnLifecycle.append_in_txn(txn, seq, %{
      event_key: "terminal:committed",
      producer_event_id: event.producer_event_id,
      kind: "terminal_committed",
      outcome: terminal,
      cause: "operator:stale-running-turn",
      principal: event.principal,
      detail: %{v: 1, status: terminal},
      at: event.at
    })

    Tightbeam.Ephemeral.retire_turn_in_txn(txn, seq)
    Tightbeam.PathNotes.terminal_in_txn(txn, seq)
  end

  defp ledger_callback(name, args) do
    {module, function} = ledger_callback!(name)
    apply(module, function, args)
  end

  defp append_terminal_in_txn(txn, seq, terminal, opts) do
    opts = Map.new(opts)
    detail = %{v: 1, status: terminal}

    if opts[:provider_accounts_enabled] == true or terminal == "failed_unknown" do
      ledger_callback(:finish_account_trial, [
        txn,
        seq,
        terminal,
        opts[:provider_accounts_enabled] == true,
        System.system_time(:millisecond)
      ])
    end

    detail =
      case Map.get(opts, :prewrite_evidence) do
        nil -> detail
        evidence -> Map.put(detail, :prewrite, evidence)
      end

    detail =
      case Map.get(opts, :work_outcome) do
        nil ->
          detail

        :did_not_perform ->
          Map.merge(detail, %{
            workOutcome: "did_not_perform",
            reason: "provider_refusal",
            promptDelivery: "delivered"
          })
      end

    Tightbeam.Ephemeral.retire_turn_in_txn(txn, seq)
    Tightbeam.PathNotes.terminal_in_txn(txn, seq)

    TurnLifecycle.append_in_txn(txn, seq, %{
      event_key: "terminal:committed",
      producer_event_id: "ledger:terminal:committed",
      kind: "terminal_committed",
      outcome: terminal,
      cause: Map.get(opts, :cause, "turn:#{seq}"),
      principal: Map.get(opts, :principal, "process:tightbeam"),
      owner_lease: Map.get(opts, :owner_lease),
      detail: detail
    })

    Tightbeam.Wakes.preserve_harklight_discussions_in_txn(
      txn,
      seq,
      terminal,
      opts[:work_outcome]
    )
  end

  @doc "Conservation audit: non-terminal rows older than max_age_ms. Must be []."
  @spec non_terminal_older_than(db(), integer()) :: [integer()]
  def non_terminal_older_than(db \\ Tightbeam.DB, max_age_ms) do
    cutoff = System.system_time(:millisecond) - max_age_ms

    {:ok, rows} =
      DB.query(
        db,
        """
          SELECT seq FROM turns
          WHERE status IN ('queued','running') AND createdAt < ?1
        """,
        [cutoff]
      )

    Enum.map(rows, fn [seq] -> seq end)
  end
end
