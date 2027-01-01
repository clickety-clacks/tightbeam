defmodule Tightbeam.Escalation do
  require Logger

  @moduledoc """
  Durable decision requests and raiser-scoped escalation waivers.

  `resolve/3` is an effect-free gate read. `escalate/4` owns request opening,
  while `consume/2` is the per-ruling verb-edge CAS. A caller consuming a
  batch must fail closed if any CAS loses; earlier winners stay consumed.
  """

  alias Tightbeam.{
    ConditionFacts,
    DB,
    DecisionRelayAllowlist,
    EventLog,
    Org,
    RecordFyis,
    Wakes,
    WakeStore
  }

  alias Tightbeam.DB.Txn
  alias Tightbeam.Firehose.{Hub, Publisher}

  defmodule IntegrityEvidenceConflict do
    @moduledoc false
    defexception [:message]
  end

  defmodule IntegrityEvidenceUnavailable do
    @moduledoc false
    defexception [:message]
  end

  @default_decision_deadline_ms 86_400_000
  @terminal_schema_version "terminal-operator-decision-parity-v1"
  @terminal_condition_kind "escalation-ruled"
  @terminal_integrity_code "decision_request_integrity_invalid"
  @terminal_evidence_cause "terminal-shape-invalid"
  @terminal_failure_fields ~w(
    requestIdentity ownerOnBehalfOf options decision rationale ruledAt
    rulingFactId performerPrincipal performerSession lifecycleConsumption
    rulingLifecycleEvent raiserNotificationWake
  )

  # Public list filters. `answered` remains detail-only on this line; the
  # reviewed list surface adds only `returned`. The sentinel "all" removes
  # the status predicate, and any other value is refused by `list_status/1`.
  @request_statuses ~w(open ruled consumed withdrawn superseded returned)
  @list_status_filters @request_statuses ++ ["all"]
  @decision_revision_1_statuses ~w(open answered ruled consumed withdrawn superseded)
  @decision_revision_2_statuses ["returned" | @decision_revision_1_statuses]

  # Marks an `actionKey` as naming a CONDITION rather than one caller's action. Reserved
  # here because `digest/1` is a hex SHA-256 and can never collide with it.
  @episode_prefix "episode:"

  # WRITE-ONLY observability: one row per summons, including the attaches that write no
  # `decision_requests` row and would otherwise leave no trace at all. NOTHING READS THIS
  # TO DECIDE ANYTHING. An earlier version ordered recovery against these ids, which put a
  # decision input in the observability plane and violated §E3; ordering now lives in
  # `Tightbeam.RailEpisodes`, the single writer. Keep the row for legibility, and keep it
  # unread — if a closure ever needs to consult it, the closure is in the wrong place.
  @summon_kind "episode_summoned"

  @coordinator_raiser "process:tightbeam/coordinator-hold"
  @session_operator_check ~r/(\(kind = 'operator'\n[ ]+AND )raiserSessionKey IS NOT NULL(?=\n[ ]+AND statuteName IS NULL)/
  @process_operator_check """
  ((raiserId <> '#{@coordinator_raiser}' AND raiserSessionKey IS NOT NULL)
            OR (raiserId = '#{@coordinator_raiser}' AND raiserSessionKey IS NULL
                AND assignmentId IS NULL AND deadlineAt IS NULL))
  """

  @doc false
  def coordinator_operator_schema_current?(ddl) do
    String.contains?(ddl, String.trim_trailing(@process_operator_check))
  end

  def ensure_coordinator_operator_schema(db) do
    case DB.migration_transaction(
           db,
           :coordinator_operator_request,
           [],
           ["PRAGMA writable_schema = OFF"],
           fn txn ->
             [[ddl]] = Txn.q(txn, "SELECT sql FROM sqlite_master WHERE name='decision_requests'")
             process_check = String.trim_trailing(@process_operator_check)

             unless coordinator_operator_schema_current?(ddl) do
               # Change only the operator CHECK. Existing rows, indexes, and triggers stay in place.
               case Regex.scan(@session_operator_check, ddl) do
                 [[_check, _prefix]] ->
                   :ok

                 _ ->
                   raise DB.Error, message: "unexpected coordinator operator schema predecessor"
               end

               ddl =
                 Regex.replace(@session_operator_check, ddl, fn _check, prefix ->
                   prefix <> process_check
                 end)

               [[version]] = Txn.q(txn, "PRAGMA schema_version")
               :ok = Txn.exec(txn, "PRAGMA writable_schema = ON")

               Txn.q(
                 txn,
                 "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='decision_requests'",
                 [ddl]
               )

               1 = Txn.changes(txn)
               :ok = Txn.exec(txn, "PRAGMA schema_version = #{version + 1}")
               :ok = Txn.exec(txn, "PRAGMA writable_schema = RESET")
             end

             :ok
           end
         ) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  @doc false
  def file_coordinator_hold_in_txn(txn, owner, episode, question, choices, at) do
    file_capacity_decision_in_txn(
      txn,
      owner,
      "coordinator-hold:" <> episode,
      question,
      choices,
      at
    )
  end

  @doc false
  def file_account_outage_in_txn(txn, owner, episode, question, choices, at) do
    file_capacity_decision_in_txn(txn, owner, "account-outage:" <> episode, question, choices, at)
  end

  defp file_capacity_decision_in_txn(txn, owner, action_key, question, choices, at) do
    ask = %{
      assignment_id: nil,
      work_item_id: nil,
      deadline_ms: nil,
      question: question,
      concise_ask: "How should this capacity interruption be resolved?",
      options: Enum.map(choices, &%{"label" => &1}),
      note: nil,
      supersedes: nil
    }

    insert_operator_request_in_txn(
      txn,
      nil,
      owner,
      @coordinator_raiser,
      action_key,
      ask,
      at: at
    )
  end

  @doc false
  def withdraw_coordinator_hold_in_txn(txn, id) do
    withdraw_capacity_decision_in_txn(
      txn,
      id,
      "coordinator-hold:",
      "A Tightbeam coordinator can act again."
    )
  end

  @doc false
  def withdraw_account_outage_in_txn(txn, id) do
    withdraw_capacity_decision_in_txn(
      txn,
      id,
      "account-outage:",
      "The reported Tightbeam account outage ended."
    )
  end

  defp withdraw_capacity_decision_in_txn(txn, id, prefix, reason) do
    case request_in_txn_optional(txn, id) do
      %{raiser_id: @coordinator_raiser, kind: "operator", status: "open", action_key: key} ->
        if String.starts_with?(key, prefix) do
          operator_withdraw_in_txn(
            txn,
            %{principal: {:process, "tightbeam/coordinator-hold"}, origin: @coordinator_raiser},
            id,
            reason,
            []
          )
        end

      _ ->
        :ok
    end
  end

  defp coordinator_request?(request),
    do: request.kind == "operator" and request.raiser_id == @coordinator_raiser

  @ddl """
  CREATE TABLE IF NOT EXISTS decision_requests (
    id                TEXT PRIMARY KEY,
    kind              TEXT NOT NULL DEFAULT 'statute' CHECK (kind IN ('statute','effort','operator','agent')),
    raiserId          TEXT NOT NULL,
    raiserSessionKey  TEXT,
    ownerUserId       TEXT NOT NULL,
    assignmentId      TEXT,
    expecterSessionKey TEXT,
    expecterUserId    TEXT,
    lineageRung       INTEGER,
    effortGeneration  INTEGER,
    deadlineWakeId    TEXT,
    raisedAt          INTEGER NOT NULL,
    deadlineAt        INTEGER,
    statuteName       TEXT,
    actionKey         TEXT,
    question          TEXT NOT NULL,
    options           TEXT,
    context           TEXT NOT NULL,
    status            TEXT NOT NULL CHECK (status IN ('open','ruled','consumed','withdrawn','superseded','answered','returned')),
    decision          TEXT,
    rationale         TEXT,
    ruledBy           TEXT,
    ruledViaPrincipal TEXT,
    ruledViaSessionKey TEXT,
    ruledViaSessionState TEXT CHECK (ruledViaSessionState IS NULL OR ruledViaSessionState IN ('known','none')),
    ruledAt           INTEGER,
    rulingFactId      INTEGER,
    consumedAt        INTEGER,
    parkWakeId        TEXT,
    withdrawnBy       TEXT,
    withdrawnReason   TEXT,
    withdrawnAt       INTEGER,
    askedOfRole       TEXT,
    answer            TEXT,
    answeredBy        TEXT,
    answeredAt        INTEGER,
    returnedBy        TEXT,
    returnReason      TEXT,
    returnedAt        INTEGER,
    rowVersion        INTEGER NOT NULL DEFAULT 1
                      CHECK (typeof(rowVersion) = 'integer' AND rowVersion > 0),
    CHECK (
      (kind = 'statute' AND statuteName IS NOT NULL AND actionKey IS NOT NULL
       AND expecterSessionKey IS NULL AND expecterUserId IS NULL
       AND lineageRung IS NULL AND effortGeneration IS NULL AND deadlineWakeId IS NULL
       AND deadlineAt IS NOT NULL
       AND ruledViaSessionKey IS NULL
       AND (decision IS NULL OR decision IN ('allow','deny','waived')))
      OR
      (kind = 'effort' AND raiserId = 'process:tightbeam'
       AND raiserSessionKey IS NULL
       AND statuteName IS NULL AND actionKey IS NULL AND assignmentId IS NOT NULL
       AND ((expecterSessionKey IS NOT NULL) != (expecterUserId IS NOT NULL))
       AND lineageRung IS NOT NULL AND effortGeneration IS NOT NULL AND deadlineWakeId IS NOT NULL
       AND deadlineAt IS NOT NULL
       AND ruledViaSessionKey IS NULL
       AND (decision IS NULL OR decision IN ('continue','dismiss')))
      OR
      (kind = 'operator'
       AND raiserSessionKey IS NOT NULL
       AND statuteName IS NULL AND actionKey IS NOT NULL
       AND expecterSessionKey IS NULL AND expecterUserId IS NULL
       AND lineageRung IS NULL AND effortGeneration IS NULL
       AND deadlineWakeId IS NULL
       AND options IS NOT NULL
       AND parkWakeId IS NULL AND consumedAt IS NULL
       AND status <> 'consumed'
       AND (
         (status = 'ruled'
          AND decision IS NOT NULL
          AND ruledBy = 'user:' || ownerUserId
          AND ruledAt IS NOT NULL AND rulingFactId IS NOT NULL)
         OR
         (status <> 'ruled'
          AND decision IS NULL AND rationale IS NULL
          AND ruledBy IS NULL AND ruledAt IS NULL AND rulingFactId IS NULL
          AND ruledViaSessionKey IS NULL)
       ))
      OR
      (kind = 'agent'
       AND raiserSessionKey IS NOT NULL AND raiserId = 'session:' || raiserSessionKey
       AND expecterSessionKey IS NOT NULL AND expecterUserId IS NOT NULL
       AND statuteName IS NULL AND actionKey IS NULL AND options IS NULL
       AND lineageRung IS NULL AND effortGeneration IS NULL AND deadlineWakeId IS NULL
       AND deadlineAt IS NULL
       AND decision IS NULL AND rationale IS NULL
       AND ruledBy IS NULL AND ruledViaPrincipal IS NULL
       AND ruledViaSessionKey IS NULL AND ruledViaSessionState IS NULL
       AND ruledAt IS NULL AND rulingFactId IS NULL
       AND consumedAt IS NULL AND parkWakeId IS NULL
       AND status IN ('open','answered','withdrawn','returned')
       AND (status = 'answered') = (answer IS NOT NULL)
       AND (answer IS NULL) = (answeredBy IS NULL)
       AND (answer IS NULL) = (answeredAt IS NULL)
       AND (status = 'returned') = (returnReason IS NOT NULL)
       AND (returnReason IS NULL OR length(trim(returnReason)) > 0)
       AND (returnReason IS NULL) = (returnedBy IS NULL)
       AND (returnReason IS NULL) = (returnedAt IS NULL))
    ),
    CHECK (kind = 'agent' OR
      (askedOfRole IS NULL AND answer IS NULL AND answeredBy IS NULL AND answeredAt IS NULL
       AND returnedBy IS NULL AND returnReason IS NULL AND returnedAt IS NULL
       AND status NOT IN ('answered','returned')))
  );
  CREATE INDEX IF NOT EXISTS decision_requests_owner
    ON decision_requests (ownerUserId, status);
  CREATE INDEX IF NOT EXISTS decision_requests_key
    ON decision_requests (raiserId, statuteName, actionKey);
  CREATE UNIQUE INDEX IF NOT EXISTS decision_requests_one_open
    ON decision_requests (raiserId, statuteName, actionKey)
    WHERE kind = 'statute' AND status = 'open';
  CREATE UNIQUE INDEX IF NOT EXISTS decision_requests_effort_generation
    ON decision_requests (assignmentId, effortGeneration) WHERE kind = 'effort';
  CREATE UNIQUE INDEX IF NOT EXISTS decision_requests_operator_open
    ON decision_requests (ownerUserId, raiserId, actionKey)
    WHERE kind = 'operator' AND status = 'open';
  CREATE INDEX IF NOT EXISTS decision_requests_asked
    ON decision_requests (expecterSessionKey, status) WHERE kind = 'agent';

  CREATE TABLE IF NOT EXISTS decision_request_terminal_epoch (
    id INTEGER PRIMARY KEY CHECK (id = 0),
    schemaVersion TEXT NOT NULL,
    legacyRulingFactMaxId INTEGER NOT NULL,
    activatedAt INTEGER NOT NULL,
    cause TEXT NOT NULL,
    principal TEXT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS decision_request_integrity_evidence (
    requestId TEXT NOT NULL,
    shapeDigest TEXT NOT NULL,
    schemaVersion TEXT NOT NULL,
    causeCode TEXT NOT NULL,
    failingFields TEXT NOT NULL,
    firstSurface TEXT NOT NULL CHECK (firstSurface IN ('list','detail','consume','migration-preflight')),
    firstObservedAt INTEGER NOT NULL,
    observerPrincipal TEXT NOT NULL,
    PRIMARY KEY (requestId, shapeDigest)
  );
  CREATE TRIGGER IF NOT EXISTS decision_requests_terminal_insert_guard
  BEFORE INSERT ON decision_requests
  WHEN typeof(NEW.rowVersion) <> 'integer' OR NEW.rowVersion < 1 OR
    (NEW.kind = 'operator' AND NEW.status = 'ruled' AND
    (NEW.ruledViaPrincipal IS NULL OR NEW.ruledViaSessionState NOT IN ('known','none') OR
     (NEW.ruledViaSessionState = 'known' AND NEW.ruledViaSessionKey IS NULL) OR
     (NEW.ruledViaSessionState = 'none' AND NEW.ruledViaSessionKey IS NOT NULL)))
  BEGIN
    SELECT RAISE(ABORT, 'decision_request_integrity_invalid');
  END;
  CREATE TRIGGER IF NOT EXISTS decision_requests_terminal_update_guard
  BEFORE UPDATE ON decision_requests
  WHEN typeof(NEW.rowVersion) <> 'integer' OR NEW.rowVersion < 1 OR
    (OLD.kind = 'operator' AND OLD.status = 'open' AND NEW.status = 'ruled' AND
    (NEW.ruledViaPrincipal IS NULL OR NEW.ruledViaSessionState NOT IN ('known','none') OR
     (NEW.ruledViaSessionState = 'known' AND NEW.ruledViaSessionKey IS NULL) OR
     (NEW.ruledViaSessionState = 'none' AND NEW.ruledViaSessionKey IS NOT NULL)))
  BEGIN
    SELECT RAISE(ABORT, 'decision_request_integrity_invalid');
  END;

  CREATE TRIGGER IF NOT EXISTS decision_requests_r7_row_version
  AFTER UPDATE OF
    id, kind, raiserId, raiserSessionKey, ownerUserId, assignmentId,
    expecterSessionKey, expecterUserId, lineageRung, effortGeneration,
    deadlineWakeId, raisedAt, deadlineAt, statuteName, question, options,
    context, status, decision, rationale, ruledBy, ruledAt, consumedAt,
    withdrawnBy, withdrawnReason, withdrawnAt, askedOfRole, answer,
    answeredBy, answeredAt, returnedBy, returnReason, returnedAt
  ON decision_requests
  WHEN NEW.id IS NOT OLD.id
    OR NEW.kind IS NOT OLD.kind
    OR NEW.raiserId IS NOT OLD.raiserId
    OR NEW.raiserSessionKey IS NOT OLD.raiserSessionKey
    OR NEW.ownerUserId IS NOT OLD.ownerUserId
    OR NEW.assignmentId IS NOT OLD.assignmentId
    OR NEW.expecterSessionKey IS NOT OLD.expecterSessionKey
    OR NEW.expecterUserId IS NOT OLD.expecterUserId
    OR NEW.lineageRung IS NOT OLD.lineageRung
    OR NEW.effortGeneration IS NOT OLD.effortGeneration
    OR NEW.deadlineWakeId IS NOT OLD.deadlineWakeId
    OR NEW.raisedAt IS NOT OLD.raisedAt
    OR NEW.deadlineAt IS NOT OLD.deadlineAt
    OR NEW.statuteName IS NOT OLD.statuteName
    OR NEW.question IS NOT OLD.question
    OR NEW.options IS NOT OLD.options
    OR NEW.context IS NOT OLD.context
    OR NEW.status IS NOT OLD.status
    OR NEW.decision IS NOT OLD.decision
    OR NEW.rationale IS NOT OLD.rationale
    OR NEW.ruledBy IS NOT OLD.ruledBy
    OR NEW.ruledAt IS NOT OLD.ruledAt
    OR NEW.consumedAt IS NOT OLD.consumedAt
    OR NEW.withdrawnBy IS NOT OLD.withdrawnBy
    OR NEW.withdrawnReason IS NOT OLD.withdrawnReason
    OR NEW.withdrawnAt IS NOT OLD.withdrawnAt
    OR NEW.askedOfRole IS NOT OLD.askedOfRole
    OR NEW.answer IS NOT OLD.answer
    OR NEW.answeredBy IS NOT OLD.answeredBy
    OR NEW.answeredAt IS NOT OLD.answeredAt
    OR NEW.returnedBy IS NOT OLD.returnedBy
    OR NEW.returnReason IS NOT OLD.returnReason
    OR NEW.returnedAt IS NOT OLD.returnedAt
  BEGIN
    UPDATE decision_requests
    SET rowVersion = OLD.rowVersion + 1
    WHERE id = NEW.id;
  END;

  CREATE TABLE IF NOT EXISTS escalation_waivers (
    id                TEXT PRIMARY KEY,
    raiserId          TEXT NOT NULL,
    statuteName       TEXT NOT NULL,
    grantedBy         TEXT NOT NULL,
    grantedAt         INTEGER NOT NULL,
    reason            TEXT,
    revokedBy         TEXT,
    revokedAt         INTEGER
  );
  CREATE INDEX IF NOT EXISTS escalation_waivers_lookup
    ON escalation_waivers (raiserId, statuteName, revokedAt);
  """

  # Schema-stamp identity selects the complete predecessor. Keep revision
  # enforcement in triggers: adding a CHECK column makes SQLite revalidate
  # unrelated historical row CHECKs that the predecessor migration preserves.
  @decision_request_revision_ddl "rowSchemaRevision INTEGER NOT NULL DEFAULT 1"
  @decision_revision_insert_guard """
  CREATE TRIGGER decision_requests_row_schema_revision_insert_guard
  BEFORE INSERT ON decision_requests
  WHEN typeof(NEW.rowSchemaRevision) <> 'integer' OR NEW.rowSchemaRevision NOT IN (1,2)
  BEGIN
    SELECT RAISE(ABORT, 'decision_request_row_revision_invalid');
  END
  """
  @decision_revision_update_guard """
  CREATE TRIGGER decision_requests_row_schema_revision_update_guard
  BEFORE UPDATE OF rowSchemaRevision ON decision_requests
  WHEN typeof(NEW.rowSchemaRevision) <> 'integer' OR NEW.rowSchemaRevision NOT IN (1,2)
  BEGIN
    SELECT RAISE(ABORT, 'decision_request_row_revision_invalid');
  END
  """

  @terminal_request_columns """
  id, kind, raiserId, raiserSessionKey, ownerUserId, assignmentId,
  expecterSessionKey, expecterUserId, lineageRung, effortGeneration, deadlineWakeId,
  raisedAt, deadlineAt,
  statuteName, actionKey, question, options, context, status, decision, rationale,
  ruledBy, ruledViaPrincipal, ruledViaSessionKey, ruledViaSessionState, ruledAt, rulingFactId, consumedAt, parkWakeId, withdrawnBy,
  withdrawnReason, withdrawnAt
  """

  @pre_custody_request_columns """
  id, kind, raiserId, raiserSessionKey, ownerUserId, assignmentId,
  expecterSessionKey, expecterUserId, lineageRung, effortGeneration, deadlineWakeId,
  raisedAt, deadlineAt,
  statuteName, actionKey, question, options, context, status, decision, rationale,
  ruledBy, ruledViaPrincipal, ruledViaSessionKey, ruledViaSessionState, ruledAt, rulingFactId, consumedAt, parkWakeId, withdrawnBy,
  withdrawnReason, withdrawnAt, askedOfRole, answer, answeredBy, answeredAt,
  returnedBy, returnReason, returnedAt, rowVersion, rowSchemaRevision
  """

  @request_columns @pre_custody_request_columns <>
                     ", currentRaiserSessionKey, currentExpecterSessionKey, conciseAsk"

  @decision_request_collection_columns %{
    "status" => "status",
    "kind" => "kind",
    "ownerUserId" => "ownerUserId",
    "assignmentId" => "assignmentId",
    "raiserSessionKey" => "raiserSessionKey",
    "expecterSessionKey" => "expecterSessionKey"
  }

  @agent_request_fields ~w(
    asked_of_role answer answered_by answered_at returned_by return_reason returned_at
  )a

  @r1_ddl """
  CREATE TABLE IF NOT EXISTS decision_requests (
    id                TEXT PRIMARY KEY,
    kind              TEXT NOT NULL DEFAULT 'statute' CHECK (kind IN ('statute','effort','operator')),
    raiserId          TEXT NOT NULL,
    raiserSessionKey  TEXT,
    ownerUserId       TEXT NOT NULL,
    assignmentId      TEXT,
    expecterSessionKey TEXT,
    expecterUserId    TEXT,
    lineageRung       INTEGER,
    effortGeneration  INTEGER,
    deadlineWakeId    TEXT,
    raisedAt          INTEGER NOT NULL,
    deadlineAt        INTEGER NOT NULL,
    statuteName       TEXT,
    actionKey         TEXT,
    question          TEXT NOT NULL,
    options           TEXT,
    context           TEXT NOT NULL,
    status            TEXT NOT NULL CHECK (status IN ('open','ruled','consumed','withdrawn','superseded')),
    decision          TEXT,
    rationale         TEXT,
    ruledBy           TEXT,
    ruledViaPrincipal TEXT,
    ruledViaSessionKey TEXT,
    ruledViaSessionState TEXT CHECK (ruledViaSessionState IS NULL OR ruledViaSessionState IN ('known','none')),
    ruledAt           INTEGER,
    rulingFactId      INTEGER,
    consumedAt        INTEGER,
    parkWakeId        TEXT,
    withdrawnBy       TEXT,
    withdrawnReason   TEXT,
    withdrawnAt       INTEGER,
    CHECK (
      (kind = 'statute' AND statuteName IS NOT NULL AND actionKey IS NOT NULL
       AND expecterSessionKey IS NULL AND expecterUserId IS NULL
       AND lineageRung IS NULL AND effortGeneration IS NULL AND deadlineWakeId IS NULL
       AND ruledViaSessionKey IS NULL
       AND (decision IS NULL OR decision IN ('allow','deny','waived')))
      OR
      (kind = 'effort' AND raiserId = 'process:tightbeam'
       AND raiserSessionKey IS NULL
       AND statuteName IS NULL AND actionKey IS NULL AND assignmentId IS NOT NULL
       AND ((expecterSessionKey IS NOT NULL) != (expecterUserId IS NOT NULL))
       AND lineageRung IS NOT NULL AND effortGeneration IS NOT NULL AND deadlineWakeId IS NOT NULL
       AND ruledViaSessionKey IS NULL
       AND (decision IS NULL OR decision IN ('continue','dismiss')))
      OR
      (kind = 'operator'
       AND raiserSessionKey IS NOT NULL
       AND statuteName IS NULL AND actionKey IS NOT NULL
       AND expecterSessionKey IS NULL AND expecterUserId IS NULL
       AND lineageRung IS NULL AND effortGeneration IS NULL
       AND deadlineWakeId IS NULL
       AND options IS NOT NULL
       AND parkWakeId IS NULL AND consumedAt IS NULL
       AND status <> 'consumed'
       AND (
         (status = 'ruled'
          AND decision IS NOT NULL
          AND ruledBy = 'user:' || ownerUserId
          AND ruledAt IS NOT NULL AND rulingFactId IS NOT NULL)
         OR
         (status <> 'ruled'
          AND decision IS NULL AND rationale IS NULL
          AND ruledBy IS NULL AND ruledAt IS NULL AND rulingFactId IS NULL
          AND ruledViaSessionKey IS NULL)
       ))
    )
  );
  CREATE INDEX IF NOT EXISTS decision_requests_owner
    ON decision_requests (ownerUserId, status);
  CREATE INDEX IF NOT EXISTS decision_requests_key
    ON decision_requests (raiserId, statuteName, actionKey);
  CREATE UNIQUE INDEX IF NOT EXISTS decision_requests_one_open
    ON decision_requests (raiserId, statuteName, actionKey)
    WHERE kind = 'statute' AND status = 'open';
  CREATE UNIQUE INDEX IF NOT EXISTS decision_requests_effort_generation
    ON decision_requests (assignmentId, effortGeneration) WHERE kind = 'effort';
  CREATE UNIQUE INDEX IF NOT EXISTS decision_requests_operator_open
    ON decision_requests (ownerUserId, raiserId, actionKey)
    WHERE kind = 'operator' AND status = 'open';

  CREATE TABLE IF NOT EXISTS decision_request_terminal_epoch (
    id INTEGER PRIMARY KEY CHECK (id = 0),
    schemaVersion TEXT NOT NULL,
    legacyRulingFactMaxId INTEGER NOT NULL,
    activatedAt INTEGER NOT NULL,
    cause TEXT NOT NULL,
    principal TEXT NOT NULL
  );
  CREATE TABLE IF NOT EXISTS decision_request_integrity_evidence (
    requestId TEXT NOT NULL,
    shapeDigest TEXT NOT NULL,
    schemaVersion TEXT NOT NULL,
    causeCode TEXT NOT NULL,
    failingFields TEXT NOT NULL,
    firstSurface TEXT NOT NULL CHECK (firstSurface IN ('list','detail','consume','migration-preflight')),
    firstObservedAt INTEGER NOT NULL,
    observerPrincipal TEXT NOT NULL,
    PRIMARY KEY (requestId, shapeDigest)
  );
  CREATE TRIGGER IF NOT EXISTS decision_requests_terminal_insert_guard
  BEFORE INSERT ON decision_requests
  WHEN NEW.kind = 'operator' AND NEW.status = 'ruled' AND
    (NEW.ruledViaPrincipal IS NULL OR NEW.ruledViaSessionState NOT IN ('known','none') OR
     (NEW.ruledViaSessionState = 'known' AND NEW.ruledViaSessionKey IS NULL) OR
     (NEW.ruledViaSessionState = 'none' AND NEW.ruledViaSessionKey IS NOT NULL))
  BEGIN
    SELECT RAISE(ABORT, 'decision_request_integrity_invalid');
  END;
  CREATE TRIGGER IF NOT EXISTS decision_requests_terminal_update_guard
  BEFORE UPDATE OF status ON decision_requests
  WHEN OLD.kind = 'operator' AND OLD.status = 'open' AND NEW.status = 'ruled' AND
    (NEW.ruledViaPrincipal IS NULL OR NEW.ruledViaSessionState NOT IN ('known','none') OR
     (NEW.ruledViaSessionState = 'known' AND NEW.ruledViaSessionKey IS NULL) OR
     (NEW.ruledViaSessionState = 'none' AND NEW.ruledViaSessionKey IS NOT NULL))
  BEGIN
    SELECT RAISE(ABORT, 'decision_request_integrity_invalid');
  END;

  CREATE TABLE IF NOT EXISTS escalation_waivers (
    id                TEXT PRIMARY KEY,
    raiserId          TEXT NOT NULL,
    statuteName       TEXT NOT NULL,
    grantedBy         TEXT NOT NULL,
    grantedAt         INTEGER NOT NULL,
    reason            TEXT,
    revokedBy         TEXT,
    revokedAt         INTEGER
  );
  CREATE INDEX IF NOT EXISTS escalation_waivers_lookup
    ON escalation_waivers (raiserId, statuteName, revokedAt);
  """

  @doc false
  def ensure_r1_schema(db), do: DB.execute(db, @r1_ddl)

  @spec ensure_schema(DB.server()) :: :ok | {:error, term()}
  def ensure_schema(db \\ DB), do: DB.execute(db, @ddl)

  @doc false
  @spec migrate_decision_row_schema_revision_in_txn(Txn.t()) :: :ok
  def migrate_decision_row_schema_revision_in_txn(txn) do
    :ok = validate_decision_row_schema_revision_in_txn(txn, :predecessor)

    statuses = Txn.q(txn, "SELECT DISTINCT status FROM decision_requests") |> List.flatten()

    unless Enum.all?(statuses, &(&1 in @decision_revision_2_statuses)) do
      raise DB.Error,
        message: "incompatible decision request status at rowSchemaRevision adoption"
    end

    :ok =
      Txn.exec(
        txn,
        "ALTER TABLE decision_requests ADD COLUMN " <> @decision_request_revision_ddl
      )

    Txn.q(
      txn,
      "UPDATE decision_requests SET rowSchemaRevision=2 WHERE status='returned'"
    )

    :ok = Txn.exec(txn, @decision_revision_insert_guard)
    :ok = Txn.exec(txn, @decision_revision_update_guard)

    :ok = validate_decision_row_schema_revision_in_txn(txn, :current)
  end

  @doc false
  @spec validate_decision_row_schema_revision_in_txn(Txn.t(), :predecessor | :current) :: :ok
  def validate_decision_row_schema_revision_in_txn(txn, :predecessor) do
    columns = Txn.q(txn, "PRAGMA table_info(decision_requests)")
    names = Enum.map(columns, &Enum.at(&1, 1))
    row_version = Enum.find(columns, &(Enum.at(&1, 1) == "rowVersion"))

    cond do
      not match?([_, "rowVersion", "INTEGER", 1, "1", 0], row_version) ->
        raise DB.Error, message: "incompatible decision request rowVersion predecessor column"

      "rowSchemaRevision" in names ->
        raise DB.Error,
          message: "decision request rowSchemaRevision exists at its predecessor schema stamp"

      true ->
        validate_decision_revision_guards_in_txn(txn, :absent)
    end
  end

  def validate_decision_row_schema_revision_in_txn(txn, :current) do
    case Enum.find(
           Txn.q(txn, "PRAGMA table_info(decision_requests)"),
           &(Enum.at(&1, 1) == "rowSchemaRevision")
         ) do
      [_cid, "rowSchemaRevision", "INTEGER", 1, "1", 0] ->
        validate_decision_revision_guards_in_txn(txn, :present)
        validate_decision_row_revisions_in_txn(txn)

      _ ->
        raise DB.Error, message: "incompatible decision request rowSchemaRevision column"
    end
  end

  defp validate_decision_revision_guards_in_txn(txn, expected) do
    guards = [
      {"decision_requests_row_schema_revision_insert_guard", @decision_revision_insert_guard},
      {"decision_requests_row_schema_revision_update_guard", @decision_revision_update_guard}
    ]

    Enum.each(guards, fn {name, ddl} ->
      case Txn.q(
             txn,
             "SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?1",
             [name]
           ) do
        [] when expected == :absent ->
          :ok

        [[actual_sql]] when expected == :present ->
          unless normalize_decision_schema_sql(actual_sql) == normalize_decision_schema_sql(ddl) do
            raise DB.Error, message: "incompatible decision request row revision guard #{name}"
          end

        rows ->
          raise DB.Error,
            message:
              "incompatible decision request row revision #{expected} guard #{name}: #{inspect(rows)}"
      end
    end)

    :ok
  end

  defp normalize_decision_schema_sql(sql) do
    sql
    |> String.downcase()
    |> String.replace("\"decision_requests\"", "decision_requests")
    |> String.replace(~r/\s+/u, "")
    |> String.trim_trailing(";")
  end

  # One invalid historical row must not refuse service. Report every such row
  # and leave it as it is; the schema and guard checks above stay strict.
  defp validate_decision_row_revisions_in_txn(txn) do
    Txn.q(
      txn,
      "SELECT id FROM decision_requests WHERE " <>
        "typeof(rowSchemaRevision) <> 'integer' OR rowSchemaRevision NOT IN (1,2) OR " <>
        "(rowSchemaRevision=1 AND status NOT IN ('open','answered','ruled','consumed','withdrawn','superseded')) OR " <>
        "(rowSchemaRevision=2 AND status NOT IN ('open','answered','returned','ruled','consumed','withdrawn','superseded'))"
    )
    |> Enum.each(fn [id] ->
      Logger.warning("incompatible decision request row revision for #{id}; row left unchanged")
    end)

    :ok
  end

  @doc false
  @spec migrate_decision_request_row_version_v1_in_txn(Txn.t()) :: :ok
  def migrate_decision_request_row_version_v1_in_txn(txn) do
    :ok =
      Txn.exec(
        txn,
        "ALTER TABLE decision_requests ADD COLUMN rowVersion INTEGER NOT NULL " <>
          "DEFAULT 1"
      )

    :ok =
      Txn.exec(txn, """
      DROP TRIGGER decision_requests_terminal_insert_guard;
      DROP TRIGGER decision_requests_terminal_update_guard;
      """)

    :ok = Txn.exec(txn, @ddl)
    :ok
  end

  @spec ensure_terminal_parity_in_txn(Txn.t(), non_neg_integer()) :: :ok
  def ensure_terminal_parity_in_txn(txn, activated_at),
    do: ensure_terminal_parity_in_txn(txn, activated_at, false)

  # Older stamped migrations call arity two before rowVersion exists.
  def ensure_terminal_parity_in_txn(%Txn{} = txn, activated_at, versioned?) do
    current_schema? =
      Txn.q(txn, "SELECT shape FROM schema_stamp") == [["decision-request-row-schema-v2-019"]]

    invalid_version =
      if versioned?, do: "typeof(NEW.rowVersion) <> 'integer' OR NEW.rowVersion < 1 OR ", else: ""

    update_event = if versioned?, do: "UPDATE", else: "UPDATE OF status"
    predicate_open = if versioned?, do: "(", else: ""
    predicate_close = if versioned?, do: ")", else: ""

    :ok =
      Txn.exec(
        txn,
        """
        CREATE TABLE IF NOT EXISTS decision_request_terminal_epoch (
          id INTEGER PRIMARY KEY CHECK (id = 0),
          schemaVersion TEXT NOT NULL,
          legacyRulingFactMaxId INTEGER NOT NULL,
          activatedAt INTEGER NOT NULL,
          cause TEXT NOT NULL,
          principal TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS decision_request_integrity_evidence (
          requestId TEXT NOT NULL,
          shapeDigest TEXT NOT NULL,
          schemaVersion TEXT NOT NULL,
          causeCode TEXT NOT NULL,
          failingFields TEXT NOT NULL,
          firstSurface TEXT NOT NULL CHECK (firstSurface IN ('list','detail','consume','migration-preflight')),
          firstObservedAt INTEGER NOT NULL,
          observerPrincipal TEXT NOT NULL,
          PRIMARY KEY (requestId, shapeDigest)
        );
        CREATE TRIGGER IF NOT EXISTS decision_requests_terminal_insert_guard
        BEFORE INSERT ON decision_requests
        WHEN #{invalid_version}#{predicate_open}NEW.kind = 'operator' AND NEW.status = 'ruled' AND
          (NEW.ruledViaPrincipal IS NULL OR NEW.ruledViaSessionState NOT IN ('known','none') OR
           (NEW.ruledViaSessionState = 'known' AND NEW.ruledViaSessionKey IS NULL) OR
           (NEW.ruledViaSessionState = 'none' AND NEW.ruledViaSessionKey IS NOT NULL))#{predicate_close}
        BEGIN
          SELECT RAISE(ABORT, 'decision_request_integrity_invalid');
        END;
        CREATE TRIGGER IF NOT EXISTS decision_requests_terminal_update_guard
        BEFORE #{update_event} ON decision_requests
        WHEN #{invalid_version}#{predicate_open}OLD.kind = 'operator' AND OLD.status = 'open' AND NEW.status = 'ruled' AND
          (NEW.ruledViaPrincipal IS NULL OR NEW.ruledViaSessionState NOT IN ('known','none') OR
           (NEW.ruledViaSessionState = 'known' AND NEW.ruledViaSessionKey IS NULL) OR
           (NEW.ruledViaSessionState = 'none' AND NEW.ruledViaSessionKey IS NOT NULL))#{predicate_close}
        BEGIN
          SELECT RAISE(ABORT, 'decision_request_integrity_invalid');
        END;
        """
      )

    case Txn.q(txn, "SELECT schemaVersion FROM decision_request_terminal_epoch WHERE id = 0") do
      [] when current_schema? ->
        Logger.warning(
          "decision_request_terminal_epoch row 0 unavailable: missing activation evidence"
        )

      [] ->
        [[cutoff]] = Txn.q(txn, "SELECT COALESCE(MAX(id), 0) FROM condition_facts")

        Txn.q(
          txn,
          """
          INSERT INTO decision_request_terminal_epoch
            (id, schemaVersion, legacyRulingFactMaxId, activatedAt, cause, principal)
          VALUES (0, ?1, ?2, ?3, ?1, 'process:tightbeam')
          """,
          [@terminal_schema_version, cutoff, activated_at]
        )

        rows =
          Txn.q(
            txn,
            "SELECT #{@terminal_request_columns} FROM decision_requests WHERE kind = 'operator' AND status IN ('ruled','consumed') ORDER BY id"
          )

        # Activation runs inside the migration transaction. Read the lifecycle
        # cardinalities once, rather than rescanning history for every request.
        # Runtime validation still queries the current relation independently.
        event_counts =
          if rows == [] do
            %{}
          else
            txn
            |> Txn.q("""
            SELECT subject, COUNT(*) FROM lifecycle_events
            WHERE kind = 'decision_request_ruled' GROUP BY subject
            """)
            |> Map.new(fn [subject, count] -> {subject, count} end)
          end

        Enum.each(rows, fn row ->
          request = request_from_terminal_row(row)

          case validate_terminal_request_in_txn(txn, request, event_counts, current_schema?) do
            %{failures: []} ->
              :ok

            validation ->
              record_integrity_evidence_in_txn(
                txn,
                request.id,
                validation,
                :"migration-preflight",
                "process:tightbeam"
              )
          end
        end)

      [[@terminal_schema_version]] ->
        :ok

      rows ->
        Logger.warning("decision_request_terminal_epoch row 0 unavailable: #{inspect(rows)}")
    end

    :ok
  end

  @doc "Effect-free consultation of waiver and current decision request."
  @spec resolve(DB.server(), map(), map()) ::
          :allow | {:allow, String.t()} | {:deny, map()} | {:needs_request, String.t() | nil}
  def resolve(db, call, statute) do
    raiser_id = raiser_id(call)
    statute_name = statute_name(statute)

    if live_waiver?(db, raiser_id, statute_name) do
      :allow
    else
      case current_request(db, raiser_id, statute_name, digest(call)) do
        %{status: "ruled", decision: "allow", id: id} -> {:allow, id}
        %{status: "ruled", decision: "deny"} -> {:deny, deny_error(statute)}
        %{status: "ruled", decision: "waived"} -> {:needs_request, nil}
        %{status: "open", id: id} -> {:needs_request, id}
        _ -> {:needs_request, nil}
      end
    end
  end

  @doc "Open or re-return the one current open request for this action."
  @spec escalate(DB.server(), map(), map(), map()) :: {:decision_pending, String.t()}
  def escalate(db, call, statute, ctx) do
    case Map.get(ctx, :dr_id) || Map.get(ctx, "dr_id") do
      id when is_binary(id) ->
        {:decision_pending, id}

      nil ->
        now = now()
        episode_key = Map.get(ctx, :episode_key) || Map.get(ctx, "episode_key")
        {raiser_id, raiser_session_key} = raiser(call, episode_key)
        owner_user_id = owner_user_id!(db, call)
        statute_name = statute_name(statute)
        action_key = action_key(call, episode_key)
        assignment_id = assignment_id(call)
        request_id = "dr_" <> Tightbeam.Id.uuid4()
        question = fetch_string!(ctx, :question)

        options =
          ctx
          |> then(&(Map.get(&1, :options) || Map.get(&1, "options")))
          |> validate_options!()
          |> encode_optional()

        context =
          %{verb: Map.fetch!(call, :verb), params: Map.fetch!(call, :params)}
          |> then(fn context ->
            if Map.get(ctx, :source_unavailable),
              do: Map.put(context, :sourceUnavailable, true),
              else: context
          end)
          |> JSON.encode!()

        deadline_at = now + decision_deadline_ms()

        {:ok, request} =
          DB.transaction_then(
            db,
            fn txn ->
              Txn.q(
                txn,
                """
                INSERT INTO decision_requests
                  (id, raiserId, raiserSessionKey, ownerUserId, assignmentId, raisedAt,
                   deadlineAt, statuteName, actionKey, question, options, context, status,
                   rowSchemaRevision, conciseAsk)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, 'open', 2, ?13)
                ON CONFLICT DO NOTHING
                """,
                [
                  request_id,
                  raiser_id,
                  raiser_session_key,
                  owner_user_id,
                  assignment_id,
                  now,
                  deadline_at,
                  statute_name,
                  action_key,
                  question,
                  options,
                  context,
                  "Should this action be allowed under #{statute_name}?"
                ]
              )

              inserted? = Txn.changes(txn) == 1

              [row] =
                Txn.q(
                  txn,
                  "SELECT #{@request_columns} FROM decision_requests WHERE kind = 'statute' AND raiserId = ?1 AND statuteName = ?2 AND actionKey = ?3 AND status = 'open' ORDER BY rowid DESC LIMIT 1",
                  [raiser_id, statute_name, action_key]
                )

              request = request_from_row(row)

              request =
                if inserted?,
                  do: publish_decision_transition_in_txn(txn, nil, request),
                  else: request

              if inserted? do
                file_filing_fact_in_txn(txn, request, call.origin, "statute-escalation")

                EventLog.lifecycle_in_txn(
                  txn,
                  "decision_request_opened",
                  request.id,
                  "raiser=#{raiser_id} statute=#{statute_name} owner=#{owner_user_id} assignment=#{assignment_id || "nil"}"
                )
              end

              # Observability only (see @summon_kind). Ordering does not depend on this
              # row landing, or on its position — the single writer stamped its own
              # sequence before this transaction was opened. It stays inside the
              # transaction so the record matches what actually happened, not because
              # anything reads it back.
              if is_binary(episode_key) do
                EventLog.lifecycle_in_txn(
                  txn,
                  @summon_kind,
                  request.id,
                  "statute=#{statute_name} class=#{episode_key} opened=#{inserted?}"
                )
              end

              request
            end,
            fn txn, request ->
              Wakes.row_commit_in_txn(txn, [])
              request
            end,
            data_kind: "row-commit-effects"
          )

        {:decision_pending, request.id}
    end
  end

  @doc "Open or re-return one owner-scoped operator decision request."
  @spec operator_ask(DB.server(), map(), keyword()) :: map()
  def operator_ask(db, call, opts \\ []) do
    case Map.get(call, :principal) do
      {:session, session_key} ->
        with %{owner_user_id: owner_user_id} <- Org.get(db, session_key),
             {:ok, ask} <- normalize_operator_ask(call) do
          {:ok, result} =
            DB.transaction_then(
              db,
              fn txn ->
                before = if ask.supersedes, do: request_in_txn_optional(txn, ask.supersedes)

                result = operator_ask_in_txn(txn, call, session_key, owner_user_id, ask, opts)

                after_request =
                  if ask.supersedes, do: request_in_txn_optional(txn, ask.supersedes)

                transition =
                  changed_decision_transition(
                    before,
                    after_request,
                    call.origin,
                    "operator-ask"
                  )

                {result, List.wrap(transition)}
              end,
              fn txn, {result, transitions} ->
                Tightbeam.Wakes.row_commit_in_txn(txn, transitions)
                result
              end,
              fallback: fn {result, _transitions} -> result end,
              data_kind: "row-commit-effects",
              data_transitions: fn _txn, {result, transitions} -> {result, transitions} end
            )

          result
        else
          {:error, reason} -> reason
          _ -> error("invalid", "operator-ask requires a session principal")
        end

      _ ->
        error("invalid", "operator-ask requires a session principal")
    end
  end

  @doc "Resolve one operator request as its owner, retaining authenticated transport provenance."
  @spec operator_rule(DB.server(), map(), keyword()) :: map()
  def operator_rule(db, call, opts \\ []) do
    request_id = param(call, :request_id) || param(call, :request)

    with {:ok, answer} <- normalize_operator_answer(call) do
      case DB.transaction_then(
             db,
             fn txn ->
               before = request_in_txn_optional(txn, request_id)
               {result, fact_id} = operator_rule_in_txn(txn, call, request_id, answer, opts)
               after_request = request_in_txn_optional(txn, request_id)

               transition =
                 unless after_request && coordinator_request?(after_request) do
                   changed_decision_transition(
                     before,
                     after_request,
                     call.origin,
                     "operator-rule"
                   )
                 end

               {result, fact_id, List.wrap(transition)}
             end,
             fn txn, {result, fact_id, transitions} ->
               Tightbeam.Wakes.row_commit_in_txn(txn, transitions)

               deliveries =
                 if is_integer(fact_id),
                   do: ConditionFacts.recognize_in_txn(txn, fact_id),
                   else: []

               {result, deliveries}
             end,
             fallback: fn {result, _fact_id, _transitions} -> {result, []} end,
             retry_deliveries: true,
             data_kind: "condition-fact-recognition",
             data_transitions: fn _txn, {result, fact_id, transitions} ->
               {{result, []}, transitions, if(is_integer(fact_id), do: [fact_id], else: [])}
             end
           ) do
        {:ok, {result, deliveries}} ->
          ConditionFacts.complete_deliveries(
            db,
            opts[:scheduler] || Tightbeam.WakeScheduler,
            deliveries
          )

          unless result[:raiser_id] == @coordinator_raiser,
            do: nudge(opts, result[:ruling_fact_id] && [result.ruling_fact_id])

          warn_non_owner_ruling(result, db, call, request_id)

        {:error, error} ->
          raise error
      end
    else
      {:error, reason} -> reason
    end
  end

  @doc false
  def validate_people_decision_in_txn(txn, request_id, sender, work, address, choices) do
    with %{
           kind: "operator",
           status: "open",
           owner_user_id: owner,
           current_raiser_session_key: ^sender
         } = request <- request_in_txn_optional(txn, request_id),
         true <- address == "user:" <> owner,
         true <-
           Enum.all?(choices, fn choice ->
             Enum.any?(request.options, &(&1["label"] == choice["label"]))
           end),
         true <- request.context["workItemId"] == work do
      :ok
    else
      _ ->
        error(
          "invalid",
          "decision must be open, belong to the sender, and name its owner as decider"
        )
    end
  end

  @doc false
  def rule_people_decision_in_txn(txn, message, response, holder) do
    request_id = message["decision_request_id"]
    address = message["answer_rule"]["address"]
    choice = Enum.find(message["choices"], &(&1["id"] == response))

    with %{kind: "operator", status: "open", owner_user_id: owner} = request <-
           request_in_txn_optional(txn, request_id),
         true <- address == "user:" <> owner,
         true <- message["choices"] == [] or is_map(choice) do
      params = if choice, do: %{decision: choice["label"]}, else: %{response: response}

      call = %{
        verb: "operator-rule",
        principal: {:user, owner},
        origin: "process:tightbeam",
        session_key: nil,
        params: Map.put(params, :request_id, request_id)
      }

      with {:ok, answer} <- normalize_operator_answer(call),
           {result, fact_id} <-
             operator_rule_in_txn(txn, call, request_id, answer, defer_people_answer: true),
           false <- Map.has_key?(result, :code) do
        transition =
          unless coordinator_request?(request) do
            changed_decision_transition(
              request,
              request_in_txn(txn, request_id),
              call.origin,
              "operator-rule"
            )
          end

        Wakes.row_commit_in_txn(txn, List.wrap(transition))

        wake_id =
          case Txn.q(
                 txn,
                 """
                 WITH candidates AS (#{WakeStore.condition_candidates_sql("?1", "?2")})
                 SELECT wakes.wakeId FROM candidates c
                 CROSS JOIN wakes ON wakes.wakeId=c.wakeId
                 WHERE sessionKey=?3 AND origin='process:tightbeam'
                   AND #{Tightbeam.WakeMessages.prompt_sql()}=?4 AND state='pending'
                 """,
                 [@terminal_condition_kind, request_id, holder, terminal_notification(request_id)]
               ) do
            [[id]] -> id
            _ -> nil
          end

        {:ok, wake_id, fact_id}
      else
        _ -> :ineligible
      end
    else
      _ -> :ineligible
    end
  end

  defp warn_non_owner_ruling(%{code: _} = result, _db, _call, _request_id), do: result

  defp warn_non_owner_ruling(result, db, call, request_id) when is_map(result) do
    case DB.query(db, "SELECT ownerUserId FROM decision_requests WHERE id = ?1", [request_id]) do
      {:ok, [[owner]]} ->
        caller_owner =
          case call.principal do
            {:user, user} ->
              user

            {:session, session} ->
              case DB.query(db, "SELECT ownerUserId FROM sessions WHERE sessionKey = ?1", [
                     session
                   ]) do
                {:ok, [[user]]} -> user
                _ -> nil
              end

            _ ->
              owner
          end

        if caller_owner != owner do
          warning =
            "#{principal_id(call)} ruled a request owned by #{owner}; the action proceeded."

          Logger.warning(warning)
          Map.put(result, :warning, warning)
        else
          result
        end

      _ ->
        result
    end
  end

  @doc false
  @spec late_ruling_receipt_context_in_txn(Txn.t(), String.t(), String.t(), term()) ::
          :ok | :not_found
  def late_ruling_receipt_context_in_txn(txn, request_id, assignment_id, principal) do
    with %{kind: "operator", status: "ruled", assignment_id: ^assignment_id} = request <-
           request_in_txn_optional(txn, request_id),
         {:ok, accountable_owner} <- late_source_owner_in_txn(txn, request),
         true <- late_route_marker_count_in_txn(txn, request_id) == 1,
         [routed_session] <- late_ruling_wake_sessions_in_txn(txn, request_id),
         true <-
           principal in [
             {:session, routed_session},
             {:session, Org.personal_session_key(accountable_owner)},
             {:user, accountable_owner}
           ] do
      :ok
    else
      _ -> :not_found
    end
  end

  @doc false
  @spec applicable_late_rulings_in_txn(Txn.t(), [String.t()], [String.t()], [String.t()]) ::
          [String.t()]
  def applicable_late_rulings_in_txn(txn, assignment_ids, work_item_ids, carried_ids) do
    {assignment_sql, params} = in_predicate("dr.assignmentId", assignment_ids, [])
    {work_item_sql, params} = in_predicate("source.workItemId", work_item_ids, params)
    {carried_sql, params} = in_predicate("dr.id", carried_ids, params)

    where =
      [assignment_sql, work_item_sql, carried_sql]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" OR ")

    if where == "" do
      []
    else
      txn
      |> Txn.q(
        """
        SELECT dr.id
        FROM decision_requests dr
        JOIN assignments source ON source.id = dr.assignmentId
        WHERE dr.kind = 'operator' AND dr.status = 'ruled'
          AND 1 = (
            SELECT COUNT(*) FROM condition_facts marker
            WHERE marker.kind = 'operator-ruling-late-routed'
              AND marker.scope = dr.id AND marker.origin = 'process:tightbeam'
          )
          AND NOT EXISTS (
            SELECT 1 FROM attests receipt
            WHERE receipt.assignmentId = dr.assignmentId
              AND receipt.kind = 'verdict'
              AND receipt.verdictKind = 'ruling-consumed:' || dr.id
          )
          AND (#{where})
        ORDER BY dr.ruledAt ASC, dr.id ASC
        """,
        params
      )
      |> Enum.map(fn [id] -> id end)
      |> Enum.filter(&canonical_request_id?/1)
    end
  end

  @doc "Withdraw one operator request as its owner or same-owner raiser."
  @spec operator_withdraw(DB.server(), map(), keyword()) :: map()
  def operator_withdraw(db, call, opts \\ []) do
    request_id = param(call, :request_id) || param(call, :request)

    with {:ok, reason} <-
           normalized_required(param(call, :reason), "withdrawal reason is required") do
      {:ok, result} =
        DB.transaction_then(
          db,
          fn txn ->
            before = request_in_txn_optional(txn, request_id)
            result = operator_withdraw_in_txn(txn, call, request_id, reason, opts)
            after_request = request_in_txn_optional(txn, request_id)

            transition =
              changed_decision_transition(before, after_request, call.origin, "operator-withdraw")

            {result, List.wrap(transition)}
          end,
          fn txn, {result, transitions} ->
            Tightbeam.Wakes.row_commit_in_txn(txn, transitions)
            result
          end,
          fallback: fn {result, _transitions} -> result end,
          data_kind: "row-commit-effects",
          data_transitions: fn _txn, {result, transitions} -> {result, transitions} end
        )

      result
    else
      {:error, reason} -> reason
    end
  end

  @doc """
  The SUBORDINATE summons: `escalate/4` that can never raise into the call path (§B3).

  A malfunction's denial is already decided before the summons is attempted, and it
  must return byte-identical whether or not a mind can actually be reached — so a
  hand-off that cannot complete (no accountable owner resolves for the caller's
  principal or origin, the store is unavailable) is RECORDED and swallowed, never
  propagated. That is the difference between an unreachable mind and a call that
  crashes: one is a legible gap, the other is the silent stall §A3 exists to prevent.

  The recording is itself best-effort, for the same reason the deny cannot depend on
  the summons: an observability row that will not land must not become an outage.
  """
  @spec summon(DB.server(), map(), map(), map()) :: {:ok, String.t()} | :error
  def summon(db, call, statute, ctx) do
    {:decision_pending, id} = escalate(db, call, statute, ctx)
    {:ok, id}
  rescue
    error -> summons_failed(db, statute, Exception.message(error))
  catch
    kind, value -> summons_failed(db, statute, "#{kind}: #{inspect(value)}")
  end

  defp summons_failed(db, statute, reason) do
    _ =
      EventLog.lifecycle(
        db,
        "decision_request_failed",
        statute_name(statute),
        String.slice("summons failed: #{reason}", 0, 512)
      )

    :error
  rescue
    exception ->
      log_summons_record_failure(:error, exception)
      :error
  catch
    kind, reason ->
      log_summons_record_failure(kind, reason)
      :error
  end

  # Recording the summons failure must not recurse into another lifecycle write,
  # so the secondary cause goes to the log by class only.
  defp log_summons_record_failure(kind, reason) do
    Logger.warning(
      "decision request summons failure was not recorded (#{Tightbeam.ErrorDiagnostic.log_summary(kind, reason)})"
    )
  end

  ## The agent create-path (fabric §7 `input-needed` carrier; GitHub #11)
  #
  # THE MAXIM: an agent files a question, and keeps its obligation while it
  # waits — the row is data its asker chooses to honor, never a condition the
  # substrate enforces (adjudication-deletion amendment, 2026-08-12).
  #
  # WHAT THIS IS NOT, stated where the code is so a future reader trips over it:
  # nothing in the tree may READ an open `kind = 'agent'` row and act on its
  # existence. Not a completion check, not a turn-end sweep, not an assignment
  # close, not a wake gate. The moment one does, adjudication has been rebuilt
  # with a friendlier face (fabric §10) and this seam is void. Two things hold
  # that down mechanically rather than by promise: the arm above pins every
  # column a gate would need (`parkWakeId`, `rulingFactId`, `decision`) to NULL,
  # and focused tests prove the generic gate reads remain statute-scoped.
  #
  # THE ASKER'S EXITS, all three reachable by the asker alone and none of them
  # anyone else's decision (gate Q3): read the answer when one lands, `withdraw`
  # the question, or simply carry on — the request holds nothing. If the asker
  # sits idle instead, the effort-without-effect rail notices, which is the
  # system working as designed.

  @doc """
  File one agent's question at a named principal. Returns the request row.

  The asked party is `call.session_key` — a session the wire router already
  resolved from `--session`/`--role`/`--user`, so a role's binding and its
  fallback are decided once, at the door, by the machinery `wake` uses.

  ONE COMMIT: the row and the notification that carries it land together or not
  at all (the transactional outbox every other request site owes). The
  notification is elected `input-needed` — the asker said so by asking — so the
  Phase 1 delivery policy batches it to the target's next turn boundary or the
  prodder floor, whichever comes first (§7).
  """
  @spec ask(DB.server(), map()) :: map()
  def ask(db, call) do
    asked_session_key = Map.get(call, :session_key)
    question = param(call, :question)

    with {:ok, asker_session_key} <- asking_session(call),
         {:ok, asked} <- asked_principal(db, asked_session_key, asker_session_key),
         {:ok, text} <- asked_question(question),
         {:ok, concise_ask} <- normalized_optional(param(call, :concise_ask)) do
      file_agent_request(db, %{
        asker_session_key: asker_session_key,
        owner_user_id: owner_user_id!(db, call),
        asked: asked,
        asked_of_role: Map.get(call, :target_role),
        role_fallback: Map.get(call, :role_fallback, false) == true,
        firehose_call: call,
        question: text,
        concise_ask: concise_ask,
        assignment_id: assignment_id(call)
      })
    else
      {:error, error} -> error
    end
  end

  @doc """
  Answer one open agent question.

  An ANSWER, not a ruling: it authorizes nothing, spends nothing, unparks
  nothing, and fires no condition fact. It writes the text, names who wrote it,
  and wakes the asker — which is the whole of what the substrate owes here.

  Any authenticated agent session may answer an ordinary request when it holds
  the request's exact id. A cannot-proceed request is narrower: only its asked
  session, or the asked owner user, may answer because that answer settles the
  standing condition. A user principal keeps the existing asked-owner boundary.

  Kind and principal standing are checked before a non-agent row is revealed.
  A nonexistent id, a non-agent id, and an agent question outside a user's
  existing expecter boundary are one identical refusal. An authenticated agent
  session holding the complete agent-request id has response standing.
  """
  @spec answer(DB.server(), map()) :: map()
  def answer(db, call) do
    request_id = param(call, :request_id) || param(call, :request)
    text = param(call, :answer)

    case get_raw(db, request_id) do
      %{kind: "agent"} = request ->
        if answer_reader?(call, request) do
          cond do
            not (is_binary(text) and String.trim(text) != "") ->
              error("invalid", "an answer requires text")

            request.status == "answered" and request.answered_by == principal_id(call) and
                request.answer == String.trim(text) ->
              observed_agent_retry(db, call, request)

            request.status != "open" ->
              error("not_open", "decision request is not open")

            true ->
              answer_open(
                db,
                request,
                String.trim(text),
                principal_id(call),
                call
              )
          end
        else
          error("not_found", "decision request not found")
        end

      _ ->
        error("not_found", "decision request not found")
    end
  end

  @doc """
  Return one open agent question because the reader lacks enough information.

  A return is a terminal, reasoned disposition of the exact immutable request,
  not an answer or ruling. The same principal boundary as `answer/2` applies.
  """
  @spec return_request(DB.server(), map()) :: map()
  def return_request(db, call) do
    request_id = param(call, :request_id) || param(call, :request)
    reason = param(call, :reason)

    case get_raw(db, request_id) do
      %{kind: "agent"} = request ->
        if decision_reader?(call, request) do
          if cannot_proceed_request?(request) do
            cannot_proceed_decision_error()
          else
            by = principal_id(call)

            case trimmed_reason(reason) do
              {:ok, text} ->
                cond do
                  request.status == "open" ->
                    return_open(db, request, text, by, call)

                  request.status == "returned" and request.returned_by == by and
                      request.return_reason == text ->
                    observed_agent_retry(db, call, request)

                  true ->
                    error("not_open", "decision request is not open")
                end

              {:error, error} ->
                error
            end
          end
        else
          error("not_found", "decision request not found")
        end

      _ ->
        error("not_found", "decision request not found")
    end
  end

  # Agent requests retain their addressed notification in the filing transaction.
  defp file_agent_request(db, input) do
    case DB.transaction_then(
           db,
           fn txn ->
             case file_agent_request_in_txn(txn, input) do
               %{request: _request} = filed ->
                 filed

               error ->
                 error
             end
           end,
           fn txn, result ->
             Wakes.row_commit_in_txn(txn, [])
             result
           end,
           data_kind: "row-commit-effects"
         ) do
      {:ok, %{request: request}} -> request
      {:ok, error} -> error
      {:error, reason} -> raise "agent request transaction failed: #{inspect(reason)}"
    end
  end

  @doc false
  def file_agent_request_in_txn(%Txn{} = txn, input) do
    raised_at = now()
    request_id = "dr_" <> Tightbeam.Id.uuid4()

    context =
      JSON.encode!(%{
        "verb" => Map.get(input, :verb, "ask"),
        "askedOfSessionKey" => input.asked.session_key,
        "askedOfRole" => input.asked_of_role,
        "roleFallback" => input.role_fallback
      })

    with {:ok, about} <-
           asked_about_in_txn(txn, input.assignment_id, input.asker_session_key) do
      resolved_input = Map.put(input, :assignment_id, about)

      Txn.q(
        txn,
        """
        INSERT INTO decision_requests
          (id, kind, raiserId, raiserSessionKey, ownerUserId, assignmentId,
           expecterSessionKey, expecterUserId, raisedAt, deadlineAt,
           question, context, status, askedOfRole, rowSchemaRevision, conciseAsk)
        VALUES (?1, 'agent', ?2, ?3, ?4, ?5, ?6, ?7, ?8, NULL, ?9, ?10, 'open', ?11, 2, ?12)
        """,
        [
          request_id,
          "session:" <> resolved_input.asker_session_key,
          resolved_input.asker_session_key,
          resolved_input.owner_user_id,
          resolved_input.assignment_id,
          resolved_input.asked.session_key,
          resolved_input.asked.owner_user_id,
          raised_at,
          resolved_input.question,
          context,
          resolved_input.asked_of_role,
          Map.get(resolved_input, :concise_ask)
        ]
      )

      EventLog.lifecycle_in_txn(
        txn,
        "decision_request_asked",
        request_id,
        "asker=session:#{resolved_input.asker_session_key} askedOf=#{resolved_input.asked.session_key} " <>
          "role=#{resolved_input.asked_of_role || "nil"} assignment=#{resolved_input.assignment_id || "nil"}"
      )

      file_filing_fact_in_txn(
        txn,
        request_in_txn(txn, request_id),
        "session:" <> resolved_input.asker_session_key,
        Map.get(input, :verb, "ask")
      )

      wake =
        if Map.get(input, :verb) == "cannot-proceed" do
          Wakes.schedule_in_txn(txn, %{
            session_key: resolved_input.asked.session_key,
            assignment_id: resolved_input.assignment_id,
            origin: "session:" <> resolved_input.asker_session_key,
            prompt: ask_notification(request_id, resolved_input),
            due_at: raised_at,
            target_gate: 0,
            class: "input-needed",
            obligation_ref: Wakes.decision_request_notice_ref(request_id)
          })
        else
          Wakes.schedule_in_txn(txn, %{
            session_key: resolved_input.asked.session_key,
            origin: "session:" <> resolved_input.asker_session_key,
            prompt: ask_notification(request_id, resolved_input),
            due_at: raised_at,
            target_gate: 0,
            obligation_ref: Wakes.decision_request_notice_ref(request_id),
            class: "input-needed"
          })
        end

      request = request_in_txn(txn, request_id)
      firehose_call = Map.get(input, :firehose_call)

      Publisher.maybe_accepted_in_txn(txn, firehose_call, request)

      request =
        publish_decision_transition_in_txn(
          txn,
          nil,
          request,
          Map.get(firehose_call || %{}, :firehose_hub, Hub)
        )

      %{request: request, wake: wake}
    else
      {:error, error} -> error
    end
  end

  @doc false
  def settle_agent_request_in_txn(%Txn{} = txn, request_id, by, reason) do
    settled_at = now()
    request = request_in_txn(txn, request_id)

    Txn.q(
      txn,
      """
      UPDATE decision_requests
      SET status='withdrawn', withdrawnBy=?2, withdrawnReason=?3, withdrawnAt=?4
      WHERE id=?1 AND kind='agent' AND status='open'
      """,
      [request_id, by, reason, settled_at]
    )

    if Txn.changes(txn) == 1 do
      settled = request_in_txn(txn, request_id)
      _settled = publish_decision_transition_in_txn(txn, request, settled)

      DB.record_row_commit(
        txn,
        decision_transition(request, "open", "withdrawn", by, "withdraw")
      )

      EventLog.lifecycle_in_txn(
        txn,
        "decision_request_withdrawn",
        request_id,
        "by=#{by} reason=#{reason}"
      )
    end

    :ok
  end

  defp observed_agent_retry(db, call, request) do
    {:ok, result} =
      DB.transaction(db, fn txn ->
        Publisher.maybe_observed_accepted_in_txn(txn, call)
        request
      end)

    result
  end

  defp answer_open(db, request, text, answered_by, call) do
    answered_at = now()

    {:ok, result} =
      DB.transaction_then(
        db,
        fn txn ->
          before = request_in_txn(txn, request.id)

          Txn.q(
            txn,
            """
            UPDATE decision_requests
            SET status = 'answered', answer = ?2, answeredBy = ?3, answeredAt = ?4
            WHERE id = ?1 AND kind = 'agent' AND status = 'open'
            """,
            [request.id, text, answered_by, answered_at]
          )

          if Txn.changes(txn) == 1 do
            if cannot_proceed_request?(before) do
              Wakes.clear_decision_request_notice_in_txn(txn, request.id)

              :ok =
                Tightbeam.Assignments.settle_cannot_proceed_by_answer_in_txn(
                  txn,
                  request.id,
                  answered_by,
                  answered_at
                )
            end

            EventLog.lifecycle_in_txn(
              txn,
              "decision_request_answered",
              request.id,
              "by=#{answered_by} askedOf=#{request.expecter_session_key}"
            )

            # Preserve the asker's existing prompt wake; the state notice below
            # is a separate best-effort snapshot for Firehose clients.
            Wakes.schedule_in_txn(txn, %{
              session_key: request.current_raiser_session_key,
              origin: "process:tightbeam",
              prompt: answer_notification(request, text, answered_by),
              due_at: answered_at,
              target_gate: 0
            })

            answered = request_in_txn(txn, request.id)
            Publisher.maybe_accepted_in_txn(txn, call, answered)

            answered =
              publish_decision_transition_in_txn(
                txn,
                before,
                answered,
                Map.get(call, :firehose_hub, Hub),
                call
              )

            DB.record_row_commit(
              txn,
              decision_transition(before, "open", "answered", answered_by, "answer")
            )

            answered
          else
            current = request_in_txn(txn, request.id)

            if current.status == "answered" and current.answered_by == answered_by and
                 current.answer == text do
              Publisher.maybe_observed_accepted_in_txn(txn, call)
              current
            else
              error("not_open", "decision request is not open")
            end
          end
        end,
        fn txn, result ->
          Wakes.row_commit_in_txn(txn, [])
          result
        end,
        data_kind: "row-commit-effects"
      )

    result
  end

  defp return_open(db, request, reason, returned_by, call) do
    returned_at = now()

    {:ok, result} =
      DB.transaction_then(
        db,
        fn txn ->
          before = request_in_txn(txn, request.id)

          Txn.q(
            txn,
            """
            UPDATE decision_requests
            SET status = 'returned', returnedBy = ?2, returnReason = ?3, returnedAt = ?4
            WHERE id = ?1 AND kind = 'agent' AND status = 'open'
            """,
            [request.id, returned_by, reason, returned_at]
          )

          if Txn.changes(txn) == 1 do
            EventLog.lifecycle_in_txn(
              txn,
              "decision_request_returned",
              request.id,
              "by=#{returned_by} askedOf=#{request.expecter_session_key}"
            )

            Wakes.schedule_in_txn(txn, %{
              session_key: request.current_raiser_session_key,
              origin: "process:tightbeam",
              prompt: return_notification(request, reason, returned_by),
              due_at: returned_at,
              target_gate: 0
            })

            returned = request_in_txn(txn, request.id)
            Publisher.maybe_accepted_in_txn(txn, call, returned)

            returned =
              publish_decision_transition_in_txn(
                txn,
                before,
                returned,
                Map.get(call, :firehose_hub, Hub),
                call
              )

            DB.record_row_commit(
              txn,
              decision_transition(before, "open", "returned", returned_by, "return")
            )

            returned
          else
            current = request_in_txn(txn, request.id)

            if current.status == "returned" and current.returned_by == returned_by and
                 current.return_reason == reason do
              Publisher.maybe_observed_accepted_in_txn(txn, call)
              current
            else
              error("not_open", "decision request is not open")
            end
          end
        end,
        fn txn, result ->
          Wakes.row_commit_in_txn(txn, [])
          result
        end,
        data_kind: "row-commit-effects"
      )

    result
  end

  defp trimmed_reason(reason) when is_binary(reason) do
    case String.trim(reason) do
      "" -> {:error, error("invalid", "a return reason is required")}
      text -> {:ok, text}
    end
  end

  defp trimmed_reason(_reason),
    do: {:error, error("invalid", "a return reason is required")}

  defp asking_session(%{principal: {:session, key}}), do: {:ok, key}

  defp asking_session(_call),
    do: {:error, error("not_session", "ask is filed by a session; a user wakes directly")}

  defp asked_principal(_db, key, key),
    do: {:error, error("invalid", "an agent cannot ask itself")}

  defp asked_principal(db, key, _asker) when is_binary(key) do
    case Org.get(db, key) do
      %{owner_user_id: owner} when is_binary(owner) ->
        {:ok, %{session_key: key, owner_user_id: owner}}

      _ ->
        {:error, error("not_found", "unknown target session: #{key}")}
    end
  end

  defp asked_principal(_db, _key, _asker),
    do: {:error, error("missing_target", "ask requires a session, role or user target")}

  defp asked_question(text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:error, error("invalid", "a question requires text")}
      trimmed -> {:ok, trimmed}
    end
  end

  defp asked_question(_text), do: {:error, error("invalid", "a question requires text")}

  # `--about` is a REFERENCE the asker chose to attach, and an unknown one is a
  # refusal rather than a silently dropped column (report dirt, never accommodate
  # it). It attributes the question in the execution map's telemetry; it gates
  # nothing there either.
  #
  # A bare existence check let an outsider name ANY assignment id, filing a
  # question that associates it with private work it has no standing to
  # reference — and an existing-but-invisible id filed successfully while a
  # nonexistent one refused, which is an existence oracle on top (Sol xhigh
  # review, finding 5). There is no general assignment-visibility predicate in
  # this codebase to reuse (`assignment-get` itself is unscoped), so this is
  # the minimal one: the asker must hold the assignment, have opened it, or be
  # the one it reviews. Both an invisible id and a nonexistent one refuse
  # identically. This lane intentionally accepts only the exact id; prefix/cursor
  # resolution belongs to the excluded read-surface work.
  defp asked_about_in_txn(_txn, nil, _asker_session_key), do: {:ok, nil}

  defp asked_about_in_txn(txn, id, asker_session_key) when is_binary(id) do
    if askable_assignment_in_txn?(txn, id, asker_session_key),
      do: {:ok, id},
      else: {:error, error("not_found", "unknown assignment: #{id}")}
  end

  defp asked_about_in_txn(_txn, _supplied, _asker_session_key),
    do: {:error, error("invalid", "--about takes an assignment id")}

  defp askable_assignment_in_txn?(txn, assignment_id, asker_session_key) do
    case Txn.q(
           txn,
           "SELECT holderKey, COALESCE(currentOpenerSessionKey,openedBySession), reviewsAssignmentId FROM assignments WHERE id = ?1",
           [assignment_id]
         ) do
      [[holder_key, opened_by_session, reviews_id]] ->
        holder_key == asker_session_key or
          opened_by_session == asker_session_key or
          (is_binary(reviews_id) and reviewed_holder_in_txn?(txn, reviews_id, asker_session_key))

      [] ->
        false
    end
  end

  # The assignment named by `--about` reviews another one: the session being
  # reviewed is legitimately referenced by that review even though it holds
  # neither the review assignment nor opened it.
  defp reviewed_holder_in_txn?(txn, reviewed_assignment_id, asker_session_key) do
    case Txn.q(txn, "SELECT holderKey FROM assignments WHERE id = ?1", [reviewed_assignment_id]) do
      [[holder_key]] -> holder_key == asker_session_key
      [] -> false
    end
  end

  defp decision_reader?(%{principal: {:process, _}}, _request), do: true

  defp decision_reader?(%{principal: {:session, _key}}, _request), do: true

  defp answer_reader?(%{principal: {:session, _key}}, _request), do: true

  defp answer_reader?(call, request), do: decision_reader?(call, request)

  defp decision_reader?(%{principal: {:user, user_id}}, request),
    do: user_id == request.expecter_user_id

  defp decision_reader?(_call, _request), do: false

  @doc "Canonical authenticated responder id for decision-request audit fields."
  @spec principal_id(map() | {:session, String.t()} | {:user, String.t()}) :: String.t() | nil
  def principal_id(%{principal: principal}), do: principal_id(principal)
  def principal_id({:session, key}), do: "session:" <> key
  def principal_id({:user, user_id}), do: "user:" <> user_id
  def principal_id({:process, value}), do: "process:#{value}"
  def principal_id(_principal), do: nil

  defp ask_notification(request_id, input) do
    about = if input.assignment_id, do: "\nAbout: #{input.assignment_id}", else: ""

    action =
      if Map.get(input, :verb) == "cannot-proceed",
        do:
          "\nResolve or dispose the exact assignment named above; this request cannot be answered as prose.",
        else: "\nAnswer with: tightbeam answer --request #{request_id} --answer \"<text>\""

    "Question #{request_id} from session:#{input.asker_session_key}.\n" <>
      input.question <>
      about <>
      action
  end

  defp answer_notification(request, text, answered_by) do
    "Question #{request.id} was answered by #{answered_by}.\n" <>
      "You asked: #{request.question}\n" <>
      "Answer: #{text}"
  end

  defp return_notification(request, reason, returned_by) do
    "Question #{request.id} was returned by #{returned_by} for insufficient information.\n" <>
      "You asked: #{request.question}\n" <>
      "Reason: #{reason}\n" <>
      "Revise or replace it by filing a new tightbeam ask; this request remains returned."
  end

  @doc "Spend one ruled authorization. Batch rollback is deliberately not provided."
  @spec consume(DB.server(), String.t(), String.t(), String.t()) :: boolean()
  def consume(db, ruling_id, verb \\ "rule", principal \\ "process:tightbeam") do
    {:ok, consumed?} =
      DB.transaction_then(
        db,
        fn txn -> consume_in_txn(txn, ruling_id, verb, principal) end,
        fn txn, consumed? ->
          Tightbeam.Wakes.row_commit_in_txn(txn, DB.take_row_commits(txn))
          consumed?
        end,
        data_kind: "row-commit-effects"
      )

    consumed?
  end

  @doc false
  def consume_in_txn(%Txn{} = txn, ruling_id, verb, principal) do
    request = request_in_txn_optional(txn, ruling_id)

    Txn.q(
      txn,
      "UPDATE decision_requests SET status='consumed', consumedAt=?2 WHERE id=?1 AND kind='statute' AND status='ruled'",
      [ruling_id, now()]
    )

    consumed? = Txn.changes(txn) == 1

    if consumed? do
      consumed = request_in_txn(txn, ruling_id)
      publish_decision_transition_in_txn(txn, request, consumed)

      # Transaction owners forward this transition through post-commit recognition.
      DB.record_row_commit(
        txn,
        decision_transition(request, "ruled", "consumed", principal, verb)
      )
    end

    consumed?
  end

  @doc "Rule one open request. `:authorized` is supplied by Gateway's admin axis."
  @spec rule(DB.server(), map(), keyword()) :: map()
  def rule(db, call, opts \\ []) do
    request_id = param(call, :request_id) || param(call, :request)
    request = get_raw(db, request_id)

    case request && request.kind do
      "effort" ->
        error("invalid", "effort requests are retired")

      "operator" ->
        error("invalid", "operator requests use operator-rule")

      "agent" ->
        if Keyword.get(opts, :authorized, false),
          do: error("invalid", "agent questions are answered, not ruled"),
          else: error("not_owner", "admin owner required")

      _ ->
        with true <- Keyword.get(opts, :authorized, false),
             request when not is_nil(request) <- request,
             {:ok, decision} <- resolve_decision(request, param(call, :decision)) do
          case request.status do
            status when status in ["ruled", "consumed"] and request.decision == decision ->
              publish_request_replay(db, call, request)

            "open" ->
              rule_open(
                db,
                request,
                decision,
                param(call, :rationale),
                call.origin,
                Keyword.put(opts, :firehose_call, call)
              )

            _ ->
              error("not_open", "decision request is not open")
          end
        else
          false -> error("not_owner", "admin owner required")
          nil -> error("not_found", "decision request not found")
          {:error, error} -> error
        end
    end
  end

  @doc "Grant a request-driven or pre-emptive raiser-scoped waiver."
  @spec waive(DB.server(), map(), keyword()) :: map()
  def waive(db, call, opts \\ []) do
    if Keyword.get(opts, :authorized, false) do
      request_id = param(call, :request_id) || param(call, :request)

      case request_id && get_raw(db, request_id) do
        nil ->
          session_key = param(call, :session_key) || param(call, :session)
          statute_name = param(call, :statute_name) || param(call, :statute)
          target_raiser_id = if is_binary(session_key), do: "session:" <> session_key

          if is_binary(session_key) and is_binary(statute_name) do
            grant_waiver(db, target_raiser_id, statute_name, call, "preemptive", opts)
          else
            error("invalid", "waive requires --request or --session with --statute")
          end

        %{kind: "effort"} ->
          error("invalid", "effort requests cannot be waived")

        %{kind: "operator"} ->
          error("invalid", "operator requests cannot be waived")

        %{kind: "agent"} ->
          error("invalid", "agent questions are answered, not waived")

        request ->
          grant_waiver(db, request.raiser_id, request.statute_name, call, "request", opts)
      end
    else
      error("not_owner", "admin owner required")
    end
  end

  @doc "Prospectively revoke one waiver."
  @spec revoke_waiver(DB.server(), map(), keyword()) :: map()
  def revoke_waiver(db, call, opts \\ []) do
    if Keyword.get(opts, :authorized, false) do
      waiver_id = param(call, :waiver_id) || param(call, :waiver)
      revoked_at = now()

      revoke_waiver_as_owner(db, waiver_id, call.origin, revoked_at)
    else
      error("not_owner", "admin owner required")
    end
  end

  defp revoke_waiver_as_owner(db, waiver_id, origin, revoked_at) do
    {:ok, result} =
      DB.transaction(db, fn txn ->
        Txn.q(
          txn,
          "UPDATE escalation_waivers SET revokedBy = ?2, revokedAt = ?3 WHERE id = ?1 AND revokedAt IS NULL",
          [waiver_id, origin, revoked_at]
        )

        if Txn.changes(txn) == 1 do
          EventLog.lifecycle_in_txn(txn, "waiver_revoked", waiver_id, "by=#{origin}")
          waiver_in_txn(txn, waiver_id)
        else
          error("not_open", "waiver is not live")
        end
      end)

    result
  end

  @doc "Withdraw an open request as its canonical raiser."
  @spec withdraw(DB.server(), map()) :: map()
  def withdraw(db, call) do
    request_id = param(call, :request_id) || param(call, :request)
    reason = param(call, :reason)

    cond do
      not (is_binary(reason) and reason != "") ->
        error("invalid", "withdrawal reason is required")

      true ->
        case get_raw(db, request_id) do
          nil ->
            error("not_found", "decision request not found")

          %{kind: "effort"} ->
            error("invalid", "effort requests are retired")

          %{kind: "operator"} ->
            error("invalid", "operator requests require operator-withdraw")

          request ->
            if cannot_proceed_request?(request),
              do: cannot_proceed_decision_error(),
              else: withdraw_open(db, Map.put(request, :firehose_call, call), call.origin, reason)
        end
    end
  end

  defp cannot_proceed_request?(%{context: %{"verb" => "cannot-proceed"}}), do: true
  defp cannot_proceed_request?(_request), do: false

  defp cannot_proceed_decision_error do
    error(
      "cannot_proceed_standing",
      "cannot-proceed requests cannot be returned or withdrawn; settle them with an authorized answer, exact release fact, or assignment disposition"
    )
  end

  @doc "Withdraw open requests and revoke live waivers for one retired session raiser."
  @spec withdraw_for_retired(DB.server(), String.t()) :: :ok
  def withdraw_for_retired(db, session_key) do
    raiser_id = "session:" <> session_key
    at = now()

    {:ok, :ok} =
      DB.transaction_then(
        db,
        fn txn ->
          withdraw_retiring_requests_in_txn(txn, session_key, at)

          waivers =
            Txn.q(
              txn,
              "SELECT id FROM escalation_waivers WHERE raiserId = ?1 AND revokedAt IS NULL",
              [raiser_id]
            )

          Enum.each(waivers, fn [id] ->
            Txn.q(
              txn,
              "UPDATE escalation_waivers SET revokedBy = 'process:tightbeam', revokedAt = ?2 WHERE id = ?1 AND revokedAt IS NULL",
              [id, at]
            )

            if Txn.changes(txn) == 1 do
              EventLog.lifecycle_in_txn(txn, "waiver_revoked", id, "by=process:tightbeam")
            end
          end)

          :ok
        end,
        fn txn, :ok -> Tightbeam.Wakes.row_commit_in_txn(txn, []) end,
        fallback: fn :ok -> :ok end,
        data_kind: "row-commit-effects"
      )

    :ok
  end

  @doc false
  def withdraw_retiring_requests_in_txn(%Txn{} = txn, session_key, at) do
    txn
    |> withdraw_requests_in_txn(session_key, at)
    |> Enum.each(&DB.record_row_commit(txn, &1))
  end

  defp withdraw_requests_in_txn(txn, session_key, at) do
    rows =
      Txn.q(
        txn,
        "SELECT id, ownerUserId, context FROM decision_requests WHERE COALESCE(currentRaiserSessionKey,raiserSessionKey) = ?1 AND kind != 'operator' AND status = 'open'",
        [session_key]
      )
      |> Enum.reject(fn [_id, _owner_user_id, context] ->
        match?(%{"verb" => "cannot-proceed"}, decode_json_safe(context))
      end)

    withdrawn_rows =
      Enum.filter(rows, fn [id, _owner_user_id, _context] ->
        Txn.exec(txn, "SAVEPOINT retired_request")

        try do
          request = request_in_txn(txn, id)

          Txn.q(
            txn,
            "UPDATE decision_requests SET status = 'withdrawn', withdrawnBy = 'process:tightbeam', withdrawnReason = 'raiser-retired', withdrawnAt = ?2 WHERE id = ?1 AND status = 'open'",
            [id, at]
          )

          if Txn.changes(txn) == 1 do
            withdrawn = request_in_txn(txn, id)
            _withdrawn = publish_decision_transition_in_txn(txn, request, withdrawn)

            EventLog.lifecycle_in_txn(
              txn,
              "decision_request_withdrawn",
              id,
              "by=process:tightbeam reason=raiser-retired"
            )
          end

          Txn.exec(txn, "RELEASE retired_request")
          true
        rescue
          error ->
            Txn.exec(txn, "ROLLBACK TO retired_request")
            Txn.exec(txn, "RELEASE retired_request")

            Logger.warning(
              "decision request #{id} withdrawal unresolved: #{Exception.message(error)}"
            )

            false
        end
      end)

    Enum.map(withdrawn_rows, fn [id, owner_user_id, _context] ->
      decision_transition(
        %{id: id, owner_user_id: owner_user_id},
        "open",
        "withdrawn",
        "process:tightbeam",
        "retire"
      )
    end)
  end

  @doc """
  Effect-free: the ids of this statute's currently open episodes.

  A read only — the ordering decision over these ids belongs to `Tightbeam.RailEpisodes`,
  the single writer, which is the only caller. Nothing here compares positions or decides
  what is stale; that is exactly the logic that must not live in SQL.
  """
  @spec open_episodes(DB.server(), String.t()) :: [String.t()]
  def open_episodes(db, statute_name) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT id FROM decision_requests WHERE statuteName = ?1 AND raiserId = 'process:tightbeam' AND actionKey LIKE ?2 AND status = 'open'",
        [statute_name, @episode_prefix <> "%"]
      )

    Enum.map(rows, fn [id] -> id end)
  end

  @doc """
  Withdraw the named episodes as `sensor-recovered`. Called ONLY by the single writer.

  Dark-factory recovery: the episode exists because a check stopped rendering verdicts, so
  an observed verdict IS the repair, and demanding an operator verb to acknowledge a
  sensor that already healed is the stall the episode was meant to prevent. Withdrawal,
  not a ruling: nothing was decided, the question expired.

  WHICH episodes is not decided here. The writer has already chosen them by comparing each
  episode's newest summons against a position minted before the check ran; this call only
  enacts that choice. `status = 'open'` still guards the UPDATE, so a ruling that landed
  first wins and is not overwritten.

  THE MIRROR CASE IS RULED ACCEPTED — do not "fix" it. A summons evaluated before a
  healthy close but landing after it opens an episode for a sensor that has already
  recovered. That is ACCEPTED BOUNDED STALENESS, not a defect (§A3/§B, ruled 2026-07-29):
  the malfunction genuinely occurred and genuinely denied a call, so the summons is
  truthful, and the next healthy evaluation closes it.
  """
  @spec withdraw_episodes(DB.server(), [String.t()], String.t()) :: :ok
  def withdraw_episodes(_db, [], _statute_name), do: :ok

  def withdraw_episodes(db, ids, statute_name) do
    {:ok, :ok} =
      DB.transaction_then(
        db,
        fn txn ->
          transitions =
            Enum.flat_map(ids, fn id ->
              request = request_in_txn_optional(txn, id)

              Txn.q(
                txn,
                "UPDATE decision_requests SET status = 'withdrawn', withdrawnBy = 'process:tightbeam', withdrawnReason = 'sensor-recovered', withdrawnAt = ?2 WHERE id = ?1 AND status = 'open'",
                [id, now()]
              )

              if Txn.changes(txn) == 1 do
                withdrawn = request_in_txn(txn, id)
                _withdrawn = publish_decision_transition_in_txn(txn, request, withdrawn)

                EventLog.lifecycle_in_txn(
                  txn,
                  "decision_request_withdrawn",
                  id,
                  "by=process:tightbeam reason=sensor-recovered statute=#{statute_name}"
                )

                [decision_transition(request, "open", "withdrawn", "process:tightbeam", "attest")]
              else
                []
              end
            end)

          transitions
        end,
        fn txn, transitions ->
          Tightbeam.Wakes.row_commit_in_txn(txn, transitions)
          :ok
        end,
        fallback: fn _transitions -> :ok end,
        data_kind: "row-commit-effects",
        data_transitions: fn _txn, transitions -> {:ok, transitions} end
      )

    :ok
  end

  @doc "Boot backstop for retirement casts lost across a crash."
  @spec recover_retired(DB.server()) :: :ok
  def recover_retired(db \\ DB) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT s.sessionKey FROM sessions s WHERE s.state = 'retired' AND (EXISTS (SELECT 1 FROM decision_requests dr WHERE COALESCE(dr.currentRaiserSessionKey,dr.raiserSessionKey) = s.sessionKey AND dr.kind != 'operator' AND dr.status = 'open') OR EXISTS (SELECT 1 FROM escalation_waivers ew WHERE ew.raiserId = 'session:' || s.sessionKey AND ew.revokedAt IS NULL))"
      )

    Enum.each(rows, fn [key] ->
      try do
        withdraw_for_retired(db, key)
      rescue
        error ->
          Logger.warning(
            "retired session #{key} recovery unresolved: #{Exception.message(error)}"
          )
      end
    end)

    :ok
  end

  @doc """
  Validate a `--status` filter for `list/4` at the verb edge. `nil` (absent) defaults
  to "open"; a legal status or the "all" sentinel passes through; anything else refuses
  and names the legal set, so a typo cannot silently return an empty list.
  """
  @spec list_status(String.t() | nil) :: {:ok, String.t()} | map()
  def list_status(nil), do: {:ok, "open"}
  def list_status(status) when status in @list_status_filters, do: {:ok, status}

  def list_status(status),
    do:
      error(
        "invalid",
        "unknown status #{inspect(status)}; legal: #{Enum.join(@list_status_filters, ", ")}"
      )

  @doc """
  List visible decision requests. Owner/admin and raiser visibility are disjoint
  filters.
  """
  @spec list(DB.server(), map(), String.t() | nil, keyword()) :: [map()] | map()
  def list(db, call, status \\ "open", opts \\ []) do
    {where, params} = visibility(db, call, Keyword.get(opts, :owner_user_id))

    # nil and the "all" sentinel both mean "no status filter". A concrete status filters
    # to that one value; "all" as a literal never matches a row, so it must not reach SQL.
    {status_clause, params} =
      if is_binary(status) and status != "all" do
        {" AND status = ?#{length(params) + 1}", params ++ [status]}
      else
        {"", params}
      end

    case DB.transaction(db, fn txn ->
           rows =
             Txn.q(
               txn,
               "SELECT #{@request_columns} FROM decision_requests WHERE (#{where})#{status_clause} ORDER BY rowid DESC",
               params
             )

           terminal_project_rows_in_txn(txn, rows, :list, observer_principal(call))
         end) do
      {:ok, result} -> result
      {:error, %IntegrityEvidenceConflict{}} -> integrity_evidence_error("conflict")
      {:error, %IntegrityEvidenceUnavailable{}} -> integrity_evidence_error("unavailable")
      {:error, error} -> raise error
    end
  end

  @doc "Read one owner-scoped page of open coordinator holds for reconnect reconciliation."
  def coordinator_catchup(db, %{principal: {kind, id}} = call)
      when kind in [:user, :session] and is_binary(id) do
    params = call.params
    limit = Map.get(params, :limit, 50)

    with true <- Map.keys(params) -- [:limit, :page_cursor] == [],
         true <- is_integer(limit) and limit in 1..100,
         {:ok, boundary_sql, boundary_params} <-
           coordinator_catchup_boundary(params[:page_cursor]) do
      case DB.transaction(db, fn txn ->
             owner =
               case kind do
                 :user ->
                   id

                 :session ->
                   case Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [id]) do
                     [[owner]] -> owner
                     [] -> nil
                   end
               end

             rows =
               Txn.q(
                 txn,
                 """
                 SELECT #{@request_columns}
                 FROM decision_requests
                 WHERE kind='operator' AND raiserId=? AND ownerUserId=? AND status='open'
                 """ <> boundary_sql <> " ORDER BY raisedAt, id LIMIT ?",
                 [@coordinator_raiser, owner] ++ boundary_params ++ [limit + 1]
               )

             {page, overflow} = Enum.split(rows, limit)
             parsed = Enum.map(page, &request_from_row/1)

             result =
               terminal_project_requests_in_txn(
                 txn,
                 parsed,
                 :coordinator_catchup,
                 observer_principal(call)
               )

             result = if is_list(result), do: %{decision_requests: result}, else: result

             cursor =
               if overflow != [] do
                 last = List.last(parsed)
                 %{raised_at: last.raised_at, request_id: last.id}
               end

             Map.put(result, :next_cursor, cursor)
           end) do
        {:ok, result} -> result
        {:error, error} -> raise error
      end
    else
      _ ->
        error(
          "invalid",
          "catch-up requires limit 1..100 and an optional raisedAt/requestId cursor"
        )
    end
  end

  def coordinator_catchup(_db, _call),
    do: error("forbidden", "catch-up requires an authenticated user or session")

  defp coordinator_catchup_boundary(nil), do: {:ok, "", []}

  defp coordinator_catchup_boundary(%{"raisedAt" => raised_at, "requestId" => id} = cursor)
       when map_size(cursor) == 2 and is_integer(raised_at) and is_binary(id) and id != "" do
    {:ok, " AND (raisedAt, id) > (?, ?)", [raised_at, id]}
  end

  defp coordinator_catchup_boundary(_cursor), do: :error

  @doc """
  Fetch one visible decision request including its halted-call context.
  """
  @spec get(DB.server(), map(), String.t(), keyword()) :: map() | nil
  def get(db, call, id, opts \\ [])

  def get(db, call, id, opts) do
    {where, params} = visibility(db, call, Keyword.get(opts, :owner_user_id))

    result =
      case DB.transaction(db, fn txn ->
             rows =
               Txn.q(
                 txn,
                 "SELECT #{@request_columns} FROM decision_requests WHERE id = ?1 AND (#{shift_params(where)})",
                 [id | params]
               )

             case rows do
               [row] ->
                 terminal_project_rows_in_txn(txn, [row], :detail, observer_principal(call))

               [] ->
                 nil
             end
           end) do
        {:ok, result} -> result
        {:error, %IntegrityEvidenceConflict{}} -> integrity_evidence_error("conflict")
        {:error, %IntegrityEvidenceUnavailable{}} -> integrity_evidence_error("unavailable")
        {:error, error} -> raise error
      end

    case result do
      [request] -> request
      other -> other
    end
  end

  @doc "Fetch one decision request by its complete id without changing visibility policy."
  @spec raw_by_id(DB.server(), String.t() | nil) :: map() | nil
  def raw_by_id(db, id), do: attach_operator_fyis(db, get_raw(db, id))

  @doc false
  @spec raw_by_id_in_txn(Txn.t(), String.t() | nil) :: map() | nil
  def raw_by_id_in_txn(txn, id) do
    case Txn.q(txn, "SELECT #{@request_columns} FROM decision_requests WHERE id = ?1", [id]) do
      [row] -> attach_operator_fyis(txn, request_from_row(row))
      [] -> nil
    end
  end

  defp attach_operator_fyis(db, %{kind: "operator"} = request),
    do: RecordFyis.attach(db, "decision_request", request)

  defp attach_operator_fyis(_db, request), do: request

  @doc false
  @spec publish_decision_transition_in_txn(Txn.t(), map() | nil, map()) :: map()
  @spec publish_decision_transition_in_txn(Txn.t(), map() | nil, map(), term()) :: map()
  def publish_decision_transition_in_txn(%Txn{} = txn, before, after_row, hub \\ Hub, call \\ %{}) do
    after_row = request_in_txn(txn, after_row.id)
    publish_lifecycle_transition_in_txn(txn, before, after_row, hub, call)

    if before && before.status == "open" && after_row.status != "open" do
      Wakes.clear_decision_request_notice_in_txn(txn, after_row.id)
    end

    if public_transition_candidate?(before, after_row) do
      Txn.q(
        txn,
        "UPDATE decision_requests SET rowSchemaRevision=2 WHERE id=?1 AND rowSchemaRevision IN (1,2)",
        [after_row.id]
      )

      if Txn.changes(txn) != 1,
        do: raise(DB.Error, message: "decision request revision transition lost its row")

      after_row = request_in_txn(txn, after_row.id)
      before_item = if before, do: Tightbeam.StateResources.decision_request(before)
      after_item = Tightbeam.StateResources.decision_request(after_row)
      class = public_transition_class(before_item, after_item)

      if class do
        Publisher.committed_in_txn(
          txn,
          class,
          after_row,
          %{"decisionRequestId" => after_row.id},
          hub
        )

        publish_wait_source_in_txn(txn, after_row)
      else
        if before_item != after_item do
          raise DB.Error, message: "invalid decision request public transition"
        else
          restore_decision_revision_in_txn(txn, before, after_row)
        end
      end

      after_row
    else
      after_row
    end
  end

  defp publish_lifecycle_transition_in_txn(txn, before, request, hub \\ Hub, call \\ %{}) do
    Publisher.decision_participants_in_txn(txn, request, hub)

    file_lifecycle_fact_in_txn(txn, before, request, call)

    if is_nil(before) or before.status != request.status or
         (request.kind == "effort" and before.row_version != request.row_version) do
      work_item_id = lifecycle_assignment_work_item(txn, request)

      context_work_item_id =
        case request.context do
          %{"workItemId" => id} -> id
          _ -> nil
        end

      refs =
        %{
          "decisionRequestId" => request.id,
          "assignmentId" => request.assignment_id,
          "workItemId" => work_item_id || context_work_item_id
        }
        |> Map.reject(fn {_key, value} -> not (is_binary(value) and value != "") end)

      Publisher.decision_lifecycle_in_txn(
        txn,
        hub,
        request.row_version,
        now(),
        refs,
        request.kind,
        request.status,
        lifecycle_audience(request)
      )
    end

    :ok
  end

  @briefing_content_fields ~w(question concise_ask options deadline_at)a

  defp file_lifecycle_fact_in_txn(
         txn,
         %{id: id, status: "open"} = before,
         %{id: id} = request,
         call
       ) do
    transition =
      case request.status do
        "open" ->
          if Map.take(before, @briefing_content_fields) !=
               Map.take(request, @briefing_content_fields) or
               get_in(before, [:context, "note"]) != get_in(request, [:context, "note"]),
             do: "updated"

        status when status in ~w(answered ruled returned withdrawn superseded) ->
          status

        _ ->
          nil
      end

    if transition do
      resolver =
        request.ruled_via_principal || principal_id(call[:principal]) || request.answered_by ||
          request.ruled_by || request.withdrawn_by || request.returned_by || "process:tightbeam"

      resolver_session =
        request.ruled_via_session_key || call[:transport_session_key] ||
          case resolver do
            "session:" <> key -> key
            _ -> nil
          end

      payload = %{
        "requestId" => request.id,
        "kind" => request.kind,
        "transition" => transition,
        "previousStatus" => before.status,
        "status" => request.status,
        "resolverPrincipal" => resolver,
        "resolverSessionKey" => resolver_session,
        "supersedingRequestId" => call[:superseding_request_id]
      }

      case ConditionFacts.file_in_txn(txn, %{
             kind: "decision-request-lifecycle",
             scope: request.id,
             owner_user_id: request.owner_user_id,
             origin: "process:tightbeam",
             payload: payload
           }) do
        %{fact_id: _} ->
          :ok

        {:error, reason} ->
          raise DB.Error, message: "decision request lifecycle fact refused: #{inspect(reason)}"
      end
    end
  end

  defp file_lifecycle_fact_in_txn(_txn, _before, _request, _call), do: :ok

  defp lifecycle_assignment_work_item(
         _txn,
         %{kind: "statute", context: %{"sourceUnavailable" => true}}
       ),
       do: nil

  defp lifecycle_assignment_work_item(_txn, %{assignment_id: nil}), do: nil

  defp lifecycle_assignment_work_item(txn, %{assignment_id: id, kind: kind}) do
    case Txn.q(txn, "SELECT workItemId FROM assignments WHERE id = ?1", [id]) do
      [[work_item_id]] -> work_item_id
      [] -> nil
    end
  rescue
    error in [DB.Error, MatchError] ->
      # A statute can file precisely because assignment lookup failed. Optional
      # event enrichment must not abort the decision that reports that failure.
      unavailable? =
        case error do
          %DB.Error{message: "no such table: assignments"} -> true
          %MatchError{term: {:error, "no such table: assignments"}} -> true
          _ -> false
        end

      if kind == "statute" and unavailable? do
        Logger.warning("Decision lifecycle event could not resolve its assignment work item")
        nil
      else
        reraise error, __STACKTRACE__
      end
  end

  defp lifecycle_audience(request) do
    owner = {:owner, request.owner_user_id}

    raiser =
      case request.raiser_id do
        "user:" <> user -> [{:user, user}]
        "session:" <> session -> [{:session, session}]
        _ -> []
      end

    expecters = [
      {:user, request.expecter_user_id},
      {:session, request.current_expecter_session_key}
    ]

    case request.kind do
      "operator" -> [owner]
      "statute" -> [owner | raiser]
      "effort" -> expecters
      "agent" -> [owner | raiser ++ expecters]
    end
    |> Enum.filter(fn {_kind, id} -> is_binary(id) and id != "" end)
  end

  @doc false
  def move_assignment_expecter_in_txn(txn, assignment_id, from, to) do
    ids =
      Txn.q(
        txn,
        """
        SELECT id FROM decision_requests WHERE assignmentId=?1 AND status='open'
          AND COALESCE(currentExpecterSessionKey,expecterSessionKey)=?2
        """,
        [assignment_id, from]
      )

    Txn.q(
      txn,
      """
      UPDATE decision_requests SET currentExpecterSessionKey=?2,rowVersion=rowVersion+1
      WHERE assignmentId=?1 AND status='open'
        AND COALESCE(currentExpecterSessionKey,expecterSessionKey)=?3
      """,
      [assignment_id, to, from]
    )

    Enum.each(ids, fn [id] ->
      Publisher.decision_participants_in_txn(txn, raw_by_id_in_txn(txn, id))
    end)
  end

  @doc false
  # A failed rail source lookup must remain reportable without repeating it.
  def publish_wait_source_in_txn(_txn, %{context: %{"sourceUnavailable" => true}}), do: :ok

  def publish_wait_source_in_txn(txn, %{kind: "operator", status: status} = request)
      when status in ["ruled", "withdrawn"] do
    Publisher.decision_participants_in_txn(txn, request)
    Tightbeam.WaitLinks.publish_decisions_in_txn(txn, [request])
  end

  def publish_wait_source_in_txn(txn, request) do
    Publisher.decision_participants_in_txn(txn, request)

    Tightbeam.WaitLinks.publish_source_change_in_txn(
      txn,
      if(is_map(request.context), do: request.context["workItemId"], else: nil),
      request.assignment_id
    )
  end

  defp restore_decision_revision_in_txn(_txn, nil, _after_row), do: :ok

  defp restore_decision_revision_in_txn(txn, before, after_row) do
    Txn.q(
      txn,
      "UPDATE decision_requests SET rowSchemaRevision=?2 WHERE id=?1",
      [after_row.id, before.row_schema_revision]
    )

    :ok
  end

  defp public_transition_candidate?(nil, %{kind: kind, status: "open"})
       when kind in ~w(statute effort agent),
       do: true

  defp public_transition_candidate?(%{id: id}, %{id: id, kind: kind})
       when kind in ~w(statute effort agent),
       do: true

  defp public_transition_candidate?(_before, _after), do: false

  defp public_transition_class(nil, %{"kind" => kind, "status" => "open"})
       when kind in ~w(statute effort agent),
       do: "decision_request.opened"

  defp public_transition_class(
         %{"kind" => "effort", "status" => "open"} = before,
         %{
           "kind" => "effort",
           "status" => "open"
         } = after_item
       ) do
    if before != after_item, do: "decision_request.updated"
  end

  defp public_transition_class(%{"kind" => "agent", "status" => "open"}, %{
         "kind" => "agent",
         "status" => "answered"
       }),
       do: "decision_request.answered"

  defp public_transition_class(%{"kind" => "agent", "status" => "open"}, %{
         "kind" => "agent",
         "status" => "returned"
       }),
       do: "decision_request.returned"

  defp public_transition_class(%{"kind" => kind, "status" => "open"}, %{
         "kind" => kind,
         "status" => "ruled"
       })
       when kind in ~w(statute effort),
       do: "decision_request.ruled"

  defp public_transition_class(%{"kind" => kind, "status" => "ruled"}, %{
         "kind" => kind,
         "status" => "consumed"
       })
       when kind in ~w(statute effort),
       do: "decision_request.consumed"

  defp public_transition_class(%{"kind" => kind, "status" => "open"}, %{
         "kind" => kind,
         "status" => "withdrawn"
       })
       when kind in ~w(statute effort agent),
       do: "decision_request.withdrawn"

  defp public_transition_class(%{"kind" => "effort", "status" => "open"}, %{
         "kind" => "effort",
         "status" => "superseded"
       }),
       do: "decision_request.superseded"

  defp public_transition_class(_before, _after), do: nil

  @doc false
  @spec page_collection(
          DB.server(),
          map(),
          map(),
          Tightbeam.Keyset.boundary(),
          pos_integer()
        ) :: map()
  def page_collection(db, filters, principal, boundary, limit)
      when is_map(filters) and is_map(principal) and is_integer(limit) and limit > 0 and
             limit <= 500 do
    {visibility, visibility_params} = decision_request_collection_visibility(principal)
    {filter_clauses, filter_params} = decision_request_collection_filters(filters)
    where = Enum.join(["(" <> visibility <> ")" | filter_clauses], " AND ")
    params = visibility_params ++ filter_params
    select_from = "SELECT #{@request_columns} FROM decision_requests"

    page =
      case DB.transaction(db, fn txn ->
             query = fn sql, query_params ->
               rows = Txn.q(txn, sql, query_params)

               if String.starts_with?(sql, select_from),
                 do: Enum.map(rows, &request_from_row/1),
                 else: rows
             end

             Tightbeam.Keyset.page(
               query,
               select_from,
               "decision_requests",
               where,
               params,
               ["raisedAt", "id"],
               boundary,
               limit,
               fn row -> [row.raised_at, row.id] end
             )
           end) do
        {:ok, result} -> result
        {:error, error} -> raise error
      end

    %{
      rows: page.rows,
      flags: %{
        has_more_before: page.has_more_before,
        has_more_after: page.has_more_after
      },
      candidate_count: page.candidate_count
    }
  end

  defp decision_request_collection_filters(filters) do
    filters
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce({[], []}, fn {field, values}, {clauses, params} ->
      column = Map.fetch!(@decision_request_collection_columns, field)
      values = Enum.uniq(values)

      if values == [] do
        {["0 = 1" | clauses], params}
      else
        placeholders = Enum.map_join(values, ",", fn _value -> "?" end)
        {["#{column} IN (#{placeholders})" | clauses], params ++ values}
      end
    end)
    |> then(fn {clauses, params} -> {Enum.reverse(clauses), params} end)
  end

  defp decision_request_collection_visibility(%{is_admin: true}),
    do: {"kind IN ('statute', 'effort', 'agent')", []}

  defp decision_request_collection_visibility(%{kind: "user", id: user_id})
       when is_binary(user_id) and user_id != "" do
    {
      "(kind = 'statute' AND (raiserId = ? OR ownerUserId = ?)) OR " <>
        "(kind = 'effort' AND expecterUserId = ?) OR " <>
        "(kind = 'agent' AND ownerUserId = ?)",
      ["user:#{user_id}", user_id, user_id, user_id]
    }
  end

  defp decision_request_collection_visibility(%{kind: "session"}),
    do: {"kind IN ('statute', 'effort', 'agent')", []}

  defp decision_request_collection_visibility(_principal), do: {"0 = 1", []}

  @doc "Canonical SHA-256 action fingerprint."
  @spec digest(map()) :: String.t()
  def digest(call) do
    params =
      call
      |> Map.fetch!(:params)
      |> normalize_map()
      |> Map.drop([
        "assignment_id",
        "assignmentId",
        "idempotency_key",
        "idempotencyKey",
        "key",
        "note"
      ])

    canonical = %{
      "assignmentId" => assignment_id(call),
      "params" => params,
      "verb" => Map.fetch!(call, :verb)
    }

    :crypto.hash(:sha256, canonical_json(canonical)) |> Base.encode16(case: :lower)
  end

  defp operator_ask_in_txn(txn, call, session_key, owner_user_id, ask, opts) do
    raiser_id = Map.fetch!(call, :origin)
    action_key = operator_action_key(ask)

    case operator_open_in_txn(txn, owner_user_id, raiser_id, action_key) do
      nil ->
        result =
          with :ok <- filing_session_owner_in_txn(txn, session_key, owner_user_id),
               {:ok, work_item_id, facts} <- operator_association_in_txn(txn, ask, owner_user_id),
               :ok <- superseded_request_in_txn(txn, ask.supersedes, owner_user_id, raiser_id) do
            request =
              insert_operator_request_in_txn(
                txn,
                session_key,
                owner_user_id,
                raiser_id,
                action_key,
                %{ask | work_item_id: work_item_id},
                Keyword.put(opts, :lifecycle_call, call)
              )

            :ok =
              RecordFyis.put_in_txn(
                txn,
                "decision_request",
                request.id,
                Enum.map(facts, &RecordFyis.line/1)
              )

            request
          else
            reason -> reason
          end

        if not match?(%{code: _}, result),
          do: Publisher.maybe_accepted_in_txn(txn, call, result)

        if match?(%{code: _}, result),
          do: result,
          else: RecordFyis.attach(txn, "decision_request", result)

      request ->
        Publisher.maybe_observed_accepted_in_txn(txn, call)
        RecordFyis.attach(txn, "decision_request", request)
    end
  end

  @doc false
  @spec request_unowned_agent_stretch_in_txn(Txn.t(), String.t(), String.t(), String.t()) ::
          map()
  def request_unowned_agent_stretch_in_txn(
        %Txn{} = txn,
        session_key,
        raiser_id,
        stretch_id
      )
      when is_binary(session_key) and is_binary(raiser_id) and is_binary(stretch_id) do
    with true <- unowned_agent_stretch_raiser?(txn, session_key, raiser_id),
         [[owner_user_id]] <-
           Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [session_key]),
         [] <-
           Txn.q(
             txn,
             "SELECT 1 FROM assignments WHERE holderKey=?1 AND state='open' LIMIT 1",
             [session_key]
           ) do
      ask = %{
        concise_ask: "How should this unassigned agent turn be routed?",
        question:
          "An agent-started turn has no assignment or work-item owner. How should it be routed? " <>
            "Session: #{session_key}; stretch: #{stretch_id}.",
        note: "rule=ac6a-unassigned-agent-turn; session=#{session_key}; stretch=#{stretch_id}",
        options: [%{"label" => "accept"}, %{"label" => "dismiss"}],
        assignment_id: nil,
        project_unresolved_reason:
          "raised by Tightbeam for an agent turn that has no assignment or work item",
        supersedes: nil,
        deadline_ms: decision_deadline_ms()
      }

      action_key = unowned_agent_stretch_action_key(session_key, stretch_id)

      case unowned_agent_stretch_request_in_txn(txn, owner_user_id, session_key, action_key) do
        nil ->
          insert_operator_request_in_txn(
            txn,
            session_key,
            owner_user_id,
            raiser_id,
            action_key,
            ask,
            []
          )

        request ->
          request
      end
    else
      false -> error("invalid", "unowned-stretch decision requires its originating agent session")
      [] -> error("not_found", "unowned-stretch decision session not found")
      _ -> error("not_unowned", "unowned-stretch decision requires no open assignment")
    end
  end

  defp unowned_agent_stretch_raiser?(_txn, session_key, "session:" <> caller_session_key),
    do: session_key == caller_session_key

  defp unowned_agent_stretch_raiser?(txn, session_key, "agent:" <> role) do
    case Tightbeam.Origin.resolve_agent(txn, role) do
      {:ok, ^session_key, false} -> true
      _ -> false
    end
  end

  defp unowned_agent_stretch_raiser?(_txn, _session_key, _raiser_id), do: false

  defp unowned_agent_stretch_action_key(session_key, stretch_id) do
    :crypto.hash(:sha256, "ac6a-unassigned-agent-turn\0#{session_key}\0#{stretch_id}")
    |> Base.encode16(case: :lower)
  end

  defp unowned_agent_stretch_request_in_txn(txn, owner_user_id, session_key, action_key) do
    case Txn.q(
           txn,
           "SELECT #{@request_columns} FROM decision_requests WHERE kind = 'operator' AND ownerUserId = ?1 AND raiserSessionKey = ?2 AND actionKey = ?3 ORDER BY rowid DESC LIMIT 1",
           [owner_user_id, session_key, action_key]
         ) do
      [row] -> request_from_row(row)
      [] -> nil
    end
  end

  defp insert_operator_request_in_txn(
         txn,
         session_key,
         owner_user_id,
         raiser_id,
         action_key,
         ask,
         opts
       ) do
    request_id = "dr_" <> Tightbeam.Id.uuid4()
    raised_at = opts[:at] || now()
    deadline_at = if ask.deadline_ms, do: raised_at + ask.deadline_ms

    if ask.supersedes do
      previous = request_in_txn(txn, ask.supersedes)
      observe_terminal_step(opts, :before_terminal_cas)

      Txn.q(
        txn,
        "UPDATE decision_requests SET status = 'superseded' WHERE id = ?1 AND kind = 'operator' AND status = 'open'",
        [ask.supersedes]
      )

      if Txn.changes(txn) != 1,
        do: raise(DB.Error, message: "operator supersede lost its open-row CAS")

      Wakes.clear_decision_request_notice_in_txn(txn, ask.supersedes)

      publish_lifecycle_transition_in_txn(
        txn,
        previous,
        request_in_txn(txn, ask.supersedes),
        Hub,
        Map.put(opts[:lifecycle_call] || %{}, :superseding_request_id, request_id)
      )
    end

    Txn.q(
      txn,
      """
      INSERT INTO decision_requests
        (id, kind, raiserId, raiserSessionKey, ownerUserId, assignmentId,
         raisedAt, deadlineAt, actionKey, question, options, context, status, rowSchemaRevision, conciseAsk)
      VALUES (?1, 'operator', ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, 'open', 2, ?12)
      """,
      [
        request_id,
        raiser_id,
        session_key,
        owner_user_id,
        ask.assignment_id,
        raised_at,
        deadline_at,
        action_key,
        ask.question,
        JSON.encode!(ask.options),
        JSON.encode!(operator_request_context(ask)),
        Map.get(ask, :concise_ask)
      ]
    )

    request = request_in_txn(txn, request_id)

    publish_lifecycle_transition_in_txn(txn, nil, request)

    if ask.supersedes do
      Tightbeam.WaitLinks.publish_decisions_in_txn(txn, [
        request,
        request_in_txn(txn, ask.supersedes)
      ])
    else
      publish_wait_source_in_txn(txn, request)
    end

    cause = if coordinator_request?(request), do: "coordinator-hold", else: "operator-ask"
    file_filing_fact_in_txn(txn, request, raiser_id, cause)

    EventLog.lifecycle_in_txn(
      txn,
      "decision_request_opened",
      request.id,
      "raiser=#{raiser_id} kind=operator owner=#{owner_user_id} assignment=#{ask.assignment_id || "nil"}"
    )

    if ask.supersedes do
      EventLog.lifecycle_in_txn(
        txn,
        "decision_request_superseded",
        ask.supersedes,
        "old=#{ask.supersedes} new=#{request.id} by=#{raiser_id}"
      )
    end

    # The same request ref lets every terminal transition retract this reminder
    # if the operator answers before the deadline. A delivered wake is already
    # terminal, so the deadline can notify Main only once.
    if deadline_at do
      Wakes.schedule_in_txn(txn, %{
        session_key: Org.personal_session_key(owner_user_id),
        origin: "process:tightbeam",
        prompt: operator_deadline_notification(request),
        due_at: deadline_at,
        target_gate: 0,
        obligation_ref: Wakes.decision_request_notice_ref(request.id)
      })
    end

    request
  end

  defp file_filing_fact_in_txn(txn, request, creator, cause) do
    addressed =
      case request.kind do
        "agent" ->
          if request.expecter_session_key,
            do: "session:" <> request.expecter_session_key,
            else: "user:" <> request.expecter_user_id

        _ ->
          "user:" <> request.owner_user_id
      end

    payload = %{
      "requestId" => request.id,
      "kind" => request.kind,
      "cause" => cause,
      "creatingPrincipal" => creator,
      "raiserPrincipal" => request.raiser_id,
      "assignmentId" => request.assignment_id,
      "addressedPrincipal" => addressed,
      "raisedAt" => request.raised_at
    }

    case ConditionFacts.file_in_txn(txn, %{
           kind: "decision-request-filed",
           origin: "process:tightbeam",
           scope: request.id,
           owner_user_id: request.owner_user_id,
           cause: cause,
           creating_principal: creator,
           payload: payload
         }) do
      %{fact_id: _} ->
        :ok

      {:error, reason} ->
        raise DB.Error, message: "decision request filing fact refused: #{inspect(reason)}"
    end
  end

  defp operator_rule_in_txn(txn, call, request_id, answer, opts) do
    relay = relay_process(call)

    {result, fact_id} =
      case request_in_txn_optional(txn, request_id) do
        nil ->
          {error("not_found", "decision request not found"), nil}

        request when is_binary(relay) ->
          case relay_answer(request, call, relay) do
            {:ok, relay_answer} ->
              operator_rule_by_status_in_txn(txn, call, request, relay_answer, opts)

            {:error, reason} ->
              {reason, nil}
          end

        %{kind: "statute"} ->
          {error("invalid", "statute requests use rule"), nil}

        %{kind: "effort"} ->
          {error("invalid", "effort requests are retired"), nil}

        %{kind: "agent"} ->
          {error("invalid", "agent requests use answer or return"), nil}

        %{raiser_id: @coordinator_raiser} = request
        when call.principal != {:user, request.owner_user_id} ->
          {error("not_owner", "only the addressed owner can rule this request"), nil}

        request ->
          operator_rule_by_status_in_txn(txn, call, request, answer, opts)
      end

    if not match?(%{code: _}, result) do
      if is_integer(fact_id),
        do: Publisher.maybe_accepted_in_txn(txn, call, result),
        else: Publisher.maybe_observed_accepted_in_txn(txn, call)
    end

    {result, fact_id}
  end

  defp operator_rule_by_status_in_txn(txn, call, request, answer, opts) do
    case request.status do
      "ruled" ->
        replay_operator_ruling_in_txn(txn, call, request, answer)

      "consumed" ->
        case validate_terminal_request_in_txn(txn, request) do
          %{failures: []} ->
            {error("not_open", "decision request is not open"), nil}

          validation ->
            {record_integrity_refusal_in_txn(
               txn,
               request.id,
               validation,
               :detail,
               observer_principal(call)
             ), nil}
        end

      "open" ->
        with {:ok, decision} <- operator_decision(request, answer) do
          rule_operator_request_in_txn(txn, call, request, decision, answer, opts)
        else
          {:error, reason} -> {reason, nil}
        end

      _terminal_or_closed ->
        {error("not_open", "decision request is not open"), nil}
    end
  end

  # An allowlisted relay program passes on the owner's exact choice for a
  # coordinator hold. Tightbeam writes the rationale that names the program.
  defp relay_process(%{principal: {:process, name}}) do
    if DecisionRelayAllowlist.allowed?(name), do: name
  end

  defp relay_process(_call), do: nil

  defp relay_answer(request, call, relay) do
    labels = Enum.map(request.options || [], &Map.fetch!(&1, "label"))
    label = param(call, :decision)

    evidence =
      Enum.map(
        [:harklight_message, :harklight_revision, :harklight_answered_at],
        &param(call, &1)
      )

    cond do
      not coordinator_request?(request) ->
        {:error,
         error("invalid", "a relay program may rule only coordinator-hold decision requests")}

      not is_nil(param(call, :response)) or label not in labels ->
        {:error,
         error(
           "invalid_decision",
           "a relay program records only an exact choice label: #{Enum.join(labels, ", ")}"
         )}

      not is_nil(param(call, :rationale)) ->
        {:error, error("invalid", "Tightbeam writes a relay program's rationale")}

      not Enum.all?(evidence, &non_blank?/1) ->
        {:error,
         error(
           "invalid",
           "a relay ruling requires harklightMessage, harklightRevision and harklightAnsweredAt"
         )}

      true ->
        [message, revision, answered_at] = evidence

        {:ok,
         %{
           mode: "label",
           value: label,
           rationale:
             "Passed on by the program #{relay}, with no agent, from a Harklight answer. " <>
               "Harklight recorded the exact choice \"#{label}\" from the owner, on message " <>
               "#{message} revision #{revision}, at #{answered_at}. " <>
               "The relay did not interpret typed text."
         }}
    end
  end

  # The owner made the choice; a relay program only performed the recording.
  defp ruled_by_for(call, request) do
    if relay_process(call),
      do: "user:" <> request.owner_user_id,
      else: principal_id(call.principal)
  end

  defp replay_operator_ruling_in_txn(txn, call, request, answer) do
    case validate_terminal_request_in_txn(txn, request) do
      %{failures: []} ->
        ruled_by = ruled_by_for(call, request)

        with {:ok, decision} <- operator_decision(request, answer) do
          if request.decision == decision and request.rationale == answer.rationale and
               request.ruled_by == ruled_by do
            {terminal_projection(request), nil}
          else
            {error("not_open", "decision request is not open"), nil}
          end
        else
          {:error, reason} -> {reason, nil}
        end

      validation ->
        {record_integrity_refusal_in_txn(
           txn,
           request.id,
           validation,
           :detail,
           observer_principal(call)
         ), nil}
    end
  end

  defp rule_operator_request_in_txn(txn, call, request, decision, answer, opts) do
    ruled_by = ruled_by_for(call, request)
    via = Map.get(call, :transport_session_key)
    via_principal = principal_id(Map.fetch!(call, :principal))
    via_state = if is_binary(via), do: "known", else: "none"

    cond do
      request.status == "ruled" and request.decision == decision and
          request.rationale == answer.rationale ->
        case validate_terminal_request_in_txn(txn, request) do
          %{failures: []} ->
            {terminal_projection(request), nil}

          validation ->
            {record_integrity_refusal_in_txn(
               txn,
               request.id,
               validation,
               :detail,
               observer_principal(call)
             ), nil}
        end

      request.status != "open" ->
        {error("not_open", "decision request is not open"), nil}

      true ->
        with {:ok, notification_session, late?} <- ruling_recipient_in_txn(txn, request) do
          observe_terminal_step(opts, :after_load)
          observe_terminal_step(opts, :before_terminal_cas)
          ruled_at = now()

          if notification_session do
            Wakes.schedule_in_txn(txn, %{
              session_key: notification_session,
              origin: "process:tightbeam",
              prompt: terminal_notification(request.id),
              due_at: ruled_at,
              target_gate: 0,
              creator_session_key: via,
              condition_kind: @terminal_condition_kind,
              condition_scope: request.id
            })
          end

          observe_terminal_step(opts, :after_schedule)

          %{fact_id: fact_id} =
            ConditionFacts.file_in_txn(txn, %{
              kind: @terminal_condition_kind,
              scope: request.id,
              origin: "process:tightbeam",
              owner_user_id: request.owner_user_id
            })

          if late? do
            ConditionFacts.file_in_txn(txn, %{
              kind: "operator-ruling-late-routed",
              scope: request.id,
              origin: "process:tightbeam",
              owner_user_id: request.owner_user_id
            })
          end

          observe_terminal_step(opts, :after_fact)

          Txn.q(
            txn,
            "UPDATE decision_requests SET status = 'ruled', decision = ?2, rationale = ?3, ruledBy = ?4, ruledViaPrincipal = ?5, ruledViaSessionKey = ?6, ruledViaSessionState = ?7, ruledAt = ?8, rulingFactId = ?9 WHERE id = ?1 AND kind = 'operator' AND status = 'open'",
            [
              request.id,
              decision,
              answer.rationale,
              ruled_by,
              via_principal,
              via,
              via_state,
              ruled_at,
              fact_id
            ]
          )

          if Txn.changes(txn) != 1,
            do: raise(DB.Error, message: "operator ruling lost its open-row CAS")

          observe_terminal_step(opts, :after_cas)

          EventLog.lifecycle_in_txn(
            txn,
            "decision_request_ruled",
            request.id,
            "by=#{ruled_by} decision=#{decision} factId=#{fact_id} mode=#{answer.mode} via=#{via || "direct"}"
          )

          observe_terminal_step(opts, :after_event)

          if coordinator_request?(request) do
            Tightbeam.CoordinatorHoldDecisions.ruling_in_txn(txn, request, decision, ruled_at)
          end

          ruled = request_in_txn(txn, request.id)

          case validate_terminal_request_in_txn(txn, ruled) do
            %{failures: []} ->
              observe_terminal_step(opts, :after_validate)
              publish_lifecycle_transition_in_txn(txn, request, ruled, Hub, call)
              Wakes.clear_decision_request_notice_in_txn(txn, request.id)

              # The relay still has to insert the event that identifies the choice.
              unless opts[:defer_people_answer], do: publish_wait_source_in_txn(txn, ruled)

              {terminal_projection(ruled),
               if(coordinator_request?(ruled), do: nil, else: fact_id)}

            %{failures: failures} ->
              raise DB.Error, message: Enum.join(failures, ",")
          end
        else
          {:error, refusal} -> {refusal, nil}
        end
    end
  end

  defp ruling_recipient_in_txn(_txn, %{raiser_id: @coordinator_raiser}), do: {:ok, nil, false}

  defp ruling_recipient_in_txn(txn, request) do
    case late_ruling_route_in_txn(txn, request) do
      :ordinary ->
        {:ok, request.current_raiser_session_key, false}

      {:late, session_key, _accountable_owner} ->
        {:ok, session_key, true}

      :unavailable ->
        {:error,
         error(
           "late_ruling_recipient_unavailable",
           "late ruling has no active opener or owner recipient"
         )}
    end
  end

  defp late_ruling_route_in_txn(_txn, %{assignment_id: nil}), do: :ordinary

  defp late_ruling_route_in_txn(txn, request) do
    case Txn.q(
           txn,
           """
           SELECT a.state, a.holderKey, COALESCE(a.currentOpenerSessionKey,a.openedBySession), a.openedByUser,
                  COALESCE(w.ownerUserId, ?2)
           FROM assignments a
           LEFT JOIN work_items w ON w.id = a.workItemId
           WHERE a.id = ?1
           """,
           [request.assignment_id, request.owner_user_id]
         ) do
      [["open", _holder, _opened_session, _opened_user, _owner]] ->
        :ordinary

      [["closed", holder, opened_session, opened_user, accountable_owner]] ->
        candidates =
          opener_lineage_in_txn(txn, opened_session) ++
            optional_personal_session(opened_user) ++
            [Org.personal_session_key(accountable_owner)]

        recipient =
          candidates
          |> Enum.uniq()
          |> Enum.reject(&(&1 in [holder, request.current_raiser_session_key]))
          |> Enum.find(&active_session_in_txn?(txn, &1))

        if recipient,
          do: {:late, recipient, accountable_owner},
          else: :unavailable

      [] ->
        :ordinary
    end
  end

  defp late_source_owner_in_txn(txn, request) do
    case Txn.q(
           txn,
           """
           SELECT COALESCE(w.ownerUserId, ?2)
           FROM assignments a
           LEFT JOIN work_items w ON w.id = a.workItemId
           WHERE a.id = ?1 AND a.state = 'closed'
           """,
           [request.assignment_id, request.owner_user_id]
         ) do
      [[accountable_owner]] -> {:ok, accountable_owner}
      _ -> :not_found
    end
  end

  defp opener_lineage_in_txn(_txn, nil), do: []

  defp opener_lineage_in_txn(txn, session_key),
    do: opener_lineage_in_txn(txn, session_key, MapSet.new(), [])

  defp opener_lineage_in_txn(txn, session_key, visited, acc) do
    if MapSet.member?(visited, session_key) do
      Enum.reverse(acc)
    else
      next_acc = [session_key | acc]

      case Tightbeam.SessionStore.owner_and_current_parent(txn, session_key) do
        [[owner_user_id, operational_parent]] ->
          next = operational_parent || Org.personal_session_key(owner_user_id)

          opener_lineage_in_txn(
            txn,
            next,
            MapSet.put(visited, session_key),
            next_acc
          )

        [] ->
          Enum.reverse(next_acc)
      end
    end
  end

  defp optional_personal_session(nil), do: []
  defp optional_personal_session(user_id), do: [Org.personal_session_key(user_id)]

  defp active_session_in_txn?(txn, session_key) do
    Txn.q(txn, "SELECT 1 FROM sessions WHERE sessionKey = ?1 AND state = 'active'", [session_key]) ==
      [[1]]
  end

  defp late_route_marker_count_in_txn(txn, request_id) do
    [[count]] =
      Txn.q(
        txn,
        "SELECT COUNT(*) FROM condition_facts WHERE kind = 'operator-ruling-late-routed' AND scope = ?1 AND origin = 'process:tightbeam'",
        [request_id]
      )

    count
  end

  defp late_ruling_wake_sessions_in_txn(txn, request_id) do
    txn
    |> Txn.q(
      """
      WITH candidates AS (#{WakeStore.condition_candidates_sql("'escalation-ruled'", "?1")})
      SELECT wakes.sessionKey FROM candidates
      JOIN wakes ON wakes.wakeId=candidates.wakeId
      WHERE wakes.origin = 'process:tightbeam' AND wakes.targetRole IS NULL
      """,
      [request_id]
    )
    |> Enum.map(fn [session_key] -> session_key end)
  end

  defp in_predicate(_column, [], params), do: {nil, params}

  defp in_predicate(column, values, params) do
    offset = length(params)

    placeholders =
      values
      |> Enum.with_index(offset + 1)
      |> Enum.map_join(",", fn {_value, index} -> "?#{index}" end)

    {"#{column} IN (#{placeholders})", params ++ values}
  end

  defp operator_withdraw_in_txn(txn, call, request_id, reason, opts) do
    case request_in_txn_optional(txn, request_id) do
      nil ->
        error("not_found", "decision request not found")

      %{kind: "statute"} ->
        error("invalid", "statute requests use withdraw")

      %{kind: "effort"} ->
        error("invalid", "effort requests are retired")

      %{kind: "agent"} ->
        error("invalid", "agent requests use withdraw")

      request ->
        with {:ok, by} <- operator_withdrawer_in_txn(txn, call, request) do
          cond do
            request.status == "withdrawn" and request.withdrawn_by == by and
                request.withdrawn_reason == reason ->
              Publisher.maybe_observed_accepted_in_txn(txn, call)
              request

            request.status != "open" ->
              error("not_open", "decision request is not open")

            true ->
              observe_terminal_step(opts, :before_terminal_cas)

              Txn.q(
                txn,
                "UPDATE decision_requests SET status = 'withdrawn', withdrawnBy = ?2, withdrawnReason = ?3, withdrawnAt = ?4 WHERE id = ?1 AND kind = 'operator' AND status = 'open'",
                [request.id, by, reason, now()]
              )

              if Txn.changes(txn) != 1,
                do: raise(DB.Error, message: "operator withdrawal lost its open-row CAS")

              EventLog.lifecycle_in_txn(
                txn,
                "decision_request_withdrawn",
                request.id,
                "by=#{by} reason=#{reason}"
              )

              Wakes.clear_decision_request_notice_in_txn(txn, request.id)
              withdrawn = request_in_txn(txn, request.id)
              publish_lifecycle_transition_in_txn(txn, request, withdrawn, Hub, call)
              publish_wait_source_in_txn(txn, withdrawn)
              Publisher.maybe_accepted_in_txn(txn, call, withdrawn)
              withdrawn
          end
        else
          {:error, reason} -> reason
        end
    end
  end

  defp normalize_operator_ask(call) do
    with {:ok, question} <- normalized_required(param(call, :question), "question is required"),
         {:ok, concise_ask} <- normalized_optional(param(call, :concise_ask)),
         {:ok, note} <- normalized_optional(param(call, :note)),
         {:ok, options} <- normalize_operator_options(param(call, :options)),
         {:ok, assignment_id} <- normalized_optional(operator_assignment_id(call)),
         {:ok, work_item_id} <- normalized_optional(operator_work_item_id(call)),
         :ok <- operator_association_present(assignment_id, work_item_id),
         {:ok, project} <- normalized_optional(param(call, :project)),
         {:ok, supersedes} <- normalized_optional(param(call, :supersedes)),
         {:ok, deadline_ms} <- normalize_operator_deadline(param(call, :deadline)) do
      {:ok,
       %{
         question: question,
         concise_ask: concise_ask,
         note: note,
         options: options,
         assignment_id: assignment_id,
         work_item_id: work_item_id,
         project: project,
         supersedes: supersedes,
         deadline_ms: deadline_ms
       }}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_operator_answer(call) do
    decision = param(call, :decision)
    response = param(call, :response)

    with {:ok, rationale} <- normalized_optional(param(call, :rationale)) do
      case {decision, response} do
        {decision, nil} when is_binary(decision) ->
          case normalized_required(decision, "decision must be non-blank") do
            {:ok, value} -> {:ok, %{mode: "label", value: value, rationale: rationale}}
            {:error, reason} -> {:error, reason}
          end

        {nil, response} when is_binary(response) ->
          case normalized_required(response, "response must be non-blank") do
            {:ok, value} -> {:ok, %{mode: "text", value: value, rationale: rationale}}
            {:error, reason} -> {:error, reason}
          end

        _ ->
          {:error, error("invalid", "operator-rule requires exactly one of decision or response")}
      end
    end
  end

  defp normalize_operator_options(nil),
    do: {:ok, [%{"label" => "accept"}, %{"label" => "dismiss"}]}

  defp normalize_operator_options(options) when is_list(options) and options != [] do
    labels =
      Enum.map(options, fn option ->
        if operator_option_shape?(option), do: Map.get(option, :label) || Map.get(option, "label")
      end)

    cond do
      Enum.any?(labels, &(not is_binary(&1) or String.trim(&1) == "")) ->
        {:error, error("invalid", "options require non-blank labels")}

      true ->
        normalized = Enum.map(labels, &String.trim/1)

        if Enum.uniq(normalized) == normalized,
          do: {:ok, Enum.map(normalized, &%{"label" => &1})},
          else: {:error, error("invalid", "option labels must be unique")}
    end
  end

  defp normalize_operator_options(_),
    do: {:error, error("invalid", "options require a non-empty label array")}

  defp operator_option_shape?(option) when is_map(option) do
    option |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort() == ["label"]
  end

  defp operator_option_shape?(_option), do: false

  defp normalize_operator_deadline(nil), do: {:ok, decision_deadline_ms()}
  defp normalize_operator_deadline(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp normalize_operator_deadline(_),
    do: {:error, error("invalid", "deadline must be a positive duration")}

  defp normalized_required(value, message) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, error("invalid", message)}
      normalized -> {:ok, normalized}
    end
  end

  defp normalized_required(_value, message), do: {:error, error("invalid", message)}

  defp normalized_optional(nil), do: {:ok, nil}

  defp normalized_optional(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      normalized -> {:ok, normalized}
    end
  end

  defp normalized_optional(_), do: {:error, error("invalid", "text values must be strings")}

  defp operator_action_key(ask) do
    canonical = %{
      "normalizedQuestion" => ask.question,
      "normalizedOptions" => ask.options,
      "normalizedNote" => ask.note,
      "assignmentId" => ask.assignment_id,
      "workItemId" => ask.work_item_id,
      "project" => ask.project,
      "supersedes" => ask.supersedes
    }

    :crypto.hash(:sha256, canonical_json(canonical)) |> Base.encode16(case: :lower)
  end

  defp operator_assignment_id(call),
    do: param(call, :assignment_id) || param(call, :assignment)

  defp operator_work_item_id(call),
    do: param(call, :work_item_id) || param(call, :work_item)

  # Every operator request must be traceable to the work it serves, so the
  # operator can see which product is asking. The system-raised unowned-turn
  # request does not pass through here; it records why it has no association.
  defp operator_association_present(nil, nil),
    do:
      {:error,
       error(
         "invalid",
         "operator-ask requires --assignment or --work-item naming the work this decision serves"
       )}

  defp operator_association_present(_assignment_id, _work_item_id), do: :ok

  defp filing_session_owner_in_txn(txn, session_key, _owner_user_id) do
    case Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey = ?1", [session_key]) do
      [[_owner]] -> :ok
      _ -> error("not_owner", "filing session has no accountable owner")
    end
  end

  # Resolves the work item an operator request is filed for. A request linked to
  # a closed assignment is filed with an FYI (its ruling takes the existing
  # route for a ruling on a closed assignment); a named work item must exist under the same owner; and
  # when both are named they must agree. Returns the work item to record, which
  # for an assignment-only ask must be the assignment's existing work item.
  defp operator_association_in_txn(txn, ask, owner_user_id) do
    with {:ok, assignment_work_item_id, facts} <-
           linked_assignment_in_txn(txn, ask.assignment_id, owner_user_id),
         :ok <- linked_work_item_in_txn(txn, ask.work_item_id, owner_user_id),
         :ok <- linked_work_item_in_txn(txn, assignment_work_item_id, owner_user_id),
         :ok <- resolved_operator_work_item(ask.work_item_id || assignment_work_item_id) do
      cond do
        is_nil(ask.assignment_id) ->
          {:ok, ask.work_item_id, facts}

        is_nil(ask.work_item_id) ->
          {:ok, assignment_work_item_id, facts}

        ask.work_item_id == assignment_work_item_id ->
          {:ok, ask.work_item_id, facts}

        true ->
          error(
            "invalid",
            "linked assignment #{ask.assignment_id} serves work item " <>
              "#{assignment_work_item_id || "(none)"}, not #{ask.work_item_id}"
          )
      end
    end
  end

  defp resolved_operator_work_item(nil),
    do:
      error("invalid", "linked assignment has no work item; add --work-item naming existing work")

  defp resolved_operator_work_item(_id), do: :ok

  defp linked_assignment_in_txn(_txn, nil, _owner_user_id), do: {:ok, nil, []}

  defp linked_assignment_in_txn(txn, assignment_id, owner_user_id) do
    case Txn.q(
           txn,
           "SELECT a.state, s.ownerUserId, a.workItemId FROM assignments a JOIN sessions s ON s.sessionKey = a.holderKey WHERE a.id = ?1",
           [assignment_id]
         ) do
      [] ->
        error(
          "not_found",
          "linked assignment not found; add --assignment or --work-item naming existing work"
        )

      [[_state, other_owner, _work_item_id]] when other_owner != owner_user_id ->
        error("not_owner", "linked assignment belongs to another owner")

      [["open", _owner, work_item_id]] ->
        {:ok, work_item_id, []}

      [[_state, _owner, work_item_id]] ->
        {:ok, work_item_id, ["linked assignment #{assignment_id} is closed"]}
    end
  end

  defp linked_work_item_in_txn(_txn, nil, _owner_user_id), do: :ok

  defp linked_work_item_in_txn(txn, work_item_id, owner_user_id) do
    case Txn.q(txn, "SELECT ownerUserId FROM work_items WHERE id = ?1", [work_item_id]) do
      [[^owner_user_id]] -> :ok
      [[_other]] -> error("not_owner", "linked work item belongs to another owner")
      [] -> error("not_found", "linked work item not found; add --work-item naming existing work")
    end
  end

  defp superseded_request_in_txn(_txn, nil, _owner_user_id, _raiser_id), do: :ok

  defp superseded_request_in_txn(txn, request_id, _owner_user_id, _raiser_id) do
    case request_in_txn_optional(txn, request_id) do
      nil ->
        error("not_found", "superseded request not found")

      %{kind: kind} when kind != "operator" ->
        error("invalid", "only operator requests can be superseded")

      %{status: "open"} ->
        :ok

      _ ->
        error("not_open", "superseded request is not open")
    end
  end

  defp operator_open_in_txn(txn, owner_user_id, raiser_id, action_key) do
    case Txn.q(
           txn,
           "SELECT #{@request_columns} FROM decision_requests WHERE kind = 'operator' AND ownerUserId = ?1 AND raiserId = ?2 AND actionKey = ?3 AND status = 'open' ORDER BY rowid DESC LIMIT 1",
           [owner_user_id, raiser_id, action_key]
         ) do
      [row] -> request_from_row(row)
      [] -> nil
    end
  end

  defp operator_decision(request, %{mode: "label", value: value}) do
    labels = Enum.map(request.options, &Map.fetch!(&1, "label"))

    if value in labels,
      do: {:ok, value},
      else:
        {:error, error("invalid_decision", "decision must be one of: #{Enum.join(labels, ", ")}")}
  end

  defp operator_decision(%{raiser_id: @coordinator_raiser} = request, %{mode: "text"} = answer),
    do: operator_decision(request, %{answer | mode: "label"})

  defp operator_decision(_request, %{mode: "text", value: value}), do: {:ok, value}

  defp operator_withdrawer_in_txn(_txn, call, _request) do
    case Map.get(call, :principal) do
      {:process, name} ->
        {:ok, "process:" <> name}

      {:user, user_id} ->
        {:ok, "user:" <> user_id}

      {:session, _session_key} ->
        {:ok, call.origin}

      _ ->
        {:error, error("principal_required", "withdrawal requires a user, session or process")}
    end
  end

  defp rule_open(db, request, decision, rationale, origin, opts) do
    ruled_at = now()

    {:ok, {result, deliveries}} =
      DB.transaction_then(
        db,
        fn txn ->
          Txn.q(
            txn,
            "UPDATE decision_requests SET status = 'ruled', decision = ?2, rationale = ?3, ruledBy = ?4, ruledAt = ?5 WHERE id = ?1 AND status = 'open'",
            [request.id, decision, rationale, origin, ruled_at]
          )

          if Txn.changes(txn) == 1 do
            %{fact_id: fact_id} =
              ConditionFacts.file_in_txn(txn, %{
                kind: "escalation-ruled",
                scope: request.id,
                origin: "process:tightbeam",
                owner_user_id: request.owner_user_id
              })

            Txn.q(txn, "UPDATE decision_requests SET rulingFactId = ?2 WHERE id = ?1", [
              request.id,
              fact_id
            ])

            EventLog.lifecycle_in_txn(
              txn,
              "decision_request_ruled",
              request.id,
              "by=#{origin} decision=#{decision} factId=#{fact_id}"
            )

            ruled = request_in_txn(txn, request.id)
            Publisher.maybe_accepted_in_txn(txn, opts[:firehose_call], ruled)

            ruled =
              publish_decision_transition_in_txn(
                txn,
                request,
                ruled,
                Map.get(opts[:firehose_call] || %{}, :firehose_hub, Hub),
                opts[:firehose_call] || %{}
              )

            {ruled, fact_id, decision_transition(request, "open", "ruled", origin, "rule")}
          else
            current = request_in_txn(txn, request.id)

            # A concurrent-ruler loser filed nothing: it must not nudge (F13 —
            # one post-commit nudge per filed fact, owned by the filer).
            if current.status == "ruled" and current.decision == decision do
              Publisher.maybe_observed_accepted_in_txn(txn, opts[:firehose_call])
              {current, nil, nil}
            else
              {error("not_open", "decision request is not open"), nil, nil}
            end
          end
        end,
        fn txn, {result, fact_id, transition} ->
          Tightbeam.Wakes.row_commit_in_txn(txn, List.wrap(transition))

          deliveries =
            if is_integer(fact_id), do: ConditionFacts.recognize_in_txn(txn, fact_id), else: []

          {result, deliveries}
        end,
        fallback: fn {result, _fact_id, _transition} -> {result, []} end,
        retry_deliveries: true,
        data_kind: "condition-fact-recognition",
        data_transitions: fn _txn, {result, fact_id, transition} ->
          {{result, []}, List.wrap(transition), if(is_integer(fact_id), do: [fact_id], else: [])}
        end
      )

    ConditionFacts.complete_deliveries(
      db,
      opts[:scheduler] || Tightbeam.WakeScheduler,
      deliveries
    )

    nudge(opts, result[:ruling_fact_id] && [result.ruling_fact_id])
    result
  end

  defp grant_waiver(db, raiser_id, statute_name, call, path, opts) do
    waiver_id = "ew_" <> Tightbeam.Id.uuid4()
    granted_at = now()
    reason = param(call, :reason)

    {:ok, {waiver, deliveries, fact_ids}} =
      DB.transaction_then(
        db,
        fn txn ->
          Txn.q(
            txn,
            "INSERT INTO escalation_waivers (id, raiserId, statuteName, grantedBy, grantedAt, reason) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            [waiver_id, raiser_id, statute_name, call.origin, granted_at, reason]
          )

          EventLog.lifecycle_in_txn(
            txn,
            "waiver_granted",
            waiver_id,
            "raiser=#{raiser_id} statute=#{statute_name} by=#{call.origin} path=#{path}"
          )

          recognized =
            if path == "request" do
              open_ids =
                Txn.q(
                  txn,
                  "SELECT id FROM decision_requests WHERE kind = 'statute' AND raiserId = ?1 AND statuteName = ?2 AND status = 'open' ORDER BY rowid",
                  [raiser_id, statute_name]
                )

              Enum.flat_map(open_ids, fn [id] ->
                request = request_in_txn(txn, id)

                Txn.q(
                  txn,
                  "UPDATE decision_requests SET status = 'ruled', decision = 'waived', rationale = ?2, ruledBy = ?3, ruledAt = ?4 WHERE id = ?1 AND kind = 'statute' AND status = 'open'",
                  [id, reason, call.origin, granted_at]
                )

                if Txn.changes(txn) == 1 do
                  ruled = request_in_txn(txn, id)
                  _ruled = publish_decision_transition_in_txn(txn, request, ruled, Hub, call)

                  %{fact_id: fact_id} =
                    ConditionFacts.file_in_txn(txn, %{
                      kind: "escalation-ruled",
                      scope: id,
                      origin: "process:tightbeam",
                      owner_user_id: request.owner_user_id
                    })

                  Txn.q(txn, "UPDATE decision_requests SET rulingFactId = ?2 WHERE id = ?1", [
                    id,
                    fact_id
                  ])

                  EventLog.lifecycle_in_txn(
                    txn,
                    "decision_request_ruled",
                    id,
                    "by=#{call.origin} decision=waived factId=#{fact_id}"
                  )

                  [{fact_id, decision_transition(request, "open", "ruled", call.origin, "waive")}]
                else
                  []
                end
              end)
            else
              []
            end

          {waiver_in_txn(txn, waiver_id), recognized}
        end,
        fn txn, {waiver, recognized} ->
          Tightbeam.Wakes.row_commit_in_txn(txn, Enum.map(recognized, &elem(&1, 1)))

          deliveries =
            Enum.flat_map(recognized, fn {fact_id, _transition} ->
              ConditionFacts.recognize_in_txn(txn, fact_id)
            end)

          {waiver, deliveries, Enum.map(recognized, &elem(&1, 0))}
        end,
        fallback: fn {waiver, recognized} -> {waiver, [], Enum.map(recognized, &elem(&1, 0))} end,
        retry_deliveries: true,
        data_kind: "condition-fact-recognition",
        data_transitions: fn _txn, {waiver, recognized} ->
          fact_ids = Enum.map(recognized, &elem(&1, 0))
          {{waiver, [], fact_ids}, Enum.map(recognized, &elem(&1, 1)), fact_ids}
        end
      )

    ConditionFacts.complete_deliveries(
      db,
      opts[:scheduler] || Tightbeam.WakeScheduler,
      deliveries
    )

    nudge(opts, fact_ids)
    waiver
  end

  defp withdraw_open(db, request, by, reason) do
    withdrawn_at = now()

    {:ok, result} =
      DB.transaction_then(
        db,
        fn txn ->
          Txn.q(
            txn,
            "UPDATE decision_requests SET status = 'withdrawn', withdrawnBy = ?2, withdrawnReason = ?3, withdrawnAt = ?4 WHERE id = ?1 AND status = 'open'",
            [request.id, by, reason, withdrawn_at]
          )

          if Txn.changes(txn) == 1 do
            EventLog.lifecycle_in_txn(
              txn,
              "decision_request_withdrawn",
              request.id,
              "by=#{by} reason=#{reason}"
            )

            withdrawn = request_in_txn(txn, request.id)
            Publisher.maybe_accepted_in_txn(txn, request.firehose_call, withdrawn)

            withdrawn =
              publish_decision_transition_in_txn(
                txn,
                request,
                withdrawn,
                Map.get(request.firehose_call || %{}, :firehose_hub, Hub),
                request.firehose_call || %{}
              )

            {withdrawn, decision_transition(request, "open", "withdrawn", by, "withdraw")}
          else
            {error("not_open", "decision request is not open"), nil}
          end
        end,
        fn txn, {result, transition} ->
          Tightbeam.Wakes.row_commit_in_txn(txn, List.wrap(transition))
          result
        end,
        fallback: fn {result, _transition} -> result end,
        data_kind: "row-commit-effects",
        data_transitions: fn _txn, {result, transition} -> {result, List.wrap(transition)} end
      )

    result
  end

  defp publish_request_replay(db, call, request) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        Publisher.maybe_observed_accepted_in_txn(txn, call)
      end)

    request
  end

  defp resolve_decision(_request, decision) when decision in ["allow", "deny"],
    do: {:ok, decision}

  defp resolve_decision(request, label) when is_binary(label) do
    request.options
    |> List.wrap()
    |> Enum.find_value(fn option ->
      if option["label"] == label and option["effect"] in ["allow", "deny"],
        do: {:ok, option["effect"]}
    end)
    |> case do
      nil ->
        {:error, error("invalid_decision", "decision must be allow, deny, or an option label")}

      result ->
        result
    end
  end

  defp resolve_decision(_request, _decision),
    do: {:error, error("invalid_decision", "decision must be allow, deny, or an option label")}

  defp live_waiver?(db, raiser_id, statute_name) do
    {:ok, [[count]]} =
      DB.query(
        db,
        "SELECT COUNT(*) FROM escalation_waivers WHERE raiserId = ?1 AND statuteName = ?2 AND revokedAt IS NULL",
        [raiser_id, statute_name]
      )

    count > 0 and active_raiser?(db, raiser_id)
  end

  defp active_raiser?(db, "session:" <> session_key) do
    DB.query(db, "SELECT state FROM sessions WHERE sessionKey = ?1", [session_key]) ==
      {:ok, [["active"]]}
  end

  defp active_raiser?(_db, _raiser_id), do: true

  defp current_request(db, raiser_id, statute_name, action_key) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT #{@request_columns} FROM decision_requests WHERE kind = 'statute' AND raiserId = ?1 AND statuteName = ?2 AND actionKey = ?3 ORDER BY rowid DESC LIMIT 1",
        [raiser_id, statute_name, action_key]
      )

    case rows do
      [row] -> request_from_row(row)
      [] -> nil
    end
  end

  defp get_raw(_db, nil), do: nil

  defp get_raw(db, id) do
    {:ok, rows} =
      DB.query(db, "SELECT #{@request_columns} FROM decision_requests WHERE id = ?1", [id])

    case rows do
      [row] -> request_from_row(row)
      [] -> nil
    end
  end

  defp request_in_txn(txn, id) do
    # Closed-assignment reconciliation runs while the exact predecessor stamp
    # is still active. Its request rows have no custody columns yet.
    columns =
      case Txn.q(txn, "SELECT shape FROM schema_stamp") do
        [["session-identity-v1-0114"]] ->
          @pre_custody_request_columns <> ", NULL, NULL, NULL"

        [["decision-request-concise-ask-v1"]] ->
          @request_columns

        _ ->
          @pre_custody_request_columns <>
            ", currentRaiserSessionKey, currentExpecterSessionKey, NULL"
      end

    [row] = Txn.q(txn, "SELECT #{columns} FROM decision_requests WHERE id = ?1", [id])
    request_from_row(row)
  end

  defp request_in_txn_optional(_txn, nil), do: nil

  defp request_in_txn_optional(txn, id) do
    case Txn.q(txn, "SELECT #{@request_columns} FROM decision_requests WHERE id = ?1", [id]) do
      [row] -> request_from_row(row)
      [] -> nil
    end
  end

  defp request_from_row([
         id,
         kind,
         raiser_id,
         raiser_session_key,
         owner_user_id,
         assignment_id,
         expecter_session_key,
         expecter_user_id,
         lineage_rung,
         effort_generation,
         deadline_wake_id,
         raised_at,
         deadline_at,
         statute_name,
         action_key,
         question,
         options,
         context,
         status,
         decision,
         rationale,
         ruled_by,
         ruled_via_principal,
         ruled_via_session_key,
         ruled_via_session_state,
         ruled_at,
         ruling_fact_id,
         consumed_at,
         park_wake_id,
         withdrawn_by,
         withdrawn_reason,
         withdrawn_at,
         asked_of_role,
         answer,
         answered_by,
         answered_at,
         returned_by,
         return_reason,
         returned_at,
         row_version,
         row_schema_revision,
         current_raiser_session_key,
         current_expecter_session_key,
         concise_ask
       ]) do
    %{
      id: id,
      kind: kind,
      raiser_id: raiser_id,
      raiser_session_key: raiser_session_key,
      current_raiser_session_key: current_raiser_session_key || raiser_session_key,
      owner_user_id: owner_user_id,
      assignment_id: assignment_id,
      expecter_session_key: expecter_session_key,
      current_expecter_session_key: current_expecter_session_key || expecter_session_key,
      expecter_user_id: expecter_user_id,
      lineage_rung: lineage_rung,
      effort_generation: effort_generation,
      deadline_wake_id: deadline_wake_id,
      raised_at: raised_at,
      deadline_at: deadline_at,
      statute_name: statute_name,
      action_key: action_key,
      question: question,
      concise_ask: concise_ask,
      options: decode_optional_safe(options),
      context: decode_json_safe(context),
      status: status,
      decision: decision,
      rationale: rationale,
      ruled_by: ruled_by,
      ruled_via_principal: ruled_via_principal,
      ruled_via_session_key: ruled_via_session_key,
      ruled_via_session_state: ruled_via_session_state,
      ruled_at: ruled_at,
      ruling_fact_id: ruling_fact_id,
      consumed_at: consumed_at,
      park_wake_id: park_wake_id,
      withdrawn_by: withdrawn_by,
      withdrawn_reason: withdrawn_reason,
      withdrawn_at: withdrawn_at,
      asked_of_role: asked_of_role,
      answer: answer,
      answered_by: answered_by,
      answered_at: answered_at,
      returned_by: returned_by,
      return_reason: return_reason,
      returned_at: returned_at,
      row_version: row_version,
      row_schema_revision: row_schema_revision
    }
  end

  defp request_from_terminal_row(row) do
    request_from_row(row ++ [nil, nil, nil, nil, nil, nil, nil, 1, 1, nil, nil, nil])
  end

  defp list_projection(%{kind: "operator"} = request) do
    operator_projection(request, :list)
  end

  defp list_projection(request) do
    request
    |> without_agent_fields()
    |> Map.drop([
      :context,
      :action_key,
      :owner_user_id,
      :ruling_fact_id,
      :consumed_at,
      :park_wake_id,
      :withdrawn_by
    ])
  end

  defp terminal_project_rows_in_txn(txn, rows, surface, observer_principal) do
    parsed = Enum.map(rows, &request_from_row/1)
    terminal_project_requests_in_txn(txn, parsed, surface, observer_principal)
  end

  defp terminal_project_requests_in_txn(txn, parsed, surface, observer_principal) do
    invalid =
      parsed
      |> Enum.filter(&(&1.kind == "operator" and &1.status in ["ruled", "consumed"]))
      |> Enum.map(fn request -> {request, validate_terminal_request_in_txn(txn, request)} end)
      |> Enum.reject(fn {_request, validation} -> validation.failures == [] end)

    Enum.each(invalid, fn {request, validation} ->
      record_integrity_evidence_in_txn(txn, request.id, validation, surface, observer_principal)
    end)

    invalid =
      if surface == :coordinator_catchup do
        for request <- parsed,
            fields = coordinator_catchup_fields(request),
            fields != [],
            do: {request, %{failures: fields}}
      else
        invalid
      end

    case {surface, invalid} do
      {_, []} ->
        project_readable_decision_rows_in_txn(txn, parsed, surface)

      {listing, invalid} when listing in [:list, :coordinator_catchup] ->
        omissions =
          Enum.map(invalid, fn {request, validation} ->
            %{request_id: request.id, fields: validation.failures}
          end)

        rejected_ids = MapSet.new(omissions, & &1.request_id)
        readable = Enum.reject(parsed, &MapSet.member?(rejected_ids, &1.id))

        %{
          decision_requests: project_readable_decision_rows_in_txn(txn, readable, surface),
          partial: true,
          omissions: omissions
        }

      {:detail, invalid} ->
        {request, _} = Enum.min_by(invalid, fn {request, _} -> request.id end)
        integrity_error(request.id)
    end
  end

  defp coordinator_catchup_fields(request) do
    options = terminal_operator_options_shape(request.options)

    for {field, valid?} <- [
          {"question", non_blank?(request.question)},
          {"options",
           options["nonempty"] and options["labelsNonblankStrings"] and options["labelsDistinct"]},
          {"context", is_map(request.context)},
          {"rowVersion", is_integer(request.row_version) and request.row_version > 0}
        ],
        not valid?,
        do: field
  end

  defp project_readable_decision_rows_in_txn(txn, parsed, surface) do
    assignment_work_items = assignment_work_items_in_txn(txn, parsed)

    fyis =
      RecordFyis.list_many(
        txn,
        "decision_request",
        for(%{kind: "operator", id: id} <- parsed, do: id)
      )

    Enum.map(parsed, fn
      %{kind: "operator"} = request ->
        projection =
          if surface == :coordinator_catchup do
            request
            |> operator_projection(:list)
            |> Map.put(:source_version, request.row_version)
            |> with_project_attribution(request, assignment_work_items)
          else
            request
            |> operator_projection(surface)
            |> with_project_attribution(request, assignment_work_items)
            |> with_coordinator_details(txn, request)
          end

        projection =
          if surface == :detail,
            do: Map.put(projection, :row_version, request.row_version),
            else: projection

        case Map.get(fyis, request.id) do
          nil -> projection
          fyi -> Map.put(projection, :fyi, fyi)
        end

      request ->
        projected =
          if surface == :list do
            list_projection(request)
          else
            without_agent_fields(request)
          end

        with_project_attribution(projected, request, assignment_work_items)
    end)
  end

  defp with_coordinator_details(projection, txn, request) do
    if coordinator_request?(request) do
      cond do
        request.status == "withdrawn" ->
          Map.put(projection, :withdrawn_reason, request.withdrawn_reason)

        true ->
          outages = Tightbeam.CoordinatorHoldDecisions.account_context_in_txn(txn, request)

          context =
            if request.context["retryStatus"] do
              Map.put(
                request.context,
                "retryResults",
                Tightbeam.CoordinatorHoldDecisions.retry_results_in_txn(txn, request.id)
              )
            else
              request.context
            end

          cond do
            outages != [] ->
              Map.put(projection, :context, Map.put(context, "accountOutages", outages))

            context != request.context ->
              Map.put(projection, :context, context)

            true ->
              projection
          end
      end
    else
      projection
    end
  end

  defp operator_projection(request, surface) do
    if request.status == "ruled" do
      base =
        request
        |> Map.take([
          :id,
          :kind,
          :status,
          :question,
          :concise_ask,
          :options,
          :raiser_id,
          :raiser_session_key,
          :current_raiser_session_key,
          :owner_user_id,
          :assignment_id,
          :raised_at,
          :deadline_at,
          :decision,
          :rationale,
          :ruled_by,
          :ruled_via_session_key,
          :ruled_at,
          :ruling_fact_id,
          :consumed_at
        ])
        |> Map.put(:ruling_attribution, ruling_attribution(request))

      if surface == :detail do
        base |> Map.put(:context, request.context) |> Map.put(:action_key, request.action_key)
      else
        base
      end
    else
      if surface == :list do
        Map.take(request, [
          :id,
          :kind,
          :status,
          :question,
          :concise_ask,
          :options,
          :context,
          :raised_at,
          :deadline_at,
          :raiser_id,
          :current_raiser_session_key,
          :assignment_id
        ])
      else
        request
        |> without_agent_fields()
        |> Map.drop([
          :ruled_via_principal,
          :ruled_via_session_state,
          :row_version,
          :row_schema_revision
        ])
      end
    end
  end

  # Which of the listed requests' assignments still exist, and the work item
  # each serves. A missing key means the assignment row is gone.
  defp assignment_work_items_in_txn(txn, requests) do
    ids = requests |> Enum.map(& &1.assignment_id) |> Enum.filter(&is_binary/1) |> Enum.uniq()

    ids
    |> Enum.chunk_every(500)
    |> Enum.flat_map(fn chunk ->
      {predicate, params} = in_predicate("id", chunk, [])
      Txn.q(txn, "SELECT id, workItemId FROM assignments WHERE #{predicate}", params)
    end)
    |> Map.new(fn [id, work_item_id] -> {id, work_item_id} end)
  end

  # Every listed or read request names its product, or says plainly why it
  # cannot. The product is only ever the one recorded when the request was
  # filed; nothing is inferred from sessions, roles or later custody, and a
  # request whose assignment has since been removed is still listed.
  defp with_project_attribution(projected, request, assignment_work_items) do
    context = if is_map(request.context), do: request.context, else: %{}
    project = nonblank_context_string(context, "project")

    assignment_state =
      cond do
        not is_binary(request.assignment_id) -> :none
        Map.has_key?(assignment_work_items, request.assignment_id) -> :present
        true -> :removed
      end

    work_item_id =
      nonblank_context_string(context, "workItemId") ||
        if(assignment_state == :present,
          do: Map.get(assignment_work_items, request.assignment_id)
        )

    association_status =
      case {assignment_state, work_item_id} do
        {:present, _} -> "assignment"
        {:removed, _} -> "assignment-removed"
        {:none, id} when is_binary(id) -> "work-item"
        {:none, nil} -> "none"
      end

    projected
    |> Map.put(:project, project)
    |> Map.put(:project_attribution, if(project, do: "known", else: "unresolved"))
    |> Map.put(
      :project_unresolved_reason,
      if(project, do: nil, else: project_unresolved_reason(request, context, assignment_state))
    )
    |> Map.put(:work_item_id, work_item_id)
    |> Map.put(:association_status, association_status)
  end

  defp project_unresolved_reason(request, context, assignment_state) do
    base =
      nonblank_context_string(context, "projectUnresolvedReason") ||
        case request.kind do
          "operator" -> "no project was recorded when this request was filed"
          "effort" -> "effort check-ins do not record a project"
          "statute" -> "rule approval requests do not record a project"
          "agent" -> "questions between agents do not record a project"
          _ -> "no project was recorded for this request"
        end

    if assignment_state == :removed,
      do: base <> "; its assignment #{request.assignment_id} no longer exists",
      else: base
  end

  defp nonblank_context_string(context, key) do
    case Map.get(context, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp operator_request_context(ask) do
    [
      {"project", Map.get(ask, :project)},
      {"workItemId", Map.get(ask, :work_item_id)},
      {"projectUnresolvedReason", Map.get(ask, :project_unresolved_reason)}
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
    |> Map.merge(%{"note" => ask.note, "supersedes" => ask.supersedes})
  end

  defp without_agent_fields(%{kind: "agent"} = request), do: request
  defp without_agent_fields(request), do: Map.drop(request, @agent_request_fields)

  defp terminal_projection(request), do: operator_projection(request, :detail)

  defp ruling_attribution(%{ruled_via_principal: principal} = request)
       when is_binary(principal) do
    session =
      case request.ruled_via_session_state do
        "known" -> %{state: "known", key: request.ruled_via_session_key}
        "none" -> %{state: "none"}
      end

    %{
      on_behalf_of: "user:" <> request.owner_user_id,
      performer: %{principal: %{state: "known", value: principal}, session: session}
    }
  end

  defp ruling_attribution(request) do
    session =
      if is_binary(request.ruled_via_session_key) do
        %{state: "known", key: request.ruled_via_session_key}
      else
        %{state: "legacy-unknown"}
      end

    %{
      on_behalf_of: "user:" <> request.owner_user_id,
      performer: %{principal: %{state: "legacy-unknown"}, session: session}
    }
  end

  defp validate_terminal_request_in_txn(
         txn,
         request,
         event_counts \\ nil,
         custody_history? \\ true
       ) do
    unless Txn.q(txn, "SELECT schemaVersion FROM decision_request_terminal_epoch WHERE id=0") == [
             [@terminal_schema_version]
           ],
           do:
             raise(DB.Error,
               message:
                 "decision request #{request.id} unavailable: terminal epoch row 0 requires repair"
             )

    [[cutoff]] =
      Txn.q(
        txn,
        "SELECT legacyRulingFactMaxId FROM decision_request_terminal_epoch WHERE id = 0"
      )

    epoch = terminal_epoch(request.ruling_fact_id, cutoff)
    fact_shape = terminal_fact_shape_in_txn(txn, request)

    event_count =
      case event_counts do
        nil ->
          [[count]] =
            Txn.q(
              txn,
              "SELECT COUNT(*) FROM lifecycle_events WHERE kind = 'decision_request_ruled' AND subject = ?1",
              [request.id]
            )

          count

        counts ->
          Map.get(counts, request.id, 0)
      end

    notification_count =
      if epoch == :post_activation do
        # The predecessor census runs before the companion tables are installed.
        layout = if is_nil(event_counts), do: :mixed, else: :inline
        terminal_notification_count_in_txn(txn, request, custody_history?, layout)
      else
        0
      end

    process_request? = coordinator_request?(request)

    raiser_valid =
      if process_request?,
        do: is_nil(request.raiser_session_key),
        else: non_blank?(request.raiser_session_key)

    deadline_valid =
      if process_request? do
        is_nil(request.deadline_at) and is_nil(request.assignment_id)
      else
        is_integer(request.deadline_at) and request.deadline_at > request.raised_at
      end

    request_identity_valid =
      canonical_request_id?(request.id) and request.kind == "operator" and
        non_blank?(request.raiser_id) and non_blank?(request.owner_user_id) and
        raiser_valid and non_blank?(request.action_key) and
        non_blank?(request.question) and is_integer(request.raised_at) and deadline_valid and
        (is_nil(request.assignment_id) or non_blank?(request.assignment_id)) and
        is_map(request.context)

    owner_valid = non_blank?(request.owner_user_id) and raiser_valid

    options_valid = valid_operator_options?(request.options)
    decision_valid = normalized_text?(request.decision)
    rationale_valid = is_nil(request.rationale) or normalized_text?(request.rationale)
    ruled_at_valid = is_integer(request.ruled_at)

    fact_valid =
      is_integer(request.ruling_fact_id) and fact_shape["canonicalCardinality"] == "one"

    principal_valid = terminal_performer_principal_valid?(request, epoch)
    session_valid = terminal_performer_session_valid?(request, epoch)
    lifecycle_valid = request.status == "ruled" and is_nil(request.consumed_at)
    event_valid = event_count == 1

    notification_valid =
      epoch != :post_activation or notification_count == if(process_request?, do: 0, else: 1)

    checks = %{
      "requestIdentity" =>
        terminal_structural_check(request_identity_valid, %{
          "idType" => terminal_type_class(request.id),
          "idCanonical" => canonical_request_id?(request.id),
          "kindState" => terminal_kind_state(request.kind),
          "raiserIdType" => terminal_type_class(request.raiser_id),
          "ownerUserIdType" => terminal_type_class(request.owner_user_id),
          "raiserSessionKeyType" => terminal_type_class(request.raiser_session_key),
          "actionKeyType" => terminal_type_class(request.action_key),
          "questionType" => terminal_type_class(request.question),
          "raisedAtType" => terminal_type_class(request.raised_at),
          "deadlineAtType" => terminal_type_class(request.deadline_at),
          "deadlineOrder" => terminal_deadline_order(request.raised_at, request.deadline_at),
          "assignmentIdType" => terminal_type_class(request.assignment_id),
          "contextType" => terminal_type_class(request.context)
        }),
      "ownerOnBehalfOf" =>
        terminal_structural_check(owner_valid, %{
          "ownerUserIdType" => terminal_type_class(request.owner_user_id),
          "raiserSessionKeyType" => terminal_type_class(request.raiser_session_key),
          "ruledByType" => terminal_type_class(request.ruled_by),
          "ownerPresent" => owner_valid
        }),
      "options" =>
        terminal_structural_check(options_valid, terminal_operator_options_shape(request.options)),
      "decision" =>
        terminal_structural_check(decision_valid, %{
          "type" => terminal_type_class(request.decision),
          "normalizedNonblank" => decision_valid
        }),
      "rationale" =>
        terminal_structural_check(rationale_valid, %{
          "type" => terminal_type_class(request.rationale),
          "contractAccepted" => rationale_valid
        }),
      "ruledAt" =>
        terminal_structural_check(ruled_at_valid, %{
          "type" => terminal_type_class(request.ruled_at)
        }),
      "rulingFactId" =>
        terminal_structural_check(
          fact_valid,
          Map.put(fact_shape, "idType", terminal_type_class(request.ruling_fact_id))
        ),
      "performerPrincipal" =>
        terminal_structural_check(principal_valid, %{
          "epochState" => terminal_epoch_state(epoch),
          "type" => terminal_type_class(request.ruled_via_principal),
          "canonical" => canonical_principal?(request.ruled_via_principal)
        }),
      "performerSession" =>
        terminal_structural_check(session_valid, %{
          "epochState" => terminal_epoch_state(epoch),
          "stateClass" => terminal_session_state_class(request.ruled_via_session_state),
          "keyType" => terminal_type_class(request.ruled_via_session_key),
          "stateKeyConsistent" => terminal_session_state_key_consistent?(request)
        }),
      "lifecycleConsumption" =>
        terminal_structural_check(lifecycle_valid, %{
          "statusState" => terminal_status_state(request.status),
          "consumedAtType" => terminal_type_class(request.consumed_at)
        }),
      "rulingLifecycleEvent" =>
        terminal_structural_check(event_valid, %{
          "canonicalCardinality" => terminal_cardinality(event_count)
        }),
      "raiserNotificationWake" =>
        terminal_structural_check(notification_valid, %{
          "requirementState" => terminal_wake_requirement_state(epoch),
          "canonicalCardinality" => terminal_cardinality(notification_count)
        })
    }

    failures =
      @terminal_failure_fields
      |> Enum.reject(&get_in(checks, [&1, "valid"]))
      |> Enum.sort()

    %{
      failures: failures,
      descriptor: %{
        "schemaVersion" => @terminal_schema_version,
        "causeCode" => @terminal_evidence_cause,
        "checks" => checks,
        "failingFields" => failures
      }
    }
  end

  defp terminal_structural_check(valid, shape), do: Map.put(shape, "valid", valid)

  defp terminal_epoch(ruling_fact_id, cutoff) do
    cond do
      not is_integer(ruling_fact_id) -> :unknown
      ruling_fact_id > cutoff -> :post_activation
      true -> :legacy
    end
  end

  defp terminal_fact_shape_in_txn(txn, request) do
    rows =
      Txn.q(
        txn,
        "SELECT kind, scope FROM condition_facts WHERE id = ?1",
        [request.ruling_fact_id]
      )

    case rows do
      [] ->
        %{
          "idCardinality" => "zero",
          "kindRelation" => "absent",
          "scopeRelation" => "absent",
          "canonicalCardinality" => "zero"
        }

      [[kind, scope]] ->
        kind_match = kind == @terminal_condition_kind
        scope_match = scope == request.id

        %{
          "idCardinality" => "one",
          "kindRelation" => terminal_relation_state(kind_match),
          "scopeRelation" => terminal_relation_state(scope_match),
          "canonicalCardinality" => if(kind_match and scope_match, do: "one", else: "zero")
        }

      _rows ->
        %{
          "idCardinality" => "many",
          "kindRelation" => "ambiguous",
          "scopeRelation" => "ambiguous",
          "canonicalCardinality" => "many"
        }
    end
  end

  defp terminal_operator_options_shape(options) do
    nonempty = is_list(options) and options != []
    members_are_objects = is_list(options) and Enum.all?(options, &is_map/1)

    sole_label_key =
      members_are_objects and Enum.all?(options, fn option -> Map.keys(option) == ["label"] end)

    labels = if sole_label_key, do: Enum.map(options, &Map.fetch!(&1, "label")), else: []
    labels_nonblank = sole_label_key and Enum.all?(labels, &non_blank?/1)
    labels_normalized = labels_nonblank and Enum.all?(labels, &(String.trim(&1) == &1))
    labels_distinct = labels_normalized and Enum.uniq(labels) == labels

    %{
      "type" => terminal_type_class(options),
      "nonempty" => nonempty,
      "membersAreObjects" => members_are_objects,
      "soleLabelKey" => sole_label_key,
      "labelsNonblankStrings" => labels_nonblank,
      "labelsNormalized" => labels_normalized,
      "labelsDistinct" => labels_distinct
    }
  end

  defp terminal_type_class(nil), do: "null"
  defp terminal_type_class(value) when is_binary(value) and value == "", do: "string-empty"

  defp terminal_type_class(value) when is_binary(value) do
    if String.trim(value) == "", do: "string-blank", else: "string-nonblank"
  end

  defp terminal_type_class(value) when is_integer(value), do: "integer"
  defp terminal_type_class(value) when is_float(value), do: "number"
  defp terminal_type_class(value) when is_boolean(value), do: "boolean"
  defp terminal_type_class(value) when is_list(value), do: "array"
  defp terminal_type_class(value) when is_map(value), do: "object"
  defp terminal_type_class(_value), do: "other"

  defp terminal_deadline_order(raised_at, deadline_at)
       when is_integer(raised_at) and is_integer(deadline_at) do
    if deadline_at > raised_at, do: "after", else: "not-after"
  end

  defp terminal_deadline_order(_raised_at, _deadline_at), do: "not-comparable"

  defp terminal_kind_state("operator"), do: "operator"
  defp terminal_kind_state(_kind), do: "other"

  defp terminal_epoch_state(:post_activation), do: "post-activation"
  defp terminal_epoch_state(:legacy), do: "legacy"
  defp terminal_epoch_state(:unknown), do: "unknown"

  defp terminal_session_state_class("known"), do: "known"
  defp terminal_session_state_class("none"), do: "none"
  defp terminal_session_state_class(nil), do: "null"
  defp terminal_session_state_class(_state), do: "other"

  defp terminal_session_state_key_consistent?(request) do
    (request.ruled_via_session_state == "known" and
       non_blank?(request.ruled_via_session_key)) or
      (request.ruled_via_session_state == "none" and
         is_nil(request.ruled_via_session_key)) or
      (is_nil(request.ruled_via_session_state) and
         (is_nil(request.ruled_via_session_key) or non_blank?(request.ruled_via_session_key)))
  end

  defp terminal_status_state("ruled"), do: "ruled"
  defp terminal_status_state("consumed"), do: "consumed"
  defp terminal_status_state(_status), do: "other"

  defp terminal_wake_requirement_state(:post_activation), do: "required"
  defp terminal_wake_requirement_state(:legacy), do: "not-required-legacy"
  defp terminal_wake_requirement_state(:unknown), do: "unknown"

  defp terminal_relation_state(true), do: "match"
  defp terminal_relation_state(false), do: "mismatch"

  defp terminal_cardinality(0), do: "zero"
  defp terminal_cardinality(1), do: "one"
  defp terminal_cardinality(count) when is_integer(count) and count > 1, do: "many"
  defp terminal_cardinality(_count), do: "unknown"

  defp terminal_notification_count_in_txn(
         txn,
         %{raiser_id: @coordinator_raiser} = request,
         _custody_history?,
         layout
       ) do
    prompt_sql = terminal_prompt_sql(layout)

    [[count]] =
      Txn.q(
        txn,
        """
        WITH candidates AS (#{WakeStore.condition_candidates_sql("?1", "?2", layout)})
        SELECT COUNT(*) FROM candidates JOIN wakes ON wakes.wakeId=candidates.wakeId
        WHERE origin='process:tightbeam'
          AND #{prompt_sql} IN (?3, '[woke: fact ' || ?1 || '/' || ?2 || ']' || char(10) || char(10) || ?3)
        """,
        [@terminal_condition_kind, request.id, terminal_notification(request.id)]
      )

    count
  end

  defp terminal_notification_count_in_txn(txn, request, custody_history?, layout) do
    {settlement_due_at, deadline_relative_due_at} = terminal_notification_due_at_contract(request)
    prompt_sql = terminal_prompt_sql(layout)

    [[count]] =
      Txn.q(
        txn,
        """
        WITH candidates AS (#{WakeStore.condition_candidates_sql("?3", "?4", layout)})
        SELECT COUNT(*) FROM candidates JOIN wakes ON wakes.wakeId=candidates.wakeId
        WHERE targetRole IS NULL AND origin = 'process:tightbeam'
          AND #{prompt_sql} IN (
                ?2,
                '[woke: fact ' || ?3 || '/' || ?4 || ']' || char(10) || char(10) || ?2
              )
          AND consumer = 'prompt' AND candidates.conditionAfterId < ?5
          AND candidates.dueAt IN (?6, ?9) AND targetGate = 0
          AND reresolve IS NULL AND reresolveSeed IS NULL AND reresolveRung IS NULL
          AND ((?7 IS NULL AND creatorSessionKey IS NULL) OR creatorSessionKey = ?7)
          AND ((state = 'pending' AND firedAt IS NULL AND firedBy IS NULL) OR
               (state = 'pending' AND firedAt IS NOT NULL AND firedBy = 'condition') OR
               (state = 'fired' AND firedAt IS NOT NULL AND firedBy = 'condition'))
          AND ((?8 = 0 AND (sessionKey = ?1 OR
                (state = 'fired' AND wakes.wakeId IN (SELECT value FROM json_each(?10)))))
               OR (?8 = 1 AND sessionKey != ?1))
        """,
        [
          request.current_raiser_session_key,
          terminal_notification(request.id),
          @terminal_condition_kind,
          request.id,
          request.ruling_fact_id,
          settlement_due_at,
          request.ruled_via_session_key,
          if(late_route_marker_count_in_txn(txn, request.id) == 1, do: 1, else: 0),
          deadline_relative_due_at,
          # The stamped predecessor activation predates custody/delivery linkage.
          # Its original recipient checks remain exact; current reads always
          # validate historical custody using the current schema contract.
          JSON.encode!(
            if(custody_history?,
              do: terminal_historical_notification_ids_in_txn(txn, request, layout),
              else: []
            )
          )
        ]
      )

    count
  end

  @doc false
  # Delivered notices for one request (?1 kind, ?2 request id) whose recipient
  # is not ?3. CROSS JOIN pins the join order to start from the request's few
  # condition candidates. Left to choose, SQLite starts from every fired wake
  # and reads each one's turn, once per ruled request in a listing.
  def terminal_historical_notifications_sql(layout) do
    """
    WITH candidates AS (#{WakeStore.condition_candidates_sql("?1", "?2", layout)})
    SELECT w.wakeId,w.sessionKey,t.createdAt
    FROM candidates
    CROSS JOIN wakes w ON w.wakeId=candidates.wakeId
    CROSS JOIN turns t ON t.seq=w.deliveredTurnSeq
    WHERE w.state='fired'
      AND w.firedAt IS NOT NULL AND t.sessionKey=w.sessionKey
      AND w.sessionKey!=?3
    """
  end

  defp terminal_prompt_sql(:inline), do: "wakes.prompt"
  defp terminal_prompt_sql(:mixed), do: Tightbeam.WakeMessages.prompt_sql()

  # A delivered notice is immutable history. A later custody transfer changes
  # the accountable raiser, not the recipient who actually received that notice.
  # Accept that historical recipient only through the recorded decision moves.
  defp terminal_historical_notification_ids_in_txn(txn, request, layout) do
    Txn.q(
      txn,
      terminal_historical_notifications_sql(layout),
      [@terminal_condition_kind, request.id, request.current_raiser_session_key]
    )
    |> Enum.filter(fn [_id, recipient, delivered_at] ->
      moves =
        Txn.q(
          txn,
          """
          SELECT e.ts,json_extract(e.detail,'$.fromSessionKey'),
                 json_extract(e.detail,'$.toSessionKey'),
                 COALESCE(json_extract(b.value,'$.currentRaiserSessionKey'),json_extract(b.value,'$.raiserSessionKey')),
                 COALESCE(json_extract(a.value,'$.currentRaiserSessionKey'),json_extract(a.value,'$.raiserSessionKey'))
          FROM lifecycle_events e,
               json_each(e.detail,'$.before.decisions') b,
               json_each(e.detail,'$.after.decisions') a
          WHERE e.kind='session_custody_transferred' AND e.ts>=?1
            AND json_extract(b.value,'$.id')=?2 AND json_extract(a.value,'$.id')=?2
            AND json_extract(b.value,'$.raiserSessionKey')=?3
            AND json_extract(a.value,'$.raiserSessionKey')=?3
            AND COALESCE(json_extract(b.value,'$.currentRaiserSessionKey'),json_extract(b.value,'$.raiserSessionKey'))
                != COALESCE(json_extract(a.value,'$.currentRaiserSessionKey'),json_extract(a.value,'$.raiserSessionKey'))
          ORDER BY e.id DESC
          """,
          [delivered_at, request.id, request.raiser_session_key]
        )

      moves != [] and
        Enum.reduce_while(moves, request.current_raiser_session_key, fn
          [at, from, to, from, to], current
          when at > delivered_at and to == current and is_binary(from) ->
            {:cont, from}

          _, _ ->
            {:halt, nil}
        end) == recipient
    end)
    |> Enum.map(fn [id, _, _] -> id end)
  end

  # New rulings commit a wake that is immediately eligible for durable recovery.
  # The deadline-relative form is accepted only for historical post-activation
  # rows written before settlement-time delivery; every other dueAt remains dirt.
  defp terminal_notification_due_at_contract(request) do
    settlement = if is_integer(request.ruled_at), do: request.ruled_at, else: nil

    deadline_relative =
      if is_integer(settlement) and is_integer(request.deadline_at) and
           is_integer(request.raised_at) and request.deadline_at > request.raised_at,
         do: settlement + (request.deadline_at - request.raised_at),
         else: nil

    {settlement, deadline_relative}
  end

  defp terminal_performer_principal_valid?(request, :post_activation),
    do: canonical_principal?(request.ruled_via_principal)

  defp terminal_performer_principal_valid?(request, :legacy),
    do: is_nil(request.ruled_via_principal)

  defp terminal_performer_principal_valid?(request, :unknown),
    do: is_nil(request.ruled_via_principal) or canonical_principal?(request.ruled_via_principal)

  defp terminal_performer_session_valid?(request, :post_activation) do
    (request.ruled_via_session_state == "known" and
       non_blank?(request.ruled_via_session_key)) or
      (request.ruled_via_session_state == "none" and is_nil(request.ruled_via_session_key))
  end

  defp terminal_performer_session_valid?(request, :legacy),
    do: is_nil(request.ruled_via_session_state)

  defp terminal_performer_session_valid?(request, :unknown),
    do:
      terminal_performer_session_valid?(request, :post_activation) or
        terminal_performer_session_valid?(request, :legacy)

  defp record_integrity_refusal_in_txn(
         txn,
         request_id,
         validation,
         surface,
         observer_principal
       ) do
    record_integrity_evidence_in_txn(
      txn,
      request_id,
      validation,
      surface,
      observer_principal
    )

    integrity_error(request_id)
  end

  defp record_integrity_evidence_in_txn(
         txn,
         request_id,
         validation,
         surface,
         observer_principal
       ) do
    failures = validation.failures
    fields = failures |> Enum.sort() |> JSON.encode!()
    descriptor = canonical_json(validation.descriptor)

    digest = :crypto.hash(:sha256, descriptor) |> Base.encode16(case: :lower)

    try do
      Txn.q(
        txn,
        """
        INSERT OR IGNORE INTO decision_request_integrity_evidence
          (requestId, shapeDigest, schemaVersion, causeCode, failingFields,
           firstSurface, firstObservedAt, observerPrincipal)
        VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
        """,
        [
          request_id,
          digest,
          @terminal_schema_version,
          @terminal_evidence_cause,
          fields,
          to_string(surface),
          now(),
          observer_principal
        ]
      )

      case Txn.q(
             txn,
             "SELECT schemaVersion, causeCode, failingFields FROM decision_request_integrity_evidence WHERE requestId=?1 AND shapeDigest=?2",
             [request_id, digest]
           ) do
        [[@terminal_schema_version, @terminal_evidence_cause, ^fields]] ->
          :ok

        [_other] ->
          raise IntegrityEvidenceConflict,
            message: "integrity evidence immutable payload conflict"

        [] ->
          raise IntegrityEvidenceUnavailable,
            message: "integrity evidence insert was not durable"
      end
    rescue
      error in [IntegrityEvidenceConflict, IntegrityEvidenceUnavailable] ->
        reraise error, __STACKTRACE__

      error ->
        raise IntegrityEvidenceUnavailable,
          message: "integrity evidence unavailable: #{Exception.message(error)}"
    end
  end

  defp integrity_error(request_id),
    do: %{
      code: @terminal_integrity_code,
      message: "decision request integrity check failed",
      request_id: request_id
    }

  defp integrity_evidence_error(suffix),
    do: %{
      code: "decision_request_integrity_evidence_#{suffix}",
      message: "decision request integrity evidence #{suffix}"
    }

  defp canonical_request_id?(id) when is_binary(id),
    do:
      Regex.match?(
        ~r/\Adr_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/,
        id
      )

  defp canonical_request_id?(_id), do: false

  defp non_blank?(value), do: is_binary(value) and String.trim(value) != ""
  defp normalized_text?(value), do: non_blank?(value) and String.trim(value) == value

  defp observe_terminal_step(opts, step) do
    if observer = Keyword.get(opts, :transaction_step_hook), do: observer.(step)
  end

  defp canonical_principal?("user:" <> suffix), do: non_blank?(suffix)
  defp canonical_principal?("session:" <> suffix), do: non_blank?(suffix)
  defp canonical_principal?("process:" <> suffix), do: non_blank?(suffix)
  defp canonical_principal?(_value), do: false

  defp valid_operator_options?(options) when is_list(options) and options != [] do
    labels =
      Enum.map(options, fn
        %{"label" => label} = option when map_size(option) == 1 -> label
        _ -> nil
      end)

    Enum.all?(labels, &normalized_text?/1) and Enum.uniq(labels) == labels
  end

  defp valid_operator_options?(_options), do: false

  defp terminal_notification(request_id) do
    "Decision request #{request_id} was ruled. Read it with tightbeam decision-request --request #{request_id}."
  end

  defp observer_principal(call), do: call |> Map.fetch!(:principal) |> principal_id()

  defp waiver_in_txn(txn, id) do
    [[id, raiser_id, statute_name, granted_by, granted_at, reason, revoked_by, revoked_at]] =
      Txn.q(
        txn,
        "SELECT id, raiserId, statuteName, grantedBy, grantedAt, reason, revokedBy, revokedAt FROM escalation_waivers WHERE id = ?1",
        [id]
      )

    %{
      id: id,
      raiser_id: raiser_id,
      statute_name: statute_name,
      granted_by: granted_by,
      granted_at: granted_at,
      reason: reason,
      revoked_by: revoked_by,
      revoked_at: revoked_at
    }
  end

  defp visibility(_db, %{principal: {:process, _}}, _owner), do: {"1", []}

  defp visibility(db, call, owner_user_id) do
    owner_user_id =
      case call.principal do
        {:session, key} ->
          case Org.get(db, key) do
            %{owner_user_id: owner} -> owner
            _ -> owner_user_id
          end

        {:user, owner} ->
          owner

        _ ->
          owner_user_id
      end

    raiser = raiser_id(call)

    effort =
      case call.principal do
        {:session, key} -> {"COALESCE(currentExpecterSessionKey,expecterSessionKey) = ?", key}
        {:user, user} -> {"expecterUserId = ?", user}
        _ -> {"0", nil}
      end

    statute =
      if is_binary(owner_user_id),
        do: {"(ownerUserId = ? OR raiserId = ?)", [owner_user_id, raiser]},
        else: {"raiserId = ?", [raiser]}

    operator =
      case call.principal do
        {:user, user_id} -> {"ownerUserId = ?", [user_id]}
        {:session, _session_key} -> {"ownerUserId = ?", [owner_user_id]}
        _ -> {"0", []}
      end

    {effort_sql, effort_params} =
      case effort do
        {"0", nil} -> {"0", []}
        {sql, value} -> {sql, [value]}
      end

    {statute_sql, statute_params} = statute
    {operator_sql, operator_params} = operator
    {agent_sql, agent_params} = agent_visibility(call, raiser, owner_user_id)
    params = statute_params ++ effort_params ++ operator_params ++ agent_params

    numbered =
      ("(kind = 'statute' AND #{statute_sql}) OR " <>
         "(kind = 'effort' AND #{effort_sql}) OR " <>
         "(kind = 'operator' AND #{operator_sql}) OR " <>
         "(kind = 'agent' AND #{agent_sql})")
      |> number_placeholders()

    {numbered, params}
  end

  defp agent_visibility(call, raiser, owner_user_id) do
    {asked_sql, asked_params} =
      case call.principal do
        {:session, key} -> {"COALESCE(currentExpecterSessionKey,expecterSessionKey) = ?", [key]}
        {:user, user} -> {"expecterUserId = ?", [user]}
        _ -> {"0", []}
      end

    case call.principal do
      {kind, _} when kind in [:user, :session] and is_binary(owner_user_id) ->
        {"(raiserId = ? OR ownerUserId = ? OR #{asked_sql})",
         [raiser, owner_user_id] ++ asked_params}

      _ ->
        {"(raiserId = ? OR #{asked_sql})", [raiser] ++ asked_params}
    end
  end

  defp shift_params(where) do
    Regex.replace(~r/\?(\d+)/, where, fn _, number ->
      "?" <> Integer.to_string(String.to_integer(number) + 1)
    end)
  end

  defp number_placeholders(sql) do
    {parts, _} =
      String.split(sql, "?")
      |> Enum.map_reduce(0, fn
        part, 0 -> {part, 1}
        part, index -> {"#{index}" <> part, index + 1}
      end)

    Enum.join(parts, "?")
  end

  # An ordinary request is keyed by the exact action its raiser attempted. An EPISODE is
  # keyed by the condition instead, so every caller tripping the same condition on the
  # same statute lands on one request: `decision_requests_one_open` then does the dedup
  # that already exists, with no second mechanism to keep in step.
  defp action_key(_call, episode_key) when is_binary(episode_key),
    do: @episode_prefix <> episode_key

  defp action_key(call, nil), do: digest(call)

  # An episode-keyed request is raised by the substrate, not by whoever happened to trip
  # it: the dedup key is (statute, episode_key) alone, so binding it to a session would
  # both fragment the episode per caller and let `withdraw_for_retired/2` retire an
  # episode that outlives any one session. The owner still comes from the real call, so
  # the notification lands with an accountable person. Same shape the effort requests use.
  defp raiser(_call, episode_key) when is_binary(episode_key), do: {"process:tightbeam", nil}
  defp raiser(call, nil), do: {raiser_id(call), raiser_session_key(call)}

  defp raiser_id(%{principal: {:session, key}}), do: "session:" <> key
  defp raiser_id(call), do: Map.fetch!(call, :origin)

  defp raiser_session_key(%{principal: {:session, key}}), do: key
  defp raiser_session_key(_call), do: nil

  defp owner_user_id!(db, %{principal: {:session, key}}) do
    case Org.get(db, key) do
      %{owner_user_id: owner} -> owner
      _ -> raise ArgumentError, "unknown raiser session: #{key}"
    end
  end

  defp owner_user_id!(_db, %{principal: {:user, user_id}}), do: user_id

  defp owner_user_id!(_db, %{principal: {:remedy, %{owner: owner}}})
       when is_binary(owner),
       do: owner

  defp owner_user_id!(db, %{principal: {:process, _process}} = call),
    do: org_owner_user_id!(db, call)

  defp owner_user_id!(_db, %{origin: "user:" <> user_id}), do: user_id

  defp owner_user_id!(db, %{origin: "agent:" <> role}) do
    with {:ok, session_key, _fallback} <- Tightbeam.Origin.resolve_agent(db, role),
         %{owner_user_id: owner} <- Org.get(db, session_key) do
      owner
    else
      _ -> raise ArgumentError, "unknown raiser origin: agent:#{role}"
    end
  end

  defp owner_user_id!(db, %{origin: "process:" <> _process} = call),
    do: org_owner_user_id!(db, call)

  defp owner_user_id!(_db, call),
    do: raise(ArgumentError, "raiser has no accountable owner: #{call.origin}")

  # Process-originated requests use the same stable first-admin owner selection
  # as the gateway's existing organization-owner notifications.
  defp org_owner_user_id!(db, call) do
    case DB.query(
           db,
           "SELECT userId FROM users WHERE isAdmin = 1 ORDER BY createdAt, userId LIMIT 1",
           []
         ) do
      {:ok, [[owner_user_id]]} ->
        owner_user_id

      {:ok, []} ->
        raise ArgumentError, "process request has no organization owner: #{call.origin}"

      {:error, reason} ->
        raise ArgumentError,
              "cannot resolve organization owner for process request #{call.origin}: #{inspect(reason)}"
    end
  end

  defp statute_name(statute), do: Map.get(statute, :name) || Map.fetch!(statute, "name")

  defp deny_error(statute) do
    %{
      code: "escalation_denied",
      message: Map.get(statute, :text) || Map.get(statute, "text") || "owner denied the action"
    }
  end

  defp assignment_id(call) do
    params = Map.fetch!(call, :params)

    Map.get(params, :assignment_id) || Map.get(params, "assignment_id") ||
      Map.get(params, "assignmentId")
  end

  defp param(call, key),
    do: Map.get(call.params, key) || Map.get(call.params, Atom.to_string(key))

  defp decision_deadline_ms,
    do:
      Application.get_env(
        :tightbeam,
        :escalation_decision_deadline_ms,
        @default_decision_deadline_ms
      )

  defp fetch_string!(map, key) do
    value = Map.get(map, key) || Map.get(map, Atom.to_string(key))
    if is_binary(value), do: value, else: raise(ArgumentError, "#{key} is required")
  end

  defp operator_deadline_notification(request) do
    "Operator decision #{request.id} passed its deadline unanswered.\n" <>
      "Asked by: #{request.raiser_id}\n" <>
      "Request: #{request.question}\n" <>
      "Read it with tightbeam decision-request --request #{request.id}."
  end

  defp changed_decision_transition(
         %{id: id, status: old_status} = before,
         %{id: id, status: new_status},
         principal,
         verb
       )
       when old_status != new_status do
    decision_transition(before, old_status, new_status, principal, verb)
  end

  defp changed_decision_transition(_before, _after, _principal, _verb), do: nil

  defp decision_transition(request, old_status, new_status, principal, verb) do
    %{
      verb: verb,
      domain: "decision_request",
      row_id: request.id,
      owner_user_id: request.owner_user_id,
      principal: principal,
      bindings: %{decision_request_id: request.id},
      field: %{name: "status", old: old_status, new: new_status}
    }
  end

  defp nudge(_opts, nil), do: :ok
  defp nudge(_opts, []), do: :ok

  defp nudge(opts, fact_ids) do
    if Keyword.has_key?(opts, :scheduler) do
      Wakes.nudge_matching(Keyword.fetch!(opts, :scheduler), fact_ids)
    else
      :ok
    end
  end

  defp normalize_map(map) do
    Map.new(map, fn {key, value} -> {to_string(key), normalize_value(value)} end)
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp normalize_value(value) when is_map(value), do: normalize_map(value)
  defp normalize_value(value) when is_list(value), do: Enum.map(value, &normalize_value/1)
  defp normalize_value(value), do: value

  defp canonical_json(value) when is_map(value) do
    members =
      value
      |> Enum.reject(fn {_key, item} -> is_nil(item) end)
      |> Enum.map(fn {key, item} -> {to_string(key), item} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, item} -> [JSON.encode!(key), ?:, canonical_json(item)] end)
      |> Enum.intersperse(?,)

    IO.iodata_to_binary([?{, members, ?}])
  end

  defp canonical_json(value) when is_list(value) do
    items = value |> Enum.map(&canonical_json/1) |> Enum.intersperse(?,)
    IO.iodata_to_binary([?[, items, ?]])
  end

  defp canonical_json(value), do: JSON.encode!(value)

  defp encode_optional(nil), do: nil
  defp encode_optional(value), do: JSON.encode!(value)
  defp decode_optional_safe(nil), do: nil
  defp decode_optional_safe(value), do: decode_json_safe(value)

  # Stored JSON that no longer decodes stays a marked value carrying the parser's
  # reason; projections refuse it instead of presenting it as decoded data.
  defp decode_json_safe(value) do
    case JSON.decode(value) do
      {:ok, decoded} -> decoded
      {:error, error} -> {:invalid_json, error}
    end
  end

  defp validate_options!(nil), do: nil

  defp validate_options!(options) when is_list(options) do
    Enum.map(options, fn option ->
      label = Map.get(option, :label) || Map.get(option, "label")
      effect = Map.get(option, :effect) || Map.get(option, "effect")

      if is_binary(label) and effect in ["allow", "deny"] do
        %{"label" => label, "effect" => effect}
      else
        raise ArgumentError, "options must contain label and allow|deny effect"
      end
    end)
  end

  defp validate_options!(_options),
    do: raise(ArgumentError, "options must contain label and allow|deny effect")

  defp error(code, message), do: %{code: code, message: message}
  defp now, do: System.system_time(:millisecond)
end
