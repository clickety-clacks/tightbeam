defmodule Tightbeam.HarnessHealth do
  @moduledoc """
  Durable incident foundation for shared harness failures.

  Observations are append-only evidence. An authoritative provider observation
  opens an incident immediately. Inferred failure evidence needs two distinct
  sessions on the same shared harness and in the same class inside the bounded
  window. Resolution appends normal-turn evidence and retracts the class fact;
  neither observations nor incidents are deleted.

  Runtime producers call the transaction-owned helpers here so a failed turn
  cannot commit without its evidence and a delivered turn cannot commit
  without clearing the affected shared harness. Recovery probing and process
  recycling remain outside this module.
  """

  alias Tightbeam.{
    ConditionFacts,
    DB,
    EventLog,
    ErrorDiagnostic,
    Gateway,
    Harness,
    HarnessProcess,
    HarnessHealth.ModelRateLimit,
    Id,
    Ledger,
    Model,
    Org,
    Wire.Payloads,
    Projection,
    RecordFyis,
    Wakes
  }

  alias Tightbeam.DB.Txn
  alias Tightbeam.HarnessHealth.CompactionObservation

  @failure_classes ~w(
    auth-dead rate-limit-dead adapter_unavailable model_unavailable task_crash
    interrupted-outcome-unknown
  )
  @other_failure_class "other"
  @redeliverable_failure_classes ~w(
    auth-dead rate-limit-dead adapter_unavailable model_unavailable task_crash
    interrupted-outcome-unknown
  )
  @prod_shape_consumers ["assignment_prodder"]
  @failure_evidence ~w(authoritative-provider terminal-failure)
  @evidence_window_ms 120_000
  @harness_health_schema_stamp "harness-health-other-v1-019"
  # Schema.ensure_all invokes module bootstraps before the repository's final
  # stamp is installed. HarnessHealth must not migrate at any intermediate
  # stamp: this one exact stamp is the reviewed execution-time predecessor.
  @harness_health_predecessor_stamp "cannot-proceed-v1-019"
  @legacy_object_set_sha256 "97ec5ee389c4f1b8d1b932dcfbc9fc59472a9c721a82968b013f63f54b52ebaf"
  @legacy_two_class_object_set_sha256 "be16933e4a429970358325fe941e258e6838e0e0b789a5d0b470bdb1269dcc3e"
  @target_object_set_sha256 "c811a7a0584197a7111e317f128b1bd9c08b21450511654b84f691ecc325a150"
  @target_object_names ~w(
    harness_health_observations harness_health_observation_window
    harness_health_observation_incident harness_health_incidents
    harness_health_one_open_class harness_health_other_one_open
    harness_health_incident_history harness_health_members harness_health_member_session
    harness_health_assignments harness_health_assignment_session harness_health_other_idempotency
    harness_health_other_reviews harness_health_other_routes harness_health_class_promotions
    harness_health_other_review_events harness_health_prod_suppressions harness_health_schema_stamp
    harness_health_observation_assignment_holder harness_health_observation_identity_immutable
    harness_health_observation_evidence_immutable
    harness_health_observation_attachment_once harness_health_observation_no_delete
    harness_health_incident_identity_immutable harness_health_incident_resolution_once
    harness_health_incident_no_delete harness_health_member_immutable_update
    harness_health_member_immutable_delete harness_health_assignment_holder
    harness_health_assignment_immutable_update harness_health_assignment_immutable_delete
    harness_health_other_route_target_unique harness_health_other_route_identity_immutable
    harness_health_other_route_terminal_once harness_health_other_review_event_append_only_update
    harness_health_other_route_pending_terminal harness_health_other_route_no_delete
    harness_health_other_review_event_append_only_delete harness_health_class_promotion_close_once
  )

  @observation_columns ~w(
    id correlation_id harness host failure_class evidence_kind session_key
    assignment_id observed_at cause principal incident_id description description_digest
    observed_state evidence_mode exact_observed_error exact_probe output_digest
    recovery_condition recovery_condition_digest recovery_satisfied not_known_class_reason
    valid_until world_status redaction_confirmed
  )a

  @incident_columns ~w(
    id harness host failure_class state opened_at open_observation_id opened_fact_id
    resolved_at resolution_observation_id resolved_fact_id description_digest expires_at
    expired_at expiry_fact_id
  )a

  @ddl """
  CREATE TABLE IF NOT EXISTS harness_health_observations (
    id            TEXT PRIMARY KEY,
    correlationId TEXT NOT NULL UNIQUE,
    harness       TEXT NOT NULL CHECK(length(trim(harness)) > 0),
    host          TEXT NOT NULL CHECK(length(trim(host)) > 0),
    failureClass  TEXT NOT NULL CHECK(failureClass IN (
                    'auth-dead','rate-limit-dead','adapter_unavailable','model_unavailable',
                    'task_crash','interrupted-outcome-unknown','other'
                  )),
    evidenceKind  TEXT NOT NULL CHECK(evidenceKind IN (
                    'authoritative-provider','terminal-failure','normal-turn-success'
                  )),
    sessionKey    TEXT REFERENCES sessions(sessionKey),
    assignmentId TEXT REFERENCES assignments(id),
    observedAt    INTEGER NOT NULL CHECK(observedAt >= 0),
    cause         TEXT NOT NULL CHECK(length(trim(cause)) > 0),
    principal     TEXT NOT NULL CHECK(length(trim(principal)) > 0),
    incidentId    TEXT REFERENCES harness_health_incidents(id)
                    DEFERRABLE INITIALLY DEFERRED,
    description TEXT,
    descriptionDigest TEXT,
    observedState TEXT,
    evidenceMode TEXT CHECK(evidenceMode IS NULL OR evidenceMode IN ('exact_error','probe_digest')),
    exactObservedError TEXT,
    exactProbe TEXT,
    outputDigest TEXT,
    recoveryCondition TEXT,
    recoveryConditionDigest TEXT,
    recoverySatisfied INTEGER CHECK(recoverySatisfied IS NULL OR recoverySatisfied IN (0,1)),
    notKnownClassReason TEXT,
    validUntil INTEGER,
    worldStatus TEXT CHECK(worldStatus IS NULL OR worldStatus IN ('PROVEN','UNKNOWN')),
    redactionConfirmed INTEGER CHECK(redactionConfirmed IS NULL OR redactionConfirmed IN (0,1)),
    CHECK(evidenceKind != 'terminal-failure' OR sessionKey IS NOT NULL),
    CHECK(evidenceKind != 'normal-turn-success' OR incidentId IS NOT NULL),
    CHECK(assignmentId IS NULL OR sessionKey IS NOT NULL),
    CHECK(failureClass != 'other' OR evidenceKind != 'authoritative-provider' OR
      (evidenceKind = 'authoritative-provider' AND
       description IS NOT NULL AND descriptionDigest IS NOT NULL AND
       observedState IS NOT NULL AND exactProbe IS NOT NULL AND
       recoveryCondition IS NOT NULL AND recoveryConditionDigest IS NOT NULL AND
       notKnownClassReason IS NOT NULL AND validUntil IS NOT NULL AND
       worldStatus IS NOT NULL AND redactionConfirmed = 1 AND
       recoverySatisfied IS NULL AND
       ((evidenceMode = 'exact_error' AND exactObservedError IS NOT NULL AND outputDigest IS NULL) OR
        (evidenceMode = 'probe_digest' AND exactObservedError IS NULL AND outputDigest IS NOT NULL)))),
    CHECK(failureClass != 'other' OR evidenceKind != 'normal-turn-success' OR
      (description IS NULL AND exactObservedError IS NULL AND recoveryCondition IS NULL AND
       notKnownClassReason IS NULL AND validUntil IS NULL AND
       observedState IS NOT NULL AND exactProbe IS NOT NULL AND
       evidenceMode = 'probe_digest' AND outputDigest IS NOT NULL AND
       recoveryConditionDigest IS NOT NULL AND recoverySatisfied = 1 AND
       worldStatus = 'PROVEN' AND redactionConfirmed = 1)),
    CHECK(failureClass = 'other' OR
      description IS NULL AND descriptionDigest IS NULL AND observedState IS NULL AND
      evidenceMode IS NULL AND exactObservedError IS NULL AND exactProbe IS NULL AND
      outputDigest IS NULL AND recoveryCondition IS NULL AND recoveryConditionDigest IS NULL AND
      recoverySatisfied IS NULL AND notKnownClassReason IS NULL AND validUntil IS NULL AND
      worldStatus IS NULL AND redactionConfirmed IS NULL)
  );
  CREATE INDEX IF NOT EXISTS harness_health_observation_window
    ON harness_health_observations
      (harness, host, failureClass, evidenceKind, observedAt, sessionKey);
  CREATE INDEX IF NOT EXISTS harness_health_observation_incident
    ON harness_health_observations (incidentId, observedAt, id);

  CREATE TABLE IF NOT EXISTS harness_health_incidents (
    id                      TEXT PRIMARY KEY,
    harness                 TEXT NOT NULL CHECK(length(trim(harness)) > 0),
    host                    TEXT NOT NULL CHECK(length(trim(host)) > 0),
    failureClass            TEXT NOT NULL CHECK(failureClass IN (
                              'auth-dead','rate-limit-dead','adapter_unavailable',
                              'model_unavailable','task_crash','interrupted-outcome-unknown','other'
                            )),
    state                   TEXT NOT NULL CHECK(state IN ('open','resolved','expired')),
    openedAt                INTEGER NOT NULL CHECK(openedAt >= 0),
    openObservationId       TEXT NOT NULL REFERENCES harness_health_observations(id)
                              DEFERRABLE INITIALLY DEFERRED,
    openedFactId            INTEGER REFERENCES condition_facts(id),
    resolvedAt              INTEGER,
    resolutionObservationId TEXT REFERENCES harness_health_observations(id)
                              DEFERRABLE INITIALLY DEFERRED,
    resolvedFactId          INTEGER REFERENCES condition_facts(id),
    descriptionDigest       TEXT,
    expiresAt               INTEGER,
    expiredAt               INTEGER,
    expiryFactId            INTEGER REFERENCES condition_facts(id),
    CHECK(
      (state = 'open' AND resolvedAt IS NULL AND resolutionObservationId IS NULL AND
       resolvedFactId IS NULL AND expiredAt IS NULL AND expiryFactId IS NULL)
      OR
      (state = 'resolved' AND resolvedAt >= openedAt AND
       resolutionObservationId IS NOT NULL AND expiredAt IS NULL AND
       (failureClass = 'other' OR resolvedFactId IS NOT NULL))
      OR
      (state = 'expired' AND expiredAt >= openedAt AND
       resolvedAt IS NULL AND resolutionObservationId IS NULL AND resolvedFactId IS NULL AND
       (failureClass = 'other' OR expiryFactId IS NOT NULL))
    ),
    CHECK(failureClass != 'other' OR
      (descriptionDigest IS NOT NULL AND expiresAt IS NOT NULL)),
    CHECK(failureClass = 'other' OR
      (descriptionDigest IS NULL AND expiresAt IS NULL AND expiredAt IS NULL AND expiryFactId IS NULL))
  );
  CREATE UNIQUE INDEX IF NOT EXISTS harness_health_one_open_class
    ON harness_health_incidents (harness, host, failureClass)
    WHERE state = 'open' AND failureClass != 'other';
  CREATE UNIQUE INDEX IF NOT EXISTS harness_health_other_one_open
    ON harness_health_incidents (harness, host, descriptionDigest)
    WHERE state = 'open' AND failureClass = 'other';
  CREATE INDEX IF NOT EXISTS harness_health_incident_history
    ON harness_health_incidents (harness, host, openedAt, id);

  CREATE TABLE IF NOT EXISTS harness_health_members (
    incidentId TEXT NOT NULL REFERENCES harness_health_incidents(id),
    sessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    PRIMARY KEY (incidentId, sessionKey)
  );
  CREATE INDEX IF NOT EXISTS harness_health_member_session
    ON harness_health_members (sessionKey, incidentId);

  CREATE TABLE IF NOT EXISTS harness_health_assignments (
    incidentId   TEXT NOT NULL,
    assignmentId TEXT NOT NULL REFERENCES assignments(id),
    sessionKey   TEXT NOT NULL REFERENCES sessions(sessionKey),
    PRIMARY KEY (incidentId, assignmentId),
    FOREIGN KEY (incidentId, sessionKey)
      REFERENCES harness_health_members(incidentId, sessionKey)
      DEFERRABLE INITIALLY DEFERRED
  );
  CREATE INDEX IF NOT EXISTS harness_health_assignment_session
    ON harness_health_assignments (sessionKey, incidentId);

  CREATE TABLE IF NOT EXISTS harness_health_other_idempotency (
    principalRef TEXT NOT NULL,
    operation TEXT NOT NULL,
    idempotencyKey TEXT NOT NULL,
    requestFingerprint TEXT NOT NULL,
    response TEXT NOT NULL,
    PRIMARY KEY (principalRef, operation, idempotencyKey)
  );

  CREATE TABLE IF NOT EXISTS harness_health_other_reviews (
    incidentId TEXT PRIMARY KEY REFERENCES harness_health_incidents(id),
    state TEXT NOT NULL CHECK(state IN ('pending','closed')),
    custodian TEXT NOT NULL,
    routeOrdinal INTEGER NOT NULL CHECK(routeOrdinal >= 0),
    outcome TEXT CHECK(outcome IS NULL OR outcome IN ('confirmed_other','reclassified','promotion_required')),
    namedClass TEXT,
    promotionCaseId TEXT,
    reviewer TEXT,
    cause TEXT,
    closedAt INTEGER,
    CHECK(outcome != 'reclassified' OR namedClass IS NOT NULL),
    CHECK(outcome = 'reclassified' OR namedClass IS NULL)
  );

  CREATE TABLE IF NOT EXISTS harness_health_other_routes (
    incidentId TEXT NOT NULL REFERENCES harness_health_incidents(id),
    ordinal INTEGER NOT NULL CHECK(ordinal >= 0),
    recipient TEXT NOT NULL,
    targetKind TEXT NOT NULL CHECK(targetKind IN ('session','owner_user')),
    targetRef TEXT NOT NULL,
    relation TEXT NOT NULL CHECK(relation IN ('parent','ancestor','owner_main','owner_user')),
    state TEXT NOT NULL CHECK(state IN ('skipped','pending','delivered','non_delivered','alerted')),
    closedReason TEXT,
    noticeWakeId TEXT,
    turnSeq INTEGER,
    createdAt INTEGER NOT NULL,
    resolvedAt INTEGER,
    settledAt INTEGER,
    CHECK(
      (state = 'skipped' AND closedReason IN ('inactive','foreign_owner','cycle','hop_limit')) OR
      (state = 'non_delivered' AND closedReason IN ('failed','failed_unknown','canceled','target_retired')) OR
      (state IN ('pending','delivered') AND closedReason IS NULL) OR
      (state = 'alerted' AND closedReason = 'no_active_main')
    ),
    PRIMARY KEY (incidentId, ordinal)
  );

  CREATE TABLE IF NOT EXISTS harness_health_class_promotions (
    id TEXT PRIMARY KEY,
    descriptionDigest TEXT NOT NULL UNIQUE,
    firstIncidentId TEXT NOT NULL REFERENCES harness_health_incidents(id),
    secondIncidentId TEXT NOT NULL REFERENCES harness_health_incidents(id),
    createdPrincipal TEXT NOT NULL CHECK(createdPrincipal = 'process:tightbeam'),
    state TEXT NOT NULL CHECK(state IN ('open','closed')),
    namedClass TEXT,
    specRef TEXT,
    specSha256 TEXT,
    reviewArtifactId TEXT,
    reviewAttestId TEXT REFERENCES attests(id),
    reviewedClean INTEGER CHECK(reviewedClean IS NULL OR reviewedClean IN (0,1)),
    closedBy TEXT,
    createdAt INTEGER NOT NULL,
    closedAt INTEGER,
    CHECK(
      (state = 'open' AND namedClass IS NULL AND specRef IS NULL AND specSha256 IS NULL AND
       reviewArtifactId IS NULL AND reviewAttestId IS NULL AND reviewedClean IS NULL AND
       closedBy IS NULL AND closedAt IS NULL)
      OR
      (state = 'closed' AND namedClass IS NOT NULL AND specRef IS NOT NULL AND
       specSha256 IS NOT NULL AND reviewArtifactId IS NOT NULL AND reviewAttestId IS NOT NULL AND
       reviewedClean = 1 AND closedBy IS NOT NULL AND closedAt IS NOT NULL)
    )
  );

  CREATE TABLE IF NOT EXISTS harness_health_other_review_events (
    id TEXT PRIMARY KEY,
    incidentId TEXT NOT NULL REFERENCES harness_health_incidents(id),
    eventKind TEXT NOT NULL,
    actor TEXT NOT NULL,
    payload TEXT NOT NULL,
    createdAt INTEGER NOT NULL
  );

  CREATE UNIQUE INDEX IF NOT EXISTS harness_health_other_route_target_unique
    ON harness_health_other_routes (incidentId, targetKind, targetRef)
    WHERE state != 'skipped';

  CREATE TRIGGER IF NOT EXISTS harness_health_other_route_identity_immutable
  BEFORE UPDATE OF incidentId,ordinal,recipient,targetKind,targetRef,relation,createdAt
  ON harness_health_other_routes
  BEGIN
    SELECT RAISE(ABORT, 'harness health route identity is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_other_route_terminal_once
  BEFORE UPDATE OF state,closedReason,noticeWakeId,turnSeq,resolvedAt,settledAt
  ON harness_health_other_routes
  WHEN OLD.state IN ('skipped','delivered','non_delivered','alerted') AND
       (NEW.state != OLD.state OR NEW.closedReason IS NOT OLD.closedReason OR
        NEW.noticeWakeId IS NOT OLD.noticeWakeId OR NEW.turnSeq IS NOT OLD.turnSeq OR
        NEW.resolvedAt IS NOT OLD.resolvedAt OR NEW.settledAt IS NOT OLD.settledAt)
  BEGIN
    SELECT RAISE(ABORT, 'harness health route is terminal and immutable');
  END;
  CREATE TRIGGER IF NOT EXISTS harness_health_other_route_pending_terminal
  BEFORE UPDATE OF state ON harness_health_other_routes
  WHEN OLD.state = 'pending' AND NEW.state != 'pending' AND (
    NEW.state NOT IN ('delivered','non_delivered','alerted') OR
    (NEW.state = 'delivered' AND
      (NEW.closedReason IS NOT NULL OR NEW.resolvedAt IS NULL OR NEW.settledAt IS NULL)) OR
    (NEW.state = 'non_delivered' AND
      (NEW.closedReason NOT IN ('failed','failed_unknown','canceled','target_retired') OR
       NEW.resolvedAt IS NULL OR NEW.settledAt IS NULL)) OR
    (NEW.state = 'alerted' AND
      (NEW.closedReason IS NOT 'no_active_main' OR NEW.settledAt IS NULL))
  )
  BEGIN
    SELECT RAISE(ABORT, 'harness health route transition is invalid');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_other_route_no_delete
  BEFORE DELETE ON harness_health_other_routes
  BEGIN
    SELECT RAISE(ABORT, 'harness health route rows are immutable');
  END;


  CREATE TRIGGER IF NOT EXISTS harness_health_other_review_event_append_only_update
  BEFORE UPDATE ON harness_health_other_review_events
  BEGIN
    SELECT RAISE(ABORT, 'harness health review events are append-only');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_other_review_event_append_only_delete
  BEFORE DELETE ON harness_health_other_review_events
  BEGIN
    SELECT RAISE(ABORT, 'harness health review events are append-only');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_class_promotion_close_once
  BEFORE UPDATE OF state,namedClass,specRef,specSha256,reviewArtifactId,reviewAttestId,
                   reviewedClean,closedBy,closedAt
  ON harness_health_class_promotions
  WHEN OLD.state = 'closed' OR (OLD.state = 'open' AND NEW.state != 'closed')
  BEGIN
    SELECT RAISE(ABORT, 'harness health promotion closure is one-way');
  END;

  CREATE TABLE IF NOT EXISTS harness_health_prod_suppressions (
    consumerKind TEXT NOT NULL,
    candidateId TEXT NOT NULL,
    harness TEXT NOT NULL,
    host TEXT NOT NULL,
    incidentIds TEXT NOT NULL,
    createdAt INTEGER NOT NULL,
    PRIMARY KEY (consumerKind, candidateId, harness, host)
  );

  CREATE TABLE IF NOT EXISTS harness_health_schema_stamp (
    shape TEXT PRIMARY KEY,
    predecessorStamp TEXT NOT NULL,
    predecessorObjectSetSha256 TEXT NOT NULL,
    appliedAt INTEGER NOT NULL
  );

  CREATE TRIGGER IF NOT EXISTS harness_health_observation_assignment_holder
  BEFORE INSERT ON harness_health_observations
  WHEN NEW.assignmentId IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM assignments
    WHERE id = NEW.assignmentId AND holderKey = NEW.sessionKey
  )
  BEGIN
    SELECT RAISE(ABORT, 'harness health assignment must belong to its affected session');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_observation_identity_immutable
  BEFORE UPDATE OF id,correlationId,harness,host,failureClass,evidenceKind,sessionKey,
                   assignmentId,observedAt,cause,principal
  ON harness_health_observations
  BEGIN
    SELECT RAISE(ABORT, 'harness health observation identity is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_observation_evidence_immutable
  BEFORE UPDATE OF description,descriptionDigest,observedState,evidenceMode,
                   exactObservedError,exactProbe,outputDigest,recoveryCondition,
                   recoveryConditionDigest,recoverySatisfied,notKnownClassReason,
                   validUntil,worldStatus,redactionConfirmed
  ON harness_health_observations
  BEGIN
    SELECT RAISE(ABORT, 'harness health evidence is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_observation_attachment_once
  BEFORE UPDATE OF incidentId ON harness_health_observations
  WHEN OLD.incidentId IS NOT NULL OR NEW.incidentId IS NULL
  BEGIN
    SELECT RAISE(ABORT, 'harness health observation attachment is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_observation_no_delete
  BEFORE DELETE ON harness_health_observations
  BEGIN
    SELECT RAISE(ABORT, 'harness health observation history is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_incident_identity_immutable
  BEFORE UPDATE OF id,harness,host,failureClass,openedAt,openObservationId,openedFactId,
                   descriptionDigest,expiresAt
  ON harness_health_incidents
  BEGIN
    SELECT RAISE(ABORT, 'harness health incident identity is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_incident_resolution_once
  BEFORE UPDATE OF state,resolvedAt,resolutionObservationId,resolvedFactId
  ON harness_health_incidents
  WHEN NOT (
    (OLD.state = 'open' AND OLD.resolvedAt IS NULL AND
     OLD.resolutionObservationId IS NULL AND OLD.resolvedFactId IS NULL AND
     NEW.state = 'resolved' AND NEW.resolvedAt IS NOT NULL AND
       NEW.resolutionObservationId IS NOT NULL AND
       (NEW.resolvedFactId IS NOT NULL OR
        (OLD.failureClass = 'other' AND NOT EXISTS (
          SELECT 1 FROM harness_health_incidents remaining
          WHERE remaining.id != OLD.id AND remaining.harness = OLD.harness AND
                remaining.host = OLD.host AND remaining.failureClass = 'other' AND
                remaining.state = 'open'
        ))) AND
     EXISTS (
       SELECT 1 FROM harness_health_observations
       WHERE id = NEW.resolutionObservationId AND incidentId = OLD.id AND
             harness = OLD.harness AND host = OLD.host AND
             failureClass = OLD.failureClass AND evidenceKind = 'normal-turn-success'
     ))
    OR
    (OLD.state = 'open' AND NEW.state = 'expired' AND NEW.expiredAt IS NOT NULL AND
     (NEW.expiryFactId IS NOT NULL OR
      (OLD.failureClass = 'other' AND NOT EXISTS (
        SELECT 1 FROM harness_health_incidents remaining
        WHERE remaining.id != OLD.id AND remaining.harness = OLD.harness AND
              remaining.host = OLD.host AND remaining.failureClass = 'other' AND
              remaining.state = 'open'
      ))))
  )
  BEGIN
    SELECT RAISE(ABORT, 'harness health incident may resolve exactly once');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_incident_no_delete
  BEFORE DELETE ON harness_health_incidents
  BEGIN
    SELECT RAISE(ABORT, 'harness health incident history is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_member_immutable_update
  BEFORE UPDATE ON harness_health_members
  BEGIN
    SELECT RAISE(ABORT, 'harness health membership history is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_member_immutable_delete
  BEFORE DELETE ON harness_health_members
  BEGIN
    SELECT RAISE(ABORT, 'harness health membership history is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_assignment_holder
  BEFORE INSERT ON harness_health_assignments
  WHEN NOT EXISTS (
    SELECT 1 FROM assignments
    WHERE id = NEW.assignmentId AND holderKey = NEW.sessionKey
  )
  BEGIN
    SELECT RAISE(ABORT, 'harness health assignment must belong to its affected member');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_assignment_immutable_update
  BEFORE UPDATE ON harness_health_assignments
  BEGIN
    SELECT RAISE(ABORT, 'harness health assignment history is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS harness_health_assignment_immutable_delete
  BEFORE DELETE ON harness_health_assignments
  BEGIN
    SELECT RAISE(ABORT, 'harness health assignment history is immutable');
  END;
  """

  @spec ensure_schema(DB.server()) :: :ok | {:error, term()}
  def ensure_schema(db \\ DB) do
    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, [[@harness_health_predecessor_stamp]]} ->
        ensure_current_schema(db)

      {:ok, [[@harness_health_schema_stamp]]} ->
        ensure_current_schema(db)

      {:ok, [[_intermediate_stamp]]} ->
        # Schema.ensure_all calls module bootstraps before the reviewed
        # execution-time predecessor exists. Preserve any old HarnessHealth
        # objects byte-for-byte and let the final pass perform the migration.
        :ok

      _ ->
        ensure_current_schema(db)
    end
  end

  defp ensure_current_schema(db) do
    case DB.query(
           db,
           "SELECT shape,predecessorStamp,predecessorObjectSetSha256 FROM harness_health_schema_stamp"
         ) do
      {:ok, [[@harness_health_schema_stamp, _predecessor, _object_set]]} ->
        validate_target_schema!(db)
        :ok

      {:ok, rows} when rows != [] ->
        raise_schema_conflict!("unknown target stamp #{inspect(rows)}")

      {:ok, []} ->
        migrate_predecessor!(db)

      {:error, _missing_stamp_table} ->
        case DB.query(
               db,
               "SELECT name FROM sqlite_schema WHERE name GLOB 'harness_health_*' ORDER BY name"
             ) do
          {:ok, []} ->
            create_fresh_schema!(db)

          {:ok, _objects} ->
            migrate_predecessor!(db)

          {:error, error} ->
            raise_schema_conflict!("cannot inspect predecessor objects: #{inspect(error)}")
        end
    end
  end

  defp create_fresh_schema!(db) do
    case DB.transaction(db, fn txn ->
           :ok = Txn.exec(txn, @ddl)

           Txn.q(
             txn,
             "INSERT INTO harness_health_schema_stamp (shape,predecessorStamp,predecessorObjectSetSha256,appliedAt) VALUES (?1,'fresh',?2,?3)",
             [
               @harness_health_schema_stamp,
               @target_object_set_sha256,
               System.system_time(:millisecond)
             ]
           )

           :ok
         end) do
      {:ok, :ok} ->
        validate_target_schema!(db)
        :ok

      {:error, error} ->
        raise_schema_conflict!("fresh schema creation failed: #{Exception.message(error)}")
    end
  end

  defp migrate_predecessor!(db) do
    {:ok, [[predecessor_stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    unless predecessor_stamp == @harness_health_predecessor_stamp do
      raise_schema_conflict!("unknown predecessor stamp #{inspect(predecessor_stamp)}")
    end

    :ok = DB.execute(db, "PRAGMA foreign_keys=OFF")
    :ok = DB.execute(db, "PRAGMA legacy_alter_table=ON")

    try do
      case DB.transaction(db, fn txn -> copy_predecessor_in_txn(txn, predecessor_stamp) end) do
        {:ok, :ok} ->
          validate_target_schema!(db)
          :ok

        {:error, error} ->
          raise_schema_conflict!(
            "copy migration failed and was rolled back: #{Exception.message(error)}"
          )
      end
    after
      :ok = DB.execute(db, "PRAGMA legacy_alter_table=OFF")
      :ok = DB.execute(db, "PRAGMA foreign_keys=ON")
    end
  end

  defp copy_predecessor_in_txn(txn, predecessor_stamp) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(
        txn,
        ~w(harness_health_observations harness_health_incidents harness_health_members harness_health_assignments)
      )

    layout = validate_predecessor_objects!(txn)

    predecessor_counts =
      for table <-
            ~w(harness_health_observations harness_health_incidents harness_health_members harness_health_assignments),
          into: %{} do
        [[count]] = Txn.q(txn, "SELECT COUNT(*) FROM #{table}")
        {table, count}
      end

    for name <- [
          "harness_health_observation_assignment_holder",
          "harness_health_observation_identity_immutable",
          "harness_health_observation_attachment_once",
          "harness_health_observation_no_delete",
          "harness_health_incident_identity_immutable",
          "harness_health_incident_resolution_once",
          "harness_health_incident_no_delete",
          "harness_health_member_immutable_update",
          "harness_health_member_immutable_delete",
          "harness_health_assignment_holder",
          "harness_health_assignment_immutable_update",
          "harness_health_assignment_immutable_delete"
        ],
        do: :ok = Txn.exec(txn, "DROP TRIGGER IF EXISTS #{name}")

    for name <- [
          "harness_health_observation_window",
          "harness_health_observation_incident",
          "harness_health_one_open_class",
          "harness_health_incident_history",
          "harness_health_member_session",
          "harness_health_assignment_session"
        ],
        do: :ok = Txn.exec(txn, "DROP INDEX IF EXISTS #{name}")

    for {table, legacy} <- [
          {"harness_health_observations", "harness_health_observations__pre_other"},
          {"harness_health_incidents", "harness_health_incidents__pre_other"},
          {"harness_health_members", "harness_health_members__pre_other"},
          {"harness_health_assignments", "harness_health_assignments__pre_other"}
        ],
        do: :ok = Txn.exec(txn, "ALTER TABLE #{table} RENAME TO #{legacy}")

    :ok = Txn.exec(txn, @ddl)

    Txn.q(
      txn,
      """
      INSERT INTO harness_health_observations
        (id,correlationId,harness,host,failureClass,evidenceKind,sessionKey,assignmentId,
         observedAt,cause,principal,incidentId)
      SELECT id,correlationId,harness,host,failureClass,evidenceKind,sessionKey,assignmentId,
             observedAt,cause,principal,incidentId
      FROM harness_health_observations__pre_other
      """
    )

    Txn.q(
      txn,
      """
      INSERT INTO harness_health_incidents
        (id,harness,host,failureClass,state,openedAt,openObservationId,openedFactId,
         resolvedAt,resolutionObservationId,resolvedFactId)
      SELECT id,harness,host,failureClass,state,openedAt,openObservationId,openedFactId,
             resolvedAt,resolutionObservationId,resolvedFactId
      FROM harness_health_incidents__pre_other
      """
    )

    Txn.q(
      txn,
      "INSERT INTO harness_health_members (incidentId,sessionKey) SELECT incidentId,sessionKey FROM harness_health_members__pre_other"
    )

    Txn.q(
      txn,
      "INSERT INTO harness_health_assignments (incidentId,assignmentId,sessionKey) SELECT incidentId,assignmentId,sessionKey FROM harness_health_assignments__pre_other"
    )

    copied_counts =
      for table <-
            ~w(harness_health_observations harness_health_incidents harness_health_members harness_health_assignments),
          into: %{} do
        [[count]] = Txn.q(txn, "SELECT COUNT(*) FROM #{table}")
        {table, count}
      end

    unless predecessor_counts == copied_counts,
      do:
        raise_schema_conflict!(
          "copy migration row-count proof failed: before=#{inspect(predecessor_counts)} after=#{inspect(copied_counts)}"
        )

    unless Tightbeam.Schema.migration_foreign_keys_in_txn(
             txn,
             ~w(harness_health_observations harness_health_incidents harness_health_members harness_health_assignments)
           ) -- previous_fk_violations == [],
           do: raise(ArgumentError, "harness health copy migration left invalid foreign keys")

    EventLog.lifecycle_in_txn(
      txn,
      "harness_health_schema_migrated",
      @harness_health_schema_stamp,
      JSON.encode!(%{
        predecessorStamp: predecessor_stamp,
        predecessorObjectSetSha256:
          case layout do
            :six_class -> @legacy_object_set_sha256
            :two_class -> @legacy_two_class_object_set_sha256
          end,
        rowCounts: predecessor_counts,
        foreignKeyCheck: "ok"
      })
    )

    for table <- [
          "harness_health_observations__pre_other",
          "harness_health_incidents__pre_other",
          "harness_health_members__pre_other",
          "harness_health_assignments__pre_other"
        ],
        do: :ok = Txn.exec(txn, "DROP TABLE #{table}")

    digest =
      case layout do
        :six_class -> @legacy_object_set_sha256
        :two_class -> @legacy_two_class_object_set_sha256
      end

    Txn.q(
      txn,
      "INSERT INTO harness_health_schema_stamp (shape,predecessorStamp,predecessorObjectSetSha256,appliedAt) VALUES (?1,?2,?3,?4)",
      [
        @harness_health_schema_stamp,
        predecessor_stamp,
        digest,
        System.system_time(:millisecond)
      ]
    )

    :ok
  end

  defp validate_predecessor_objects!(txn) do
    expected = MapSet.new(~w(
        harness_health_observations harness_health_observation_window
        harness_health_observation_incident harness_health_incidents
        harness_health_one_open_class harness_health_incident_history
        harness_health_members harness_health_member_session
        harness_health_assignments harness_health_assignment_session
        harness_health_observation_assignment_holder
        harness_health_observation_identity_immutable
        harness_health_observation_attachment_once harness_health_observation_no_delete
        harness_health_incident_identity_immutable
        harness_health_incident_resolution_once harness_health_incident_no_delete
        harness_health_member_immutable_update harness_health_member_immutable_delete
        harness_health_assignment_holder harness_health_assignment_immutable_update
        harness_health_assignment_immutable_delete
      ))

    actual =
      Txn.q(
        txn,
        "SELECT name FROM sqlite_schema WHERE name GLOB 'harness_health_*' ORDER BY name"
      )
      |> List.flatten()
      |> MapSet.new()

    unless actual == expected,
      do: raise_schema_conflict!("predecessor object set is not exact: #{inspect(actual)}")

    object_set_sha256 =
      Txn.q(
        txn,
        "SELECT type,name,COALESCE(sql,'') FROM sqlite_schema WHERE name GLOB 'harness_health_*' ORDER BY type,name"
      )
      |> Enum.map(fn [type, name, sql] -> Enum.join([type, name, sql], "|") end)
      |> Enum.join("\n")
      |> Kernel.<>("\n")
      |> sha256()

    layout =
      cond do
        object_set_sha256 == @legacy_object_set_sha256 -> :six_class
        object_set_sha256 == @legacy_two_class_object_set_sha256 -> :two_class
        true -> raise_schema_conflict!("predecessor object set digest is not exact")
      end

    observation_columns =
      Txn.q(txn, "PRAGMA table_info(harness_health_observations)")
      |> Enum.map(&Enum.at(&1, 1))

    incident_columns =
      Txn.q(txn, "PRAGMA table_info(harness_health_incidents)")
      |> Enum.map(&Enum.at(&1, 1))

    unless observation_columns ==
             ~w(id correlationId harness host failureClass evidenceKind sessionKey assignmentId observedAt cause principal incidentId) and
             incident_columns ==
               ~w(id harness host failureClass state openedAt openObservationId openedFactId resolvedAt resolutionObservationId resolvedFactId),
           do: raise_schema_conflict!("predecessor table columns are not exact")

    [[incident_sql]] =
      Txn.q(txn, "SELECT sql FROM sqlite_schema WHERE name='harness_health_incidents'")

    cond do
      layout == :six_class and String.contains?(incident_sql, "'adapter_unavailable'") ->
        layout

      layout == :two_class and String.contains?(incident_sql, "'auth-dead'") and
          String.contains?(incident_sql, "'rate-limit-dead'") ->
        layout

      true ->
        raise_schema_conflict!("predecessor class shape is not an admitted exact layout")
    end
  end

  defp validate_target_schema!(db) do
    {:ok, object_rows} =
      DB.query(
        db,
        "SELECT type,name,COALESCE(sql,'') FROM sqlite_schema WHERE name GLOB 'harness_health_*' ORDER BY type,name"
      )

    actual_objects = object_rows |> Enum.map(&Enum.at(&1, 1)) |> Enum.sort()

    unless actual_objects == Enum.sort(@target_object_names),
      do: raise_schema_conflict!("target object set is not exact")

    actual_digest = object_set_digest(object_rows)

    unless actual_digest == @target_object_set_sha256,
      do: raise_schema_conflict!("target object-set digest is not exact: #{actual_digest}")

    with {:ok, [[@harness_health_schema_stamp, predecessor, digest]]} <-
           DB.query(
             db,
             "SELECT shape,predecessorStamp,predecessorObjectSetSha256 FROM harness_health_schema_stamp"
           ),
         {:ok, observations} <- DB.query(db, "PRAGMA table_info(harness_health_observations)"),
         {:ok, incidents} <- DB.query(db, "PRAGMA table_info(harness_health_incidents)"),
         true <-
           Enum.map(observations, &Enum.at(&1, 1)) ==
             ~w(id correlationId harness host failureClass evidenceKind sessionKey assignmentId observedAt cause principal incidentId description descriptionDigest observedState evidenceMode exactObservedError exactProbe outputDigest recoveryCondition recoveryConditionDigest recoverySatisfied notKnownClassReason validUntil worldStatus redactionConfirmed),
         true <-
           Enum.map(incidents, &Enum.at(&1, 1)) ==
             ~w(id harness host failureClass state openedAt openObservationId openedFactId resolvedAt resolutionObservationId resolvedFactId descriptionDigest expiresAt expiredAt expiryFactId),
         true <-
           (predecessor == "fresh" and digest == @target_object_set_sha256) or
             (is_binary(digest) and byte_size(digest) == 64 and
                digest in [@legacy_object_set_sha256, @legacy_two_class_object_set_sha256]) do
      :ok
    else
      _ -> raise_schema_conflict!("target stamp or object set is incomplete")
    end
  end

  defp object_set_digest(rows) do
    data =
      rows
      |> Enum.map(fn [type, name, sql] -> Enum.join([type, name, sql], "|") end)
      |> Enum.join("\n")

    sha256(data <> "\n")
  end

  defp raise_schema_conflict!(message),
    do: raise(ArgumentError, "harness_health_other_schema_conflict: #{message}")

  @doc "The inference window for distinct terminal failures."
  @spec evidence_window_ms() :: pos_integer()
  def evidence_window_ms, do: @evidence_window_ms

  @doc "Whether either incident class currently stands for one shared harness."
  @spec unavailable?(DB.server(), String.t(), String.t()) :: boolean()
  def unavailable?(db \\ DB, harness, host),
    do: ConditionFacts.harness_unavailable?(db, harness, host)

  @doc "Classify a terminal turn reason without collapsing auth and rate limiting."
  @spec classify_turn_failure(term()) :: String.t() | nil
  def classify_turn_failure(%{
        "data" => %{"codexErrorInfo" => "usageLimitExceeded"}
      }),
      do: "rate-limit-dead"

  def classify_turn_failure(%{"data" => %{"errorKind" => "rate_limit"}}),
    do: "rate-limit-dead"

  def classify_turn_failure(:task_crash), do: "task_crash"
  def classify_turn_failure({:task_crash, _}), do: "task_crash"
  def classify_turn_failure(:interrupted_outcome_unknown), do: "interrupted-outcome-unknown"

  def classify_turn_failure({:interrupted_outcome_unknown, _}),
    do: "interrupted-outcome-unknown"

  def classify_turn_failure(%{code: code})
      when code in ["adapter_unavailable", "model_unavailable"],
      do: code

  def classify_turn_failure(%{"code" => code})
      when code in ["adapter_unavailable", "model_unavailable"],
      do: code

  def classify_turn_failure(reason) do
    evidence = reason |> evidence_text() |> String.downcase()

    cond do
      contains_any?(evidence, [
        "interrupted: outcome unknown",
        "interrupted-outcome-unknown",
        "outcome unknown"
      ]) ->
        "interrupted-outcome-unknown"

      contains_any?(evidence, ["task_crash", "turn task crash", "turn-task-crash"]) ->
        "task_crash"

      contains_any?(evidence, [
        "model_unavailable",
        "model unavailable",
        "model is not available",
        "unknown model",
        "unsupported model"
      ]) ->
        "model_unavailable"

      contains_any?(evidence, [
        "adapter_unavailable",
        "adapter unavailable",
        "adapter for ",
        "coordinator_unavailable",
        "adapter boot",
        "adapter died",
        "adapter is degraded",
        "noproc"
      ]) ->
        "adapter_unavailable"

      contains_any?(evidence, [
        "rate limit",
        "rate_limit",
        "ratelimit",
        "too many requests",
        "quota exceeded",
        "usage limit",
        "weekly limit",
        "http 429",
        "status 429",
        "\"status\":429",
        "\"status_code\":429",
        "\"statuscode\":429",
        "status_code\" => 429",
        "statuscode\" => 429"
      ]) ->
        "rate-limit-dead"

      contains_any?(evidence, [
        "auth expired",
        "authentication expired",
        "authentication failed",
        "authentication required",
        "invalid token",
        "expired token",
        "token expired",
        "token revoked",
        "unauthorized",
        "unauthenticated",
        "http 401",
        "status 401",
        "\"status\":401",
        "\"status_code\":401",
        "\"statuscode\":401",
        "status_code\" => 401",
        "statuscode\" => 401"
      ]) ->
        "auth-dead"

      true ->
        nil
    end
  end

  # Codex's typed provider error makes this single rate-limit observation authoritative.
  defp authoritative_provider_turn_failure?(%{harness: harness}, %{
         "data" => %{"codexErrorInfo" => "usageLimitExceeded"}
       }),
       do: Tightbeam.Harness.parse!(to_string(harness)) == Tightbeam.Harness.Codex

  defp authoritative_provider_turn_failure?(_session, _reason), do: false

  # Health classification retains legacy text fallback for incident diagnosis.
  # A replay uses the typed class only when it matches that diagnosis; otherwise
  # the terminal failure takes the bounded unclassified-recovery path. Assistant
  # output never reaches this function.
  defp typed_redelivery_failure_class(:task_crash), do: "task_crash"
  defp typed_redelivery_failure_class({:task_crash, _}), do: "task_crash"

  defp typed_redelivery_failure_class(:interrupted_outcome_unknown),
    do: "interrupted-outcome-unknown"

  defp typed_redelivery_failure_class({:interrupted_outcome_unknown, _}),
    do: "interrupted-outcome-unknown"

  defp typed_redelivery_failure_class({:adapter_unavailable, _}), do: "adapter_unavailable"
  defp typed_redelivery_failure_class(:adapter_unavailable), do: "adapter_unavailable"
  defp typed_redelivery_failure_class(:model_unavailable), do: "model_unavailable"

  defp typed_redelivery_failure_class(%{code: code} = reason)
       when code in ["adapter_unavailable", "model_unavailable"],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{"code" => code} = reason)
       when code in ["adapter_unavailable", "model_unavailable"],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{"status" => status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{status: status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{"status_code" => status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{status_code: status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{"statusCode" => status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{statusCode: status} = reason)
       when status in [401, 429],
       do: classify_turn_failure(reason)

  defp typed_redelivery_failure_class(%{"data" => %{"codexErrorInfo" => "usageLimitExceeded"}}),
    do: "rate-limit-dead"

  defp typed_redelivery_failure_class(%{"data" => %{"errorKind" => "rate_limit"}}),
    do: "rate-limit-dead"

  defp typed_redelivery_failure_class(%{"message" => message, "data" => data} = reason)
       when is_binary(message) and is_map(data) do
    case classify_turn_failure(reason) do
      # This class is admitted only from the protocol's typed carrier above.
      # Text inside a generic error map is not enough to authorize a replay.
      "interrupted-outcome-unknown" -> nil
      failure_class when failure_class in @redeliverable_failure_classes -> failure_class
      _ -> nil
    end
  end

  defp typed_redelivery_failure_class(_reason), do: nil

  def typed_account_auth_rejection?({:http_status, 401}), do: true

  def typed_account_auth_rejection?({:session_prepare_failed, reason, _session, _cleanup}),
    do: typed_account_auth_rejection?(ErrorDiagnostic.classified(reason))

  def typed_account_auth_rejection?(reason) when is_map(reason) do
    Enum.any?(
      [:status, :status_code, :statusCode, "status", "status_code", "statusCode"],
      fn key ->
        Map.get(reason, key) == 401
      end
    )
  end

  def typed_account_auth_rejection?(_reason), do: false

  @doc "Record classified turn-failure evidence inside the turn's terminal transaction."
  @spec observe_turn_failure_in_txn(Txn.t(), map(), map(), term(), term()) ::
          nil | (-> :ok)
  def observe_turn_failure_in_txn(%Txn{} = txn, session, turn, failed_stage, reason, opts \\ []) do
    diagnostic = ErrorDiagnostic.of(reason)
    reason = ErrorDiagnostic.classified(reason)
    failure_class = classify_turn_failure(reason)
    typed_auth? = typed_account_auth_rejection?(reason)

    account_auth? =
      Keyword.get(opts, :provider_accounts_enabled, false) and is_binary(turn[:account_id]) and
        (typed_auth? or failure_class == "auth-dead") and
        Tightbeam.AccountSelection.subscription_in_txn?(txn, turn.account_id)

    cond do
      account_auth? and typed_auth? and failed_stage in [:checkout, :session] and
          Keyword.get(opts, :confirmed_account_auth, false) ->
        observe_confirmed_account_auth_in_txn(txn, session, turn)

      account_auth? ->
        nil

      true ->
        pre_request_refusal? =
          pre_request_model_selection_refusal?(failed_stage, reason, diagnostic)

        observe_unconfirmed_turn_failure_in_txn(
          txn,
          session,
          turn,
          failed_stage,
          reason,
          failure_class,
          pre_request_refusal?,
          opts
        )
    end
  end

  defp observe_unconfirmed_turn_failure_in_txn(
         txn,
         session,
         turn,
         failed_stage,
         reason,
         failure_class,
         pre_request_refusal?,
         opts
       ) do
    pi_typed_failure? = pi_typed_turn_failure?(session, reason)
    observed_at = System.system_time(:millisecond)

    case failure_class do
      nil ->
        # The terminal failure path has no assistant output. Preserve a
        # message-bearing unclassified failure so the next successful turn on
        # this harness and host can act as the bounded recovery signal.
        unless pre_request_refusal? or pi_typed_failure? do
          Wakes.record_health_redelivery_source_in_txn(txn, turn.seq, "unclassified")
        end

        nil

      failure_class ->
        # A notification may name a child's assignment as its cause. Only
        # the executing session's own assignment is health attribution.
        assignment_id =
          case Txn.q(
                 txn,
                 """
                 SELECT a.id FROM turns t LEFT JOIN assignments a
                   ON a.id=t.assignmentId AND a.holderKey=t.sessionKey
                 WHERE t.seq=?1
                 """,
                 [turn.seq]
               ) do
            [[assignment_id]] -> assignment_id
            [] -> nil
          end

        evidence_kind =
          if authoritative_provider_turn_failure?(session, reason),
            do: "authoritative-provider",
            else: "terminal-failure"

        observation = %{
          correlation_id: "harness-turn:#{turn.seq}:#{failure_class}",
          harness: to_string(session.harness),
          host: session.host,
          failure_class: failure_class,
          evidence_kind: evidence_kind,
          session_key: turn.session_key,
          assignment_id: assignment_id,
          observed_at: observed_at,
          cause: "stage=#{failed_stage} reason=#{evidence_text(reason)}",
          principal: turn.origin || "process:tightbeam"
        }

        decision =
          case harness_scope_in_txn(txn, session, turn, observation, reason) do
            :harness -> account_exhaustion_decision(txn, session, turn, reason, observation, opts)
            :model -> :model_scoped
          end

        result =
          case decision do
            :model_scoped ->
              {:model_scoped, nil}

            :legacy ->
              observe_in_txn(txn, observation)

            :all_exhausted ->
              result =
                observe_in_txn(txn, %{observation | evidence_kind: "authoritative-provider"})

              HarnessProcess.begin_route_park_in_txn(
                txn,
                adapter_key(observation.harness, session.host)
              )

              result

            effect ->
              {:account_switch, effect}
          end

        unless pre_request_refusal? or pi_typed_failure? do
          redelivery_failure_class =
            case typed_redelivery_failure_class(reason) do
              ^failure_class -> failure_class
              _ -> "unclassified"
            end

          Wakes.record_health_redelivery_source_in_txn(
            txn,
            turn.seq,
            redelivery_failure_class
          )

          if decision in [:switched, :late_failure, :no_replay, :all_exhausted] do
            Wakes.rearm_account_redelivery_in_txn(txn, turn.seq, redelivery_failure_class)
          end

          if decision in [:switched, :late_failure] do
            Wakes.redeliver_account_switch_in_txn(txn, turn.seq)
          end
        end

        if decision in [:switched, :late_failure, :no_replay, :all_exhausted] do
          Tightbeam.RateLimitReset.schedule_account_in_txn(
            txn,
            session,
            turn.account_id,
            turn.seq
          )
        else
          Tightbeam.RateLimitReset.schedule_in_txn(txn, session, result, reason, observed_at)
        end

        after_harness_health_commit(result)
    end
  end

  @doc """
  Whether a turn failure on this session is a typed Pi failure from the
  Tightbeam pi-acp patch. Only a Pi session's failure qualifies; the same error
  kind from any other harness keeps the normal replay paths.

  Pi retries a failed provider request itself before reporting these kinds, and
  the turn may have run tools before failing. Replaying the prompt would add
  attempts Pi already spent, so these failures keep their incident and fact
  evidence but are never redelivered or retried as a wake.
  """
  @spec pi_typed_turn_failure?(map(), term()) :: boolean()
  def pi_typed_turn_failure?(%{harness: harness}, %{"data" => %{"errorKind" => kind}}),
    do:
      to_string(harness) == "pi" and kind in ~w(pi_retry_exhausted pi_turn_failed) and
        Tightbeam.Harness.Pi.typed_turn_failures_enabled?()

  def pi_typed_turn_failure?(_session, _reason), do: false

  defp observe_confirmed_account_auth_in_txn(
         txn,
         session,
         %{account_id: account_id, account_signed_in_at: signed_in_at} = turn
       ) do
    failed_before_dispatch? =
      Txn.q(
        txn,
        """
        SELECT 1 FROM turns WHERE seq=?1 AND accountId=?2 AND status='failed'
          AND NOT EXISTS (
            SELECT 1 FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='prompt_dispatched'
          )
        """,
        [turn.seq, account_id]
      ) == [[1]]

    if failed_before_dispatch? do
      {_decision, publication} = account_login_unusable_in_txn(txn, account_id, signed_in_at)

      if fact =
           Tightbeam.ProviderAccounts.confirmed_login_failure_in_txn(
             txn,
             account_id,
             signed_in_at
           ) do
        retain_confirmed_auth_source_in_txn(txn, session, turn, fact)
      end

      publication
    end
  end

  defp observe_confirmed_account_auth_in_txn(_txn, _session, _turn), do: nil

  defp retain_confirmed_auth_source_in_txn(txn, session, turn, fact) do
    harness = to_string(session.harness)
    host = session.host
    now = System.system_time(:millisecond)

    # Quota and login failures use the same redelivery pass and claim.
    Txn.q(
      txn,
      "INSERT OR IGNORE INTO account_turn_limit_attempts (failedTurnSeq,standingId) VALUES (?1,?2)",
      [turn.seq, fact]
    )

    cond do
      Tightbeam.AccountSelection.usable_successor_serving_in_txn?(
        txn,
        harness,
        host,
        turn.account_id,
        now
      ) ->
        record_confirmed_auth_source_in_txn(txn, turn.seq)
        Wakes.redeliver_account_switch_in_txn(txn, turn.seq)

      account_auth_incident?(txn, harness, host) ->
        record_confirmed_auth_source_in_txn(txn, turn.seq)

        observe_in_txn(txn, %{
          correlation_id: "harness-turn:#{turn.seq}:auth-dead",
          harness: harness,
          host: host,
          failure_class: "auth-dead",
          evidence_kind: "terminal-failure",
          session_key: turn.session_key,
          assignment_id: nil,
          observed_at: now,
          cause: "provider rejected the claimed account before inference",
          principal: turn.origin || "process:tightbeam"
        })

      true ->
        :ok
    end
  end

  defp record_confirmed_auth_source_in_txn(txn, seq) do
    Wakes.record_health_redelivery_source_in_txn(txn, seq, "auth-dead")
    Wakes.rearm_account_redelivery_in_txn(txn, seq, "auth-dead")
  end

  defp account_exhaustion_decision(
         txn,
         session,
         %{account_id: account_id} = turn,
         reason,
         %{failure_class: "rate-limit-dead"} = observation,
         opts
       )
       when is_binary(account_id) do
    if Keyword.get(opts, :provider_accounts_enabled, false) and
         authoritative_compactor_quota?(session.harness, reason) do
      Tightbeam.AccountSelection.exhausted_in_txn(
        txn,
        observation.harness,
        session.host,
        account_id,
        observation.observed_at,
        observation.evidence_kind,
        turn.seq,
        Tightbeam.RateLimitReset.from_error(reason, observation.observed_at)
      )
    else
      :legacy
    end
  end

  defp account_exhaustion_decision(_txn, _session, _turn, _reason, _observation, _opts),
    do: :legacy

  # Model observations never feed harness-wide evidence, even when several
  # separate models are limited. Account and authoritative signals still do.
  defp harness_scope_in_txn(_txn, _session, _turn, %{failure_class: class}, _reason)
       when class != "rate-limit-dead",
       do: :harness

  defp harness_scope_in_txn(_txn, _session, _turn, %{evidence_kind: "authoritative-provider"}, _),
    do: :harness

  defp harness_scope_in_txn(txn, session, turn, observation, reason) do
    model = turn_model_in_txn(txn, turn.seq)

    case ModelRateLimit.scope(evidence_text(reason), rate_limit_message(reason), model) do
      :account ->
        :harness

      {:model, model} ->
        ModelRateLimit.record_in_txn(txn, %{
          harness: observation.harness,
          host: session.host,
          model: model,
          session_key: turn.session_key,
          assignment_id: observation.assignment_id,
          turn_seq: turn.seq,
          observed_at: observation.observed_at,
          cause: observation.cause,
          principal: principal_text(observation.principal)
        })

        EventLog.lifecycle_in_txn(
          txn,
          "harness_health_model_rate_limit",
          turn.session_key,
          JSON.encode!(%{
            harness: observation.harness,
            host: session.host,
            model: model,
            turnSeq: turn.seq,
            correlationId: observation.correlation_id
          })
        )

        :model
    end
  end

  defp rate_limit_message(reason) when is_binary(reason), do: reason

  defp rate_limit_message(reason) when is_map(reason) do
    data = reason["data"] || reason[:data]

    [reason["message"] || reason[:message] | rate_limit_details(data)]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  defp rate_limit_message(_reason), do: ""

  defp rate_limit_details(data) when is_map(data),
    do: [data["message"] || data[:message], data["details"] || data[:details]]

  defp rate_limit_details(data), do: [data]

  defp turn_model_in_txn(txn, turn_seq) do
    case Txn.q(
           txn,
           """
           SELECT COALESCE(t.model,s.model) FROM turns t
           JOIN sessions s ON s.sessionKey=t.sessionKey WHERE t.seq=?1
           """,
           [turn_seq]
         ) do
      [[model]] -> model
      [] -> nil
    end
  end

  defp pre_request_model_selection_refusal?(:session, reason, diagnostic) do
    selection_reason = model_application_reason(reason)
    failure_class = classify_turn_failure(selection_reason)

    model_phase? =
      match?({:model_apply_failed, _}, reason) or match?(%{"phase" => "model"}, diagnostic)

    # Model application can fail because the adapter or provider is down.
    # Those failures still need recovery, even when the phase is model selection.
    if failure_class in [
         "auth-dead",
         "rate-limit-dead",
         "adapter_unavailable",
         "task_crash",
         "interrupted-outcome-unknown"
       ] do
      false
    else
      failure_class == "model_unavailable" or
        (model_phase? and model_selection_response?(selection_reason)) or
        model_refusal_text?(selection_reason)
    end
  end

  defp pre_request_model_selection_refusal?(_failed_stage, _reason, _diagnostic), do: false

  defp model_application_reason({:model_apply_failed, reason}),
    do: model_application_reason(reason)

  defp model_application_reason(reason), do: reason

  # Invalid params identifies a rejected model-selection request. Other codes,
  # including authentication-required (-32000), need model-specific evidence.
  defp model_selection_response?(%{"code" => -32_602}), do: true
  defp model_selection_response?(%{code: -32_602}), do: true
  defp model_selection_response?(_reason), do: false

  defp model_refusal_text?(%{"message" => message}) when is_binary(message),
    do: model_refusal_text?(message)

  defp model_refusal_text?(%{message: message}) when is_binary(message),
    do: model_refusal_text?(message)

  defp model_refusal_text?(reason) do
    evidence = reason |> evidence_text() |> String.downcase()

    contains_any?(evidence, [
      "model_unavailable",
      "model unavailable",
      "model is not available",
      "unknown model",
      "unsupported model",
      "invalid value for config option model"
    ]) or Regex.match?(~r/\bmodel(?:\s+['"][^'"]+['"])?\s+not found\b/, evidence)
  end

  @doc "Record a terminal class whose owner is the lane or boot reconciler."
  @spec observe_terminal_in_txn(Txn.t(), integer(), String.t(), String.t(), String.t()) ::
          nil | (-> :ok)
  def observe_terminal_in_txn(%Txn{} = txn, seq, failure_class, cause, principal)
      when failure_class in @failure_classes do
    columns = Txn.q(txn, "PRAGMA table_info(sessions)") |> Enum.map(&Enum.at(&1, 1))

    rows =
      if "host" in columns and "harness" in columns do
        Txn.q(
          txn,
          """
          SELECT t.sessionKey,a.id,s.harness,s.host
          FROM turns t JOIN sessions s ON s.sessionKey=t.sessionKey
          LEFT JOIN assignments a ON a.id=t.assignmentId AND a.holderKey=t.sessionKey
          WHERE t.seq=?1
          """,
          [seq]
        )
      else
        []
      end

    case rows do
      [[session_key, assignment_id, harness, host]] ->
        result =
          observe_in_txn(txn, %{
            correlation_id: "harness-turn:#{seq}:#{failure_class}",
            harness: harness,
            host: host,
            failure_class: failure_class,
            evidence_kind: "terminal-failure",
            session_key: session_key,
            assignment_id: assignment_id,
            observed_at: System.system_time(:millisecond),
            cause: cause,
            principal: principal
          })

        if failure_class in @redeliverable_failure_classes do
          Wakes.record_health_redelivery_source_in_txn(txn, seq, failure_class)
        end

        after_harness_health_commit(result)

      [] ->
        nil
    end
  end

  @doc "Resolve every open class for this shared harness inside a delivered-turn transaction."
  @spec resolve_normal_turn_in_txn(Txn.t(), map(), map()) :: :ok
  def resolve_normal_turn_in_txn(%Txn{} = txn, session, turn, opts \\ []) do
    harness = to_string(session.harness)
    now = System.system_time(:millisecond)

    account_switching? =
      Keyword.get(opts, :provider_accounts_enabled, false) and
        Tightbeam.AccountSelection.switching_enabled_in_txn?(txn, harness)

    if account_switching? do
      Tightbeam.AccountSelection.clear_from_success_in_txn(txn, turn.seq, now)
    end

    # A normal answer on a model releases that model's own rate-limit records.
    ModelRateLimit.release_in_txn(txn, harness, session.host, turn.seq)

    Txn.q(
      txn,
      """
      SELECT id,failureClass FROM harness_health_incidents
      WHERE harness=?1 AND host=?2 AND state='open'
      ORDER BY failureClass
      """,
      [harness, session.host]
    )
    |> Enum.each(fn [incident_id, failure_class] ->
      input = %{
        correlation_id: "harness-turn:#{turn.seq}:normal-success:#{failure_class}",
        harness: harness,
        host: session.host,
        failure_class: failure_class,
        session_key: turn.session_key,
        assignment_id: nil,
        observed_at: now,
        cause: "normal turn #{turn.seq} delivered",
        principal: turn.origin || "process:tightbeam"
      }

      if failure_class != @other_failure_class and
           (not account_switching? or
              Tightbeam.AccountSelection.success_can_resolve_incident_in_txn?(
                txn,
                incident_id,
                turn.seq
              )) do
        case resolve_in_txn(txn, input) do
          {:resolved, _incident} when failure_class in @redeliverable_failure_classes ->
            Wakes.redeliver_failed_intent_in_txn(txn, incident_id, failure_class, turn)

          _ ->
            :ok
        end
      end
    end)

    Wakes.redeliver_pending_health_intents_in_txn(txn, session, turn)

    :ok
  end

  @doc "Open an auth incident immediately from a provider-authoritative invalidation."
  @spec observe_provider_invalidation(DB.server(), String.t(), String.t(), term(), keyword()) ::
          {:opened | :attached | :duplicate, map()}
  def observe_provider_invalidation(db \\ DB, harness, host, event, opts \\ []) do
    observe(db, %{
      correlation_id: "provider-auth:" <> Id.uuid4(),
      harness: to_string(harness),
      host: host,
      failure_class: "auth-dead",
      evidence_kind: "authoritative-provider",
      session_key: nil,
      assignment_id: nil,
      observed_at: System.system_time(:millisecond),
      cause: evidence_text(event),
      principal: Keyword.get(opts, :principal, "process:tightbeam/provider"),
      conn_registry: Keyword.get(opts, :conn_registry, Tightbeam.ConnRegistry)
    })
  end

  def confirm_account_login_unusable(db, account_id, signed_in_at) do
    {:ok, {decision, publication}} =
      DB.transaction(db, &account_login_unusable_in_txn(&1, account_id, signed_in_at))

    if is_function(publication, 0), do: publication.()
    decision
  end

  def account_login_unusable_in_txn(txn, account_id, signed_in_at) do
    now = System.system_time(:millisecond)

    case Tightbeam.ProviderAccounts.mark_login_unusable_in_txn(txn, account_id, signed_in_at, now) do
      {:confirmed, account} ->
        harness_id = Harness.parse!(account.harness).id()
        slot_key = {harness_id, account.slot, account.host}

        :ok =
          HarnessProcess.begin_dead_account_park_in_txn(txn, slot_key, account_id, signed_in_at)

        decision = Tightbeam.AccountSelection.login_unusable_in_txn(txn, account, now)

        publication =
          if decision == :all_unusable do
            :ok =
              HarnessProcess.begin_route_park_in_txn(txn, {harness_id, "shared", account.host})

            observe_in_txn(txn, %{
              correlation_id: account.evidence,
              harness: account.harness,
              host: account.host,
              failure_class: "auth-dead",
              evidence_kind: "authoritative-provider",
              session_key: nil,
              assignment_id: nil,
              observed_at: now,
              cause: "provider rejected the serving account",
              principal: "process:tightbeam/provider"
            })
            |> after_harness_health_commit()
          end

        {decision, publication}

      :unchanged ->
        {:unchanged, nil}
    end
  end

  def resolve_account_auth_probe_in_txn(txn, harness, host, probe_token, now) do
    if account_auth_incident?(txn, harness, host) do
      correlation = "account-auth-probe:#{probe_token}"

      case do_resolve_open(txn, %{
             correlation_id: correlation,
             harness: harness,
             host: host,
             failure_class: "auth-dead",
             evidence_kind: "normal-turn-success",
             session_key: nil,
             assignment_id: nil,
             observed_at: now,
             cause: "account probe succeeded",
             principal: "process:tightbeam/harness-health-recovery",
             cycle_release: true
           }) do
        {:resolved, _incident} -> correlation
        _ -> nil
      end
    end
  end

  defp account_auth_incident?(txn, harness, host) do
    Txn.q(
      txn,
      """
      SELECT 1 FROM harness_health_incidents incident
      JOIN harness_health_observations observation ON observation.incidentId=incident.id
      JOIN account_login_failures fact ON fact.failureId=observation.correlationId
      WHERE incident.harness=?1 AND incident.host=?2
        AND incident.state='open' AND incident.failureClass='auth-dead'
      LIMIT 1
      """,
      [harness, host]
    ) != []
  end

  @doc "Record failure evidence and open or attach to its incident atomically."
  @spec observe(DB.server(), map()) :: {:pending | :opened | :attached | :duplicate, map()}
  def observe(db \\ DB, input) do
    input = normalize_failure!(input)
    result = transaction!(db, &observe_in_txn(&1, input))
    Tightbeam.HarnessHealth.RecoveryScheduler.refresh()

    case post_commit(result, Map.get(input, :conn_registry, Tightbeam.ConnRegistry)) do
      nil -> :ok
      publish -> publish.()
    end

    strip_publication(result)
  end

  @doc "The observation mutation inside a caller-owned transaction."
  @spec observe_in_txn(Txn.t(), map()) :: {:pending | :opened | :attached | :duplicate, map()}
  def observe_in_txn(%Txn{} = txn, input) do
    input = normalize_failure!(input)
    validate_session_membership!(txn, input)

    case observation_by_correlation(txn, input.correlation_id) do
      nil -> recognize_new_observation(txn, input)
      prior -> duplicate_or_refuse!(txn, prior, input, input.evidence_kind)
    end
  end

  @doc "Record a failed temporary compaction on its actual route before trying another."
  def observe_compactor_failure(
        db,
        %{
          context_id: context_id,
          harness: harness,
          host: host,
          model: model,
          reason: reason,
          observed_at: observed_at
        } = input
      ) do
    account_id = Map.get(input, :account_id)

    attempt =
      JSON.encode!(
        if account_id, do: [context_id, harness, account_id], else: [context_id, harness]
      )

    reason = reason |> ErrorDiagnostic.classified() |> compactor_failure_reason()

    case compactor_failure_class(reason) do
      nil ->
        nil

      failure_class ->
        if authoritative_compactor_quota?(harness, reason) do
          {status, record} =
            observe(db, %{
              correlation_id: "switch-compaction:" <> attempt,
              harness: harness,
              host: host,
              failure_class: failure_class,
              evidence_kind: "authoritative-provider",
              observed_at: observed_at,
              cause: "compactor #{model}: account quota exhausted",
              principal: "process:tightbeam"
            })

          %{
            status: status,
            incident_id: Map.get(record, :id),
            observation_id: Map.fetch!(record, :observationId)
          }
        else
          identity = Model.parse_ref(model)

          model_rate_limit =
            if failure_class == "rate-limit-dead" and
                 ModelRateLimit.model_named?(rate_limit_message(reason), identity) do
              ModelRateLimit.record_compactor_attempt(db, %{
                harness: harness,
                host: host,
                model: identity.family,
                model_context: identity.context,
                account_id: account_id,
                compaction_attempt_key: attempt,
                observed_at: observed_at,
                cause: "compactor: provider limit explicitly named this model",
                principal: "process:tightbeam"
              })
            end

          observation =
            CompactionObservation.record(
              db,
              attempt,
              harness,
              host,
              model,
              failure_class,
              observed_at
            )

          Map.put(observation, :model_rate_limit, model_rate_limit)
        end
    end
  end

  @doc "Recent steering evidence from a temporary compactor, independent of lane admission."
  def compactor_observation(db, harness, host, observed_at, account_id \\ nil) do
    CompactionObservation.recent(db, harness, host, observed_at - @evidence_window_ms, account_id)
  end

  defp compactor_failure_reason({stage, reason})
       when stage in [
              :session_create_failed,
              :prompt_failed,
              :session_close_failed,
              :mode_apply_failed,
              :model_apply_failed
            ],
       do: compactor_failure_reason(reason)

  defp compactor_failure_reason({:session_prepare_failed, reason, _id, _cleanup}),
    do: compactor_failure_reason(reason)

  defp compactor_failure_reason({:timeout_cleanup_failed, _}), do: :timeout

  defp compactor_failure_reason(reason), do: reason

  defp compactor_failure_class(:timeout), do: "adapter_unavailable"
  defp compactor_failure_class({:adapter_unavailable, _}), do: "adapter_unavailable"
  defp compactor_failure_class(:route_unavailable), do: "adapter_unavailable"

  defp compactor_failure_class(%{"code" => 429}), do: "rate-limit-dead"
  defp compactor_failure_class(%{code: 429}), do: "rate-limit-dead"
  defp compactor_failure_class({:http_status, 429}), do: "rate-limit-dead"
  defp compactor_failure_class(reason), do: classify_turn_failure(reason)

  defp authoritative_compactor_quota?(harness, reason) do
    authoritative_provider_turn_failure?(%{harness: harness}, reason) or
      (harness == Tightbeam.Harness.Claude.wire_name() and claude_account_quota?(reason))
  end

  # Match only the provider's model-free account messages and optional reset
  # suffix. Extra wording can carry model scope even after an account-like prefix.
  defp claude_account_quota?(%{"data" => %{"errorKind" => "rate_limit"}, "message" => message})
       when is_binary(message) do
    Regex.match?(
      ~r/\Ayou(?:['’]ve| have) hit your (?:weekly|[0-9]+-hour|usage) limit[.!]?(?: · resets (?:[A-Za-z]{3} [0-9]{1,2}(?:,| at)? )?[0-9]{1,2}(?::[0-9]{2})?(?:am|pm) (?:UTC|\([A-Za-z0-9_+\/-]+\)))?\z/iu,
      String.trim(message)
    )
  end

  defp claude_account_quota?(_), do: false

  @doc "Resolve one class-specific open incident on normal-turn success."
  @spec resolve(DB.server(), map()) ::
          {:resolved | :duplicate, map()} | :already_healthy
  def resolve(db \\ DB, input) do
    input = input |> Map.put(:evidence_kind, "normal-turn-success") |> normalize_common!()
    result = transaction!(db, &resolve_in_txn(&1, input))
    Tightbeam.HarnessHealth.RecoveryScheduler.refresh()
    result
  end

  @doc "The class-specific resolution mutation inside a caller-owned transaction."
  @spec resolve_in_txn(Txn.t(), map()) ::
          {:resolved | :duplicate, map()} | :already_healthy
  def resolve_in_txn(%Txn{} = txn, input) do
    input =
      input
      |> Map.put(:evidence_kind, "normal-turn-success")
      |> Map.put(:cycle_release, false)
      |> normalize_common!()

    validate_session_membership!(txn, input)

    # A normal turn may finish while another session opens the shared
    # rate-limit park. Its observed success is recovery evidence even while
    # that fence stands; requiring the fence to be gone would deadlock it.
    case observation_by_correlation(txn, input.correlation_id) do
      nil -> resolve_open(txn, input)
      prior -> duplicate_or_refuse!(txn, prior, input, "normal-turn-success")
    end
  end

  @doc false
  @spec resolve_recovery_cycle_in_txn(Txn.t(), String.t(), String.t(), integer()) ::
          {:resolved, map(), String.t()} | :already_healthy
  def resolve_recovery_cycle_in_txn(%Txn{} = txn, incident_id, cycle_id, observed_at)
      when is_binary(incident_id) and is_binary(cycle_id) and is_integer(observed_at) do
    correlation_id = "harness-health-check-cycle:#{incident_id}:#{cycle_id}"

    case Txn.q(
           txn,
           "SELECT harness,host,failureClass,state FROM harness_health_incidents WHERE id=?1",
           [incident_id]
         ) do
      [[harness, host, failure_class, "open"]] ->
        input = %{
          correlation_id: correlation_id,
          harness: harness,
          host: host,
          failure_class: failure_class,
          evidence_kind: "normal-turn-success",
          session_key: nil,
          assignment_id: nil,
          observed_at: observed_at,
          cause: "all constituent routes succeeded in recovery cycle #{cycle_id}",
          principal: "process:tightbeam/harness-health-recovery",
          cycle_release: true
        }

        hold = Tightbeam.RowReactions.Snapshot.harness_health_hold(txn, incident_id)

        witness =
          Tightbeam.HarnessHealth.RecoveryCheck.recovery_witness_in_txn(txn, hold, cycle_id)

        if witness && is_nil(observation_by_correlation(txn, correlation_id)) do
          {input, slot} =
            case witness do
              :legacy ->
                {input, "shared"}

              {:account, account_id, slot} ->
                :ok =
                  Tightbeam.AccountSelection.accept_recovery_in_txn(
                    txn,
                    account_id,
                    harness,
                    host,
                    observed_at
                  )

                {%{input | cause: "account probe succeeded in recovery cycle #{cycle_id}"}, slot}
            end

          case resolve_open(txn, input) do
            {:resolved, incident} ->
              {:resolved, Map.put(incident, :account_slot, slot), correlation_id}

            _ ->
              :already_healthy
          end
        else
          :already_healthy
        end

      _ ->
        :already_healthy
    end
  end

  @doc "Admit an evidence-bearing provider observation for the open-ended other class."
  @spec observe_other(DB.server(), map()) ::
          {:opened | :attached | :duplicate, map()} | {:error, map()}
  def observe_other(db \\ DB, input) do
    try do
      input = normalize_other!(input)
      result = transaction!(db, &observe_other_in_txn(&1, input))
      Tightbeam.HarnessHealth.RecoveryScheduler.refresh()

      case post_commit(result, Map.get(input, :conn_registry, Tightbeam.ConnRegistry), db) do
        nil -> :ok
        publish -> publish.()
      end

      strip_publication(result)
    rescue
      error in ArgumentError -> {:error, %{code: other_error_code(error), message: error.message}}
    end
  end

  @doc "The atomic evidence-bearing other admission mutation."
  @spec observe_other_in_txn(Txn.t(), map()) :: {:opened | :attached | :duplicate, map()}
  def observe_other_in_txn(%Txn{} = txn, input) do
    validate_other_source!(txn, input)
    principal_ref = principal_ref(input.principal)
    fingerprint = other_fingerprint(input)

    case other_idempotency(txn, principal_ref, input.idempotency_key, "observe-other") do
      nil ->
        expire_other_incidents_in_txn(txn, input.harness, input.host, input.observed_at)

        observation_id = insert_observation(txn, input, nil, "authoritative-provider")

        result =
          case other_open_incident(txn, input) do
            nil ->
              open_new_incident(txn, observation_id, input)

            incident ->
              attach_observation(txn, incident.id, observation_id)

              EventLog.lifecycle_in_txn(
                txn,
                "harness_health_evidence_attached",
                incident.id,
                lifecycle_detail(input, observation_id)
              )

              {:attached, Map.put(incident, :observationId, observation_id)}
          end

        store_other_idempotency(
          txn,
          principal_ref,
          input.idempotency_key,
          fingerprint,
          strip_publication(result),
          "observe-other"
        )

        result

      %{request_fingerprint: ^fingerprint, response: response} ->
        decode_other_idempotency(response)

      _ ->
        raise ArgumentError, "idempotency_conflict"
    end
  end

  @doc "Resolve an open other incident with explicit, matching recovery evidence."
  @spec resolve_other(DB.server(), map()) :: {:resolved | :duplicate, map()} | {:error, map()}
  def resolve_other(db \\ DB, input) do
    try do
      input = normalize_other_recovery!(input)
      transaction!(db, &resolve_other_in_txn(&1, input))
    rescue
      error in ArgumentError -> {:error, %{code: other_error_code(error), message: error.message}}
    end
  end

  @spec resolve_other_in_txn(Txn.t(), map()) :: {:resolved | :duplicate, map()} | :already_healthy
  def resolve_other_in_txn(%Txn{} = txn, input) do
    validate_session_membership!(txn, input)

    unless resolve_other_authorized?(txn, input.incident_id, input.principal_identity),
      do: raise(ArgumentError, "not_authorized")

    principal_ref = principal_ref(input.principal_identity)
    fingerprint = other_recovery_fingerprint(input)

    case other_idempotency(txn, principal_ref, input.idempotency_key, "resolve-other") do
      %{request_fingerprint: ^fingerprint, response: response} ->
        decode_other_idempotency(response)

      %{request_fingerprint: _different} ->
        raise ArgumentError, "idempotency_conflict"

      nil ->
        case observation_by_correlation(txn, input.correlation_id) do
          nil ->
            result = resolve_other_open(txn, input)

            if match?({:resolved, _}, result) do
              store_other_idempotency(
                txn,
                principal_ref,
                input.idempotency_key,
                fingerprint,
                result,
                "resolve-other"
              )
            end

            result

          prior ->
            result = duplicate_or_refuse!(txn, prior, input, "normal-turn-success")

            store_other_idempotency(
              txn,
              principal_ref,
              input.idempotency_key,
              fingerprint,
              result,
              "resolve-other"
            )

            result
        end
    end
  end

  @doc "Close the mandatory review for an other incident."
  @spec review_other(DB.server(), map()) :: {:ok, map()} | {:error, map()}
  def review_other(db \\ DB, input) do
    try do
      case transaction!(db, &review_other_in_txn(&1, input)) do
        {:reviewed, result} -> {:ok, result}
        {:duplicate, result} -> {:ok, result}
      end
    rescue
      error in ArgumentError -> {:error, %{code: other_error_code(error), message: error.message}}
    end
  end

  @doc false
  def review_other_in_txn(%Txn{} = txn, input) do
    incident_id = required_string!(input, :incident_id)
    outcome = required_string!(input, :outcome)
    principal = Map.get(input, :principal, "process:tightbeam")
    reviewer = principal_text(principal)
    idempotency_key = required_string!(input, :idempotency_key)
    fingerprint = review_fingerprint(input)

    case other_idempotency(txn, reviewer, idempotency_key, "review-other") do
      %{request_fingerprint: ^fingerprint, response: response} ->
        decode_other_idempotency(response)

      %{request_fingerprint: _different} ->
        raise ArgumentError, "idempotency_conflict"

      nil ->
        review_other_once_in_txn(
          txn,
          input,
          incident_id,
          outcome,
          principal,
          reviewer,
          idempotency_key,
          fingerprint
        )
    end
  end

  defp review_other_once_in_txn(
         txn,
         input,
         incident_id,
         outcome,
         principal,
         reviewer,
         idempotency_key,
         fingerprint
       ) do
    unless outcome in ~w(confirmed_other reclassified promotion_required),
      do: raise(ArgumentError, "invalid_review_outcome")

    unless review_authorized?(txn, incident_id, principal),
      do: raise(ArgumentError, "not_authorized")

    [[description_digest]] =
      Txn.q(
        txn,
        "SELECT descriptionDigest FROM harness_health_incidents WHERE id=?1 AND failureClass='other'",
        [incident_id]
      )

    [[recurrence]] =
      Txn.q(
        txn,
        "SELECT COUNT(*) FROM harness_health_incidents WHERE failureClass='other' AND descriptionDigest=?1",
        [description_digest]
      )

    promotion_case_id = promotion_case_id(txn, description_digest, recurrence)

    # A recurring description with an open promotion case may still be
    # reviewed with another outcome; the case stays linked and open, and the
    # recurrence is stated as an FYI. With no open case this stays a refusal.
    fyi =
      cond do
        recurrence > 1 and outcome != "promotion_required" and is_nil(promotion_case_id) ->
          raise ArgumentError, "invalid_review_outcome"

        recurrence > 1 and outcome != "promotion_required" ->
          [
            RecordFyis.line(
              "incidents with this description have recurred #{recurrence} times and " <>
                "promotion case #{promotion_case_id} is open; this review records #{outcome}"
            )
          ]

        true ->
          []
      end

    if recurrence <= 1 and outcome == "promotion_required",
      do: raise(ArgumentError, "promotion_required")

    unless outcome != "reclassified" or Map.get(input, :named_class) in @failure_classes,
      do: raise(ArgumentError, "invalid_review_outcome")

    cause = required_review_cause!(input)

    if recurrence > 1 and is_nil(promotion_case_id),
      do: raise(ArgumentError, "promotion_required")

    Txn.q(
      txn,
      """
      UPDATE harness_health_other_reviews
      SET state='closed', outcome=?2, namedClass=?3, promotionCaseId=?4,
          reviewer=?5, cause=?6, closedAt=?7
      WHERE incidentId=?1 AND state='pending'
      """,
      [
        incident_id,
        outcome,
        Map.get(input, :named_class),
        promotion_case_id,
        reviewer,
        cause,
        now(input)
      ]
    )

    if Txn.changes(txn) != 1, do: raise(ArgumentError, "review_not_pending")

    if outcome == "promotion_required" do
      Txn.q(
        txn,
        "UPDATE harness_health_other_reviews SET routeOrdinal=routeOrdinal+1 WHERE incidentId=?1",
        [incident_id]
      )
    end

    event = %{
      incidentId: incident_id,
      outcome: outcome,
      reviewer: reviewer,
      namedClass: Map.get(input, :named_class)
    }

    Txn.q(
      txn,
      "INSERT INTO harness_health_other_review_events (id,incidentId,eventKind,actor,payload,createdAt) VALUES (?1,?2,'review_closed',?3,?4,?5)",
      ["hhore_" <> Id.uuid4(), incident_id, reviewer, JSON.encode!(event), now(input)]
    )

    :ok = RecordFyis.put_in_txn(txn, "harness_health_review", incident_id, fyi)
    result = %{incidentId: incident_id, state: "closed", outcome: outcome}
    result = if fyi == [], do: result, else: Map.put(result, :fyi, fyi)

    store_other_idempotency(
      txn,
      reviewer,
      idempotency_key,
      fingerprint,
      {:reviewed, result},
      "review-other"
    )

    {:reviewed, result}
  end

  defp required_review_cause!(input) do
    case Map.get(input, :cause) do
      cause when is_binary(cause) ->
        cause = String.trim(cause)
        if cause == "", do: raise(ArgumentError, "invalid_review_outcome"), else: cause

      _ ->
        raise ArgumentError, "invalid_review_outcome"
    end
  end

  @doc "Close an open recurrence promotion with the reviewed canonical contract."
  @spec close_other_promotion(DB.server(), map()) :: {:ok, map()} | {:error, map()}
  def close_other_promotion(db \\ DB, input) do
    try do
      result = transaction!(db, &close_other_promotion_in_txn(&1, input))

      case result do
        {:promotion_closed, detail} -> {:ok, detail}
        {:duplicate, detail} -> {:ok, detail}
      end
    rescue
      error in ArgumentError -> {:error, %{code: other_error_code(error), message: error.message}}
    end
  end

  defp close_other_promotion_in_txn(txn, input) do
    promotion_id = required_string!(input, :promotion_id)
    principal = normalize_principal!(Map.get(input, :principal, "process:tightbeam"))
    named_class = required_string!(input, :named_class)
    spec_artifact_id = required_string!(input, :spec_artifact_id)
    review_artifact_id = required_string!(input, :review_artifact_id)
    review_attest_id = required_string!(input, :review_attest_id)
    review_assignment_id = required_string!(input, :review_assignment_id)
    candidate_commit = required_string!(input, :candidate_commit)
    idempotency_key = required_string!(input, :idempotency_key)

    unless valid_promoted_class?(named_class),
      do: raise(ArgumentError, "invalid_promotion_close")

    provenance =
      verify_promotion_provenance!(
        txn,
        promotion_id,
        named_class,
        spec_artifact_id,
        review_artifact_id,
        review_attest_id,
        review_assignment_id,
        candidate_commit,
        input
      )

    spec_ref = provenance.spec_ref
    spec_sha256 = provenance.spec_sha256

    unless promotion_close_authorized?(txn, principal, promotion_id),
      do: raise(ArgumentError, "not_authorized")

    fingerprint =
      %{
        promotion_id: promotion_id,
        named_class: named_class,
        spec_ref: spec_ref,
        spec_sha256: spec_sha256,
        spec_artifact_id: spec_artifact_id,
        review_artifact_id: review_artifact_id,
        review_attest_id: review_attest_id,
        review_assignment_id: review_assignment_id,
        candidate_commit: candidate_commit
      }
      |> JSON.encode!()
      |> sha256()

    case other_idempotency(txn, principal_ref(principal), idempotency_key, "promotion-close") do
      %{request_fingerprint: ^fingerprint, response: response} ->
        decode_other_idempotency(response)

      %{request_fingerprint: _} ->
        raise ArgumentError, "idempotency_conflict"

      nil ->
        result =
          case Txn.q(
                 txn,
                 "SELECT state,namedClass,specRef,specSha256,reviewArtifactId,reviewAttestId,firstIncidentId FROM harness_health_class_promotions WHERE id=?1",
                 [promotion_id]
               ) do
            [
              [
                "closed",
                ^named_class,
                ^spec_ref,
                ^spec_sha256,
                ^review_artifact_id,
                ^review_attest_id,
                _first
              ]
            ] ->
              %{
                promotionId: promotion_id,
                state: "closed",
                namedClass: named_class,
                reviewAttestId: provenance.existing_review_attest_id || review_attest_id
              }
              |> then(&promotion_fyi(txn, promotion_id, &1, provenance.fyi))

            [["closed", _named, _ref, _sha, _artifact, _attest, _first]] ->
              raise ArgumentError, "promotion_closed"

            [["open", nil, nil, nil, nil, nil, first_incident_id]] ->
              Txn.q(
                txn,
                """
                UPDATE harness_health_class_promotions
                SET state='closed',namedClass=?2,specRef=?3,specSha256=?4,
                    reviewArtifactId=?5,reviewAttestId=?6,reviewedClean=1,closedBy=?7,closedAt=?8
                WHERE id=?1 AND state='open'
                """,
                [
                  promotion_id,
                  named_class,
                  spec_ref,
                  spec_sha256,
                  review_artifact_id,
                  review_attest_id,
                  principal_text(principal),
                  System.system_time(:millisecond)
                ]
              )

              if Txn.changes(txn) != 1, do: raise(ArgumentError, "promotion_closed")

              Txn.q(
                txn,
                "INSERT INTO harness_health_other_review_events (id,incidentId,eventKind,actor,payload,createdAt) VALUES (?1,?2,'promotion_closed',?3,?4,?5)",
                [
                  "hhore_" <> Id.uuid4(),
                  first_incident_id,
                  principal_text(principal),
                  JSON.encode!(%{
                    promotionId: promotion_id,
                    namedClass: named_class,
                    specArtifactId: spec_artifact_id,
                    specRef: spec_ref,
                    specSha256: spec_sha256,
                    reviewArtifactId: review_artifact_id,
                    reviewAttestId: review_attest_id,
                    reviewAssignmentId: review_assignment_id,
                    reviewerSession: provenance.reviewer_session
                  }),
                  System.system_time(:millisecond)
                ]
              )

              :ok =
                RecordFyis.put_in_txn(
                  txn,
                  "harness_health_promotion",
                  promotion_id,
                  provenance.fyi
                )

              %{
                promotionId: promotion_id,
                state: "closed",
                namedClass: named_class,
                reviewAttestId: review_attest_id
              }
              |> then(&promotion_fyi(txn, promotion_id, &1, provenance.fyi))

            [] ->
              raise ArgumentError, "promotion_not_found"
          end

        store_other_idempotency(
          txn,
          principal_ref(principal),
          idempotency_key,
          fingerprint,
          {:promotion_closed, result},
          "promotion-close"
        )

        {:promotion_closed, result}
    end
  end

  defp verify_promotion_provenance!(
         txn,
         promotion_id,
         named_class,
         spec_artifact_id,
         review_artifact_id,
         review_attest_id,
         review_assignment_id,
         candidate_commit,
         input
       ) do
    [promotion] =
      case Txn.q(
             txn,
             "SELECT state,firstIncidentId,secondIncidentId,namedClass,specRef,specSha256,reviewArtifactId,reviewAttestId FROM harness_health_class_promotions WHERE id=?1",
             [promotion_id]
           ) do
        [] -> raise ArgumentError, "promotion_not_found"
        rows -> rows
      end

    [
      promotion_state,
      first_incident,
      second_incident,
      stored_named_class,
      stored_spec_ref,
      stored_spec_sha256,
      stored_review_artifact_id,
      stored_review_attest_id
    ] = promotion

    # H1: the closed row stores the spec artifact's path and hash and the
    # cited reviewed-clean verdict, so those must exist and be well formed.
    spec =
      case Txn.q(
             txn,
             "SELECT kind,originPath,contentSha256,workItemId FROM artifacts WHERE artifactId=?1",
             [spec_artifact_id]
           ) do
        [[kind, ref, sha, work_item_id]]
        when is_binary(ref) and is_binary(sha) and is_binary(work_item_id) ->
          if sha256_digest?(sha),
            do: %{kind: kind, spec_ref: ref, spec_sha256: sha, work_item_id: work_item_id},
            else: raise(ArgumentError, "invalid_promotion_close")

        _ ->
          raise ArgumentError, "invalid_promotion_close"
      end

    review =
      case Txn.q(
             txn,
             "SELECT kind,contentSha256,workItemId FROM artifacts WHERE artifactId=?1",
             [review_artifact_id]
           ) do
        [[kind, sha, work_item_id]] when is_binary(sha) and is_binary(work_item_id) ->
          if sha256_digest?(sha),
            do: %{kind: kind, content_sha256: sha, work_item_id: work_item_id},
            else: raise(ArgumentError, "invalid_promotion_close")

        _ ->
          raise ArgumentError, "invalid_promotion_close"
      end

    attest =
      case Txn.q(
             txn,
             "SELECT kind,assignmentId,verdictKind,bySession,byUser,artifactId,contentSha256,commitRefs FROM attests WHERE id=?1",
             [review_attest_id]
           ) do
        [
          [
            "verdict",
            ^review_assignment_id,
            "reviewed-clean",
            reviewer_session,
            reviewer_user,
            ^review_artifact_id,
            content_sha,
            commit_refs
          ]
        ]
        when is_binary(reviewer_session) and is_binary(content_sha) ->
          %{
            reviewer_session: reviewer_session,
            reviewer_user: reviewer_user,
            content_sha256: content_sha,
            commit_refs: commit_refs
          }

        _ ->
          raise ArgumentError, "invalid_promotion_close"
      end

    unless Regex.match?(~r/\A[0-9a-f]{40}\z/, candidate_commit) and
             review_assignment_id != promotion_id,
           do: raise(ArgumentError, "invalid_promotion_close")

    # H4: the promotion's own two incidents must agree with its stored digest.
    unless is_binary(first_incident) and is_binary(second_incident) and
             first_incident != second_incident and
             Txn.q(
               txn,
               "SELECT COUNT(*) FROM harness_health_incidents WHERE id IN (?1,?2) AND failureClass='other' AND descriptionDigest=(SELECT descriptionDigest FROM harness_health_class_promotions WHERE id=?3)",
               [first_incident, second_incident, promotion_id]
             ) == [[2]],
           do: raise(ArgumentError, "invalid_promotion_close")

    # H2 and H3: comparisons between the cited records are stated as FYIs.
    facts =
      promotion_record_facts(spec, spec_artifact_id, review, review_artifact_id, input) ++
        promotion_review_facts(
          txn,
          attest,
          review,
          review_attest_id,
          review_artifact_id,
          review_assignment_id,
          candidate_commit,
          spec,
          spec_artifact_id
        ) ++
        promotion_reviewer_facts(
          txn,
          attest.reviewer_session,
          first_incident,
          second_incident,
          input
        )

    existing_review_attest_id =
      if promotion_state == "closed" do
        unless stored_named_class == named_class and stored_spec_ref == spec.spec_ref and
                 stored_spec_sha256 == spec.spec_sha256 and
                 stored_review_artifact_id == review_artifact_id and
                 stored_review_attest_id == review_attest_id,
               do: raise(ArgumentError, "promotion_closed")

        stored_review_attest_id
      else
        nil
      end

    spec
    |> Map.take([:spec_ref, :spec_sha256, :work_item_id])
    |> Map.put(:reviewer_session, attest.reviewer_session)
    |> Map.put(:reviewer_user, attest.reviewer_user)
    |> Map.put(:review_artifact_sha256, review.content_sha256)
    |> Map.put(:existing_review_attest_id, existing_review_attest_id)
    |> Map.put(:fyi, facts |> Enum.uniq() |> Enum.map(&RecordFyis.line/1))
  end

  # A close returns the FYIs recorded with the promotion's close, followed by
  # any this request's own comparisons found that are not already among them.
  defp promotion_fyi(txn, promotion_id, result, current) do
    recorded =
      txn
      |> RecordFyis.list_many("harness_health_promotion", [promotion_id])
      |> Map.get(promotion_id, [])

    case Enum.uniq(recorded ++ current) do
      [] -> result
      fyi -> Map.put(result, :fyi, fyi)
    end
  end

  defp promotion_record_facts(spec, spec_artifact_id, review, review_artifact_id, input) do
    [
      if(spec.kind != "spec",
        do: "spec artifact #{spec_artifact_id} is recorded with kind #{spec.kind}, not spec"
      ),
      if(review.kind != "report",
        do:
          "review artifact #{review_artifact_id} is recorded with kind #{review.kind}, not report"
      ),
      if(input[:spec_ref] && input.spec_ref != spec.spec_ref,
        do:
          "this close names spec #{input.spec_ref}; spec artifact #{spec_artifact_id} is #{spec.spec_ref}"
      ),
      if(input[:spec_sha256] && input.spec_sha256 != spec.spec_sha256,
        do:
          "this close names spec sha256 #{input.spec_sha256}; " <>
            "spec artifact #{spec_artifact_id} is sha256 #{spec.spec_sha256}"
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp promotion_review_facts(
         txn,
         attest,
         review,
         review_attest_id,
         review_artifact_id,
         review_assignment_id,
         candidate_commit,
         spec,
         spec_artifact_id
       ) do
    binding =
      case Txn.q(txn, "SELECT specRefName,specRefSha256 FROM work_items WHERE id=?1", [
             spec.work_item_id
           ]) do
        [[ref, sha]] when ref == spec.spec_ref and sha == spec.spec_sha256 ->
          nil

        [[nil, nil]] ->
          "work item #{spec.work_item_id} binds no spec; " <>
            "spec artifact #{spec_artifact_id} is #{spec.spec_ref} sha256 #{spec.spec_sha256}"

        [[ref, sha]] ->
          "work item #{spec.work_item_id} binds spec #{ref} sha256 #{sha}; " <>
            "spec artifact #{spec_artifact_id} is #{spec.spec_ref} sha256 #{spec.spec_sha256}"
      end

    review_work_item_id = review_work_item_id(txn, review_assignment_id)

    [
      binding,
      if(attest.content_sha256 != review.content_sha256,
        do:
          "review attest #{review_attest_id} cites sha256 #{attest.content_sha256}; " <>
            "review artifact #{review_artifact_id} is sha256 #{review.content_sha256}"
      ),
      if(not commit_ref_matches?(attest.commit_refs, candidate_commit),
        do:
          "review attest #{review_attest_id} lists commits #{listed_commits(attest.commit_refs)}; " <>
            "the candidate commit is #{candidate_commit}"
      ),
      cond do
        is_nil(review_work_item_id) ->
          "review assignment #{review_assignment_id} records no work item"

        review.work_item_id != review_work_item_id ->
          "review artifact #{review_artifact_id} is on work item #{review.work_item_id}; " <>
            "review assignment #{review_assignment_id} is on work item #{review_work_item_id}"

        true ->
          nil
      end,
      if(is_binary(review_work_item_id) and spec.work_item_id != review_work_item_id,
        do:
          "spec artifact #{spec_artifact_id} is on work item #{spec.work_item_id}; " <>
            "review assignment #{review_assignment_id} is on work item #{review_work_item_id}"
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Kernel.++(review_binding_facts(txn, review_assignment_id, attest, review_attest_id))
  end

  defp listed_commits(encoded) do
    case is_binary(encoded) && JSON.decode(encoded) do
      {:ok, [_ | _] = refs} ->
        refs
        |> Enum.map(fn ref -> if is_map(ref), do: ref["commit"], else: nil end)
        |> Enum.reject(&is_nil/1)
        |> case do
          [] -> "none"
          commits -> Enum.join(commits, ", ")
        end

      _ ->
        "none"
    end
  end

  # The review card is bound to the candidate when the verdict's author holds
  # it, it reviews an assignment on its own work item, and that assignment is
  # not itself a review card held by the reviewer.
  defp review_binding_facts(txn, review_assignment_id, attest, review_attest_id) do
    reviewer = attest.reviewer_session

    case Txn.q(
           txn,
           """
           SELECT review.holderKey,review.workItemId,
                  candidate.id,candidate.holderKey,candidate.workItemId,candidate.reviewsAssignmentId
           FROM assignments review
           LEFT JOIN assignments candidate ON candidate.id=review.reviewsAssignmentId
           WHERE review.id=?1
           """,
           [review_assignment_id]
         ) do
      [[_holder, _work_item, nil, _candidate_holder, _candidate_item, _candidate_reviews]] ->
        ["review assignment #{review_assignment_id} does not review another assignment"]

      [[holder, work_item, candidate, candidate_holder, candidate_item, candidate_reviews]] ->
        [
          if(holder != reviewer,
            do:
              "review attest #{review_attest_id} was filed by session #{reviewer}; " <>
                "review assignment #{review_assignment_id} is held by session #{holder}"
          ),
          if(work_item != candidate_item,
            do:
              "review assignment #{review_assignment_id} is on work item #{inspect_item(work_item)}; " <>
                "assignment #{candidate} it reviews is on work item #{inspect_item(candidate_item)}"
          ),
          if(is_binary(candidate_reviews),
            do:
              "assignment #{candidate} that review assignment #{review_assignment_id} reviews is itself a review card"
          ),
          if(candidate_holder == reviewer,
            do: "reviewer session #{reviewer} is also the candidate holder"
          )
        ]
        |> Enum.reject(&is_nil/1)
    end
  end

  defp inspect_item(nil), do: "none"
  defp inspect_item(work_item_id), do: work_item_id

  defp promotion_reviewer_facts(txn, reviewer, first_incident, second_incident, input) do
    source_facts =
      for incident_id <- Enum.uniq([first_incident, second_incident]),
          Txn.q(
            txn,
            "SELECT 1 FROM harness_health_observations WHERE id=(SELECT openObservationId FROM harness_health_incidents WHERE id=?1) AND sessionKey=?2",
            [incident_id, reviewer]
          ) == [[1]],
          do: "reviewer session #{reviewer} is also the source session of incident #{incident_id}"

    caller_facts =
      if reviewer == principal_session(Map.get(input, :principal)),
        do: ["reviewer session #{reviewer} is also the caller"],
        else: []

    source_facts ++ caller_facts
  end

  defp review_work_item_id(txn, assignment_id) do
    case Txn.q(txn, "SELECT workItemId FROM assignments WHERE id=?1", [assignment_id]) do
      [[work_item_id]] -> work_item_id
      _ -> nil
    end
  end

  defp principal_session({:session, session}), do: session
  defp principal_session(_principal), do: nil

  defp promotion_close_authorized?(txn, {kind, value}, promotion_id)
       when kind in [:user, :session] do
    case kind do
      # Any user, or any active session, may close an existing promotion.
      :user ->
        promotion_exists?(txn, promotion_id)

      :session ->
        Txn.q(txn, "SELECT state FROM sessions WHERE sessionKey=?1", [value]) == [["active"]] and
          promotion_exists?(txn, promotion_id)
    end
  end

  defp promotion_close_authorized?(_txn, {:process, _name}, _id), do: true

  defp promotion_close_authorized?(_txn, _principal, _promotion_id), do: false

  defp promotion_exists?(txn, promotion_id),
    do:
      Txn.q(txn, "SELECT 1 FROM harness_health_class_promotions WHERE id=?1", [promotion_id]) !=
        []

  defp review_authorized?(_txn, _id, {:process, _name}), do: true

  defp review_authorized?(txn, incident_id, principal) do
    rows =
      Txn.q(
        txn,
        """
        SELECT o.sessionKey,r.custodian,s.ownerUserId
        FROM harness_health_incidents i
        JOIN harness_health_observations o ON o.id=i.openObservationId
        JOIN harness_health_other_reviews r ON r.incidentId=i.id
        JOIN sessions s ON s.sessionKey=o.sessionKey
        WHERE i.id=?1
        """,
        [incident_id]
      )

    # Any user or session may act on an existing incident, whoever owns it.
    case {rows, principal} do
      {[_row], {kind, _}} when kind in [:session, :user] -> true
      {[_row], "user:" <> _user} -> true
      _ -> false
    end
  end

  defp resolve_other_authorized?(_txn, _id, {:process, _name}), do: true

  defp resolve_other_authorized?(txn, incident_id, principal) do
    rows =
      Txn.q(
        txn,
        """
        SELECT o.sessionKey,s.ownerUserId,r.custodian
        FROM harness_health_incidents i
        JOIN harness_health_observations o ON o.id=i.openObservationId
        JOIN sessions s ON s.sessionKey=o.sessionKey
        LEFT JOIN harness_health_other_reviews r ON r.incidentId=i.id
        WHERE i.id=?1 AND i.failureClass='other' AND i.state='open'
        """,
        [incident_id]
      )

    # Any user or session may act on an existing incident, whoever owns it.
    case {rows, principal} do
      {[_row], {kind, _}} when kind in [:session, :user] -> true
      {[_row], "user:" <> _user} -> true
      _ -> false
    end
  end

  defp session_owner_authorized?(txn, session, owner) do
    case Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [session]) do
      [[user]] -> user == owner or admin_user?(txn, user)
      _ -> false
    end
  end

  @doc "List currently open incidents, oldest first."
  @spec active(DB.server()) :: [map()]
  def active(db \\ DB) do
    {:ok, rows} = DB.query(db, incident_sql() <> " WHERE state='open' ORDER BY openedAt,id")

    Enum.map(rows, &(incident(&1) |> ordinary_incident() |> with_repair_guidance()))
  end

  @doc "Read one incident with the evidence that names its affected work."
  @spec get(DB.server(), String.t()) :: map() | nil
  def get(db \\ DB, incident_id) do
    with {:ok, [row]} <- DB.query(db, incident_sql() <> " WHERE id=?1", [incident_id]) do
      incident = row |> incident() |> ordinary_incident() |> with_repair_guidance()

      {:ok, observations} =
        DB.query(
          db,
          observation_sql() <> " WHERE incidentId=?1 ORDER BY observedAt,id",
          [incident_id]
        )

      observations = Enum.map(observations, &(observation(&1) |> ordinary_observation()))

      {:ok, members} =
        DB.query(
          db,
          "SELECT sessionKey FROM harness_health_members WHERE incidentId=?1 ORDER BY sessionKey",
          [incident_id]
        )

      {:ok, assignments} =
        DB.query(
          db,
          "SELECT assignmentId FROM harness_health_assignments WHERE incidentId=?1 ORDER BY assignmentId",
          [incident_id]
        )

      Map.merge(incident, %{
        observations: observations,
        affectedSessions: List.flatten(members),
        affectedAssignments: List.flatten(assignments)
      })
    else
      {:ok, []} -> nil
    end
  end

  @doc "Read exact other-incident evidence for an authorized source or custodian."
  @spec read_other_evidence(DB.server(), String.t(), term()) ::
          {:ok, map()} | {:error, map()}
  def read_other_evidence(db \\ DB, incident_id, principal) do
    try do
      transaction!(db, fn txn -> read_other_evidence_in_txn(txn, incident_id, principal) end)
    rescue
      error in ArgumentError -> {:error, %{code: other_error_code(error), message: error.message}}
    end
  end

  defp read_other_evidence_in_txn(txn, incident_id, principal) do
    principal = normalize_principal!(principal)

    case Txn.q(
           txn,
           """
           SELECT i.id,o.sessionKey,s.ownerUserId,r.custodian
           FROM harness_health_incidents i
           JOIN harness_health_observations o ON o.id=i.openObservationId
           JOIN sessions s ON s.sessionKey=o.sessionKey
           LEFT JOIN harness_health_other_reviews r ON r.incidentId=i.id
           WHERE i.id=?1 AND i.failureClass='other'
           """,
           [incident_id]
         ) do
      [[^incident_id, source, owner, custodian]] ->
        unless evidence_read_authorized?(txn, principal, source, owner, custodian),
          do: raise(ArgumentError, "not_authorized")

        [incident_row] = Txn.q(txn, incident_sql() <> " WHERE id=?1", [incident_id])

        incident = incident(incident_row)

        observations =
          Txn.q(
            txn,
            observation_sql() <> " WHERE incidentId=?1 ORDER BY observedAt,id",
            [incident_id]
          )
          |> Enum.map(&observation/1)

        review_notice =
          case Txn.q(
                 txn,
                 "SELECT ordinal,noticeWakeId,turnSeq FROM harness_health_other_routes WHERE incidentId=?1 ORDER BY ordinal LIMIT 1",
                 [incident_id]
               ) do
            [[ordinal, notice_wake_id, turn_seq]] ->
              %{
                digest: incident.descriptionDigest,
                pointer: %{
                  incidentId: incident_id,
                  routeOrdinal: ordinal,
                  noticeWakeId: notice_wake_id,
                  turnSeq: turn_seq
                }
              }

            [] ->
              nil
          end

        {:ok, %{incident: incident, observations: observations, reviewNotice: review_notice}}

      [] ->
        raise ArgumentError, "evidence_not_found"
    end
  end

  defp evidence_read_authorized?(txn, {:session, session}, source, owner, custodian) do
    session == source or session == custodian or custodian == "session:" <> session or
      session_owner_authorized?(txn, session, owner)
  end

  defp evidence_read_authorized?(txn, {:user, user}, _source, owner, _custodian),
    do: user == owner or admin_user?(txn, user)

  defp evidence_read_authorized?(_txn, "process:tightbeam", _source, _owner, _custodian),
    do: false

  defp evidence_read_authorized?(_txn, {:process, _name}, _source, _owner, _custodian), do: true

  defp evidence_read_authorized?(_txn, _principal, _source, _owner, _custodian), do: false

  defp recognize_new_observation(txn, input) do
    observation_id = insert_observation(txn, input, nil, input.evidence_kind)

    case open_incident(txn, input) do
      nil ->
        if input.evidence_kind == "authoritative-provider" or distinct_sessions(txn, input) >= 2 do
          open_new_incident(txn, observation_id, input)
        else
          {:pending, pending(txn, input, observation_id)}
        end

      incident ->
        attach_observation(txn, incident.id, observation_id)

        EventLog.lifecycle_in_txn(
          txn,
          "harness_health_evidence_attached",
          incident.id,
          lifecycle_detail(input, observation_id)
        )

        {:attached, Map.put(incident, :observationId, observation_id)}
    end
  end

  defp open_new_incident(txn, opening_observation_id, input) do
    case incident_recipient(txn, input) do
      :no_recipient ->
        refuse_incident_promotion(txn, opening_observation_id, input)

      {:ok, recipient} ->
        do_open_new_incident(txn, opening_observation_id, input, recipient)
    end
  end

  defp do_open_new_incident(txn, opening_observation_id, input, recipient) do
    incident_id = "hhi_" <> Id.uuid4()

    fact_id =
      if input.failure_class == @other_failure_class and
           active_other_count(txn, input.harness, input.host) > 0 do
        nil
      else
        %{fact_id: fact_id} =
          ConditionFacts.file_harness_health_in_txn(
            txn,
            input.harness,
            input.host,
            input.failure_class,
            :assert
          )

        fact_id
      end

    Txn.q(
      txn,
      """
      INSERT INTO harness_health_incidents
        (id,harness,host,failureClass,state,openedAt,openObservationId,openedFactId,
         descriptionDigest,expiresAt)
      VALUES (?1,?2,?3,?4,'open',?5,?6,?7,?8,?9)
      """,
      [
        incident_id,
        input.harness,
        input.host,
        input.failure_class,
        input.observed_at,
        opening_observation_id,
        fact_id,
        Map.get(input, :description_digest),
        if(input.failure_class == @other_failure_class, do: input.valid_until, else: nil)
      ]
    )

    if input.failure_class == "rate-limit-dead" do
      HarnessProcess.begin_park_in_txn(txn, adapter_key(input.harness, input.host))
    end

    snapshot_affected_work(txn, incident_id, input)

    if input.failure_class == @other_failure_class do
      create_other_review_in_txn(txn, incident_id, input, recipient)
    end

    observations_to_attach(txn, input)
    |> Enum.each(&attach_observation(txn, incident_id, &1))

    EventLog.lifecycle_in_txn(
      txn,
      "harness_health_incident_opened",
      incident_id,
      lifecycle_detail(input, opening_observation_id)
    )

    Tightbeam.RowReactions.harness_health_hold_in_txn(
      txn,
      incident_id,
      "opened",
      input.observed_at
    )

    notice_publication = incident_notice_in_txn(txn, incident_id, input, recipient)

    {:opened,
     %{
       id: incident_id,
       harness: input.harness,
       host: input.host,
       failureClass: input.failure_class,
       state: "open",
       openedAt: input.observed_at,
       openedFactId: fact_id,
       observationId: opening_observation_id,
       notice_publication: notice_publication
     }}
  end

  defp refuse_incident_promotion(txn, observation_id, input) do
    EventLog.lifecycle_in_txn(
      txn,
      "harness_health_incident_refused",
      observation_id,
      JSON.encode!(%{
        observationId: observation_id,
        harness: input.harness,
        host: input.host,
        failureClass: input.failure_class,
        evidenceKind: input.evidence_kind,
        correlationId: input.correlation_id,
        principal: input.principal,
        causeClass:
          if(input.failure_class == @other_failure_class, do: "evidence", else: "failure"),
        reason: "no-active-main"
      })
    )

    {:pending,
     txn
     |> pending(input, observation_id)
     |> Map.put(:refusal, "no-active-main")}
  end

  defp resolve_open(txn, %{failure_class: "rate-limit-dead"} = input) do
    key = adapter_key(input.harness, input.host)

    if HarnessProcess.route_parked_in_txn?(txn, key) and
         (HarnessProcess.route_unresolved_in_txn?(txn, input.harness, input.host) or
            (input[:cycle_release] != true and
               Tightbeam.AccountSelection.probe_pending_in_txn?(txn, input.harness, input.host))) do
      :already_healthy
    else
      do_resolve_open(txn, input)
    end
  end

  defp resolve_open(txn, %{failure_class: "auth-dead"} = input) do
    if account_auth_incident?(txn, input.harness, input.host),
      do: :already_healthy,
      else: do_resolve_open(txn, input)
  end

  defp resolve_open(txn, input), do: do_resolve_open(txn, input)

  defp do_resolve_open(txn, input) do
    case open_incident(txn, input) do
      nil ->
        :already_healthy

      incident ->
        reaction_before = Tightbeam.RowReactions.Snapshot.harness_health_hold(txn, incident.id)
        observation_id = insert_observation(txn, input, incident.id, "normal-turn-success")
        attach_observation_references(txn, incident.id, observation_id)

        %{fact_id: fact_id} =
          ConditionFacts.file_harness_health_in_txn(
            txn,
            input.harness,
            input.host,
            input.failure_class,
            :retract
          )

        Txn.q(
          txn,
          """
          UPDATE harness_health_incidents
          SET state='resolved',resolvedAt=?2,resolutionObservationId=?3,resolvedFactId=?4
          WHERE id=?1 AND state='open'
          """,
          [incident.id, input.observed_at, observation_id, fact_id]
        )

        if Txn.changes(txn) != 1, do: raise("harness health incident resolution race")

        if input.failure_class == "rate-limit-dead" do
          key = adapter_key(input.harness, input.host)

          if input[:cycle_release] do
            complete_recovery_park_if_unneeded_in_txn(txn, incident.id, input, key)
          else
            HarnessProcess.complete_proven_park_in_txn(txn, key)
          end
        end

        if input[:cycle_release] == true do
          Wakes.mark_cycle_release_health_intents_in_txn(
            txn,
            incident.id,
            input.failure_class,
            input.correlation_id
          )
        end

        EventLog.lifecycle_in_txn(
          txn,
          "harness_health_incident_resolved",
          incident.id,
          lifecycle_detail(input, observation_id)
        )

        Tightbeam.RowReactions.harness_health_hold_in_txn(
          txn,
          incident.id,
          "resolved",
          input.observed_at,
          reaction_before,
          input[:cycle_release] == true
        )

        {:resolved,
         Map.merge(incident, %{
           state: "resolved",
           resolvedAt: input.observed_at,
           resolvedFactId: fact_id,
           resolutionObservationId: observation_id
         })}
    end
  end

  defp complete_recovery_park_if_unneeded_in_txn(txn, incident_id, input, key) do
    adapter_key = Atom.to_string(elem(key, 0)) <> ":shared@" <> elem(key, 2)

    [[standing_reasons]] =
      Txn.q(
        txn,
        """
        SELECT
          (SELECT COUNT(*) FROM harness_health_incidents
            WHERE id != ?1 AND harness=?2 AND host=?3
              AND failureClass='rate-limit-dead' AND state='open') +
          (SELECT COUNT(*) FROM harness_processes
            WHERE adapterKey=?4
              AND state IN ('launching','running','park_requested','kill_failed')
              AND resolvedAt IS NULL)
        """,
        [incident_id, input.harness, input.host, adapter_key]
      )

    if standing_reasons == 0 do
      HarnessProcess.complete_proven_park_in_txn(txn, key)
    end

    :ok
  end

  defp distinct_sessions(txn, input) do
    [[count]] =
      Txn.q(
        txn,
        """
        SELECT COUNT(DISTINCT sessionKey)
        FROM harness_health_observations
        WHERE harness=?1 AND host=?2 AND failureClass=?3
          AND evidenceKind='terminal-failure' AND incidentId IS NULL
          AND observedAt BETWEEN ?4 AND ?5
        """,
        inference_window_params(input)
      )

    count
  end

  defp adapter_key(harness, host), do: {Harness.parse!(harness).id(), "shared", host}

  defp observations_to_attach(txn, input) do
    authoritative =
      if input.evidence_kind == "authoritative-provider" do
        [observation_by_correlation(txn, input.correlation_id).id]
      else
        []
      end

    inferred =
      Txn.q(
        txn,
        """
        SELECT id FROM harness_health_observations
        WHERE harness=?1 AND host=?2 AND failureClass=?3
          AND evidenceKind='terminal-failure' AND incidentId IS NULL
          AND observedAt BETWEEN ?4 AND ?5
        ORDER BY observedAt,id
        """,
        inference_window_params(input)
      )
      |> List.flatten()

    Enum.uniq(authoritative ++ inferred)
  end

  defp inference_window_params(input) do
    [
      input.harness,
      input.host,
      input.failure_class,
      max(0, input.observed_at - @evidence_window_ms),
      input.observed_at
    ]
  end

  defp insert_observation(txn, input, incident_id, evidence_kind) do
    observation_id = "hho_" <> Id.uuid4()

    Txn.q(
      txn,
      """
      INSERT INTO harness_health_observations
        (id,correlationId,harness,host,failureClass,evidenceKind,sessionKey,assignmentId,
         observedAt,cause,principal,incidentId,description,descriptionDigest,observedState,
         evidenceMode,exactObservedError,exactProbe,outputDigest,recoveryCondition,
         recoveryConditionDigest,recoverySatisfied,notKnownClassReason,validUntil,worldStatus,
         redactionConfirmed)
      VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,?22,?23,?24,?25,?26)
      """,
      [
        observation_id,
        input.correlation_id,
        input.harness,
        input.host,
        input.failure_class,
        evidence_kind,
        input.session_key,
        input.assignment_id,
        input.observed_at,
        input.cause,
        input.principal,
        incident_id,
        Map.get(input, :description),
        Map.get(input, :description_digest),
        Map.get(input, :observed_state),
        Map.get(input, :evidence_mode),
        Map.get(input, :exact_observed_error),
        Map.get(input, :exact_probe),
        Map.get(input, :output_digest),
        Map.get(input, :recovery_condition),
        Map.get(input, :recovery_condition_digest),
        Map.get(input, :recovery_satisfied),
        Map.get(input, :not_known_class_reason),
        Map.get(input, :valid_until),
        Map.get(input, :world_status),
        bool_int(Map.get(input, :redaction_confirmed))
      ]
    )

    observation_id
  end

  defp attach_observation(txn, incident_id, observation_id) do
    Txn.q(
      txn,
      "UPDATE harness_health_observations SET incidentId=?2 WHERE id=?1 AND incidentId IS NULL",
      [observation_id, incident_id]
    )

    if Txn.changes(txn) == 1 do
      attach_observation_references(txn, incident_id, observation_id)
    end
  end

  defp snapshot_affected_work(txn, incident_id, input) do
    Txn.q(
      txn,
      """
      INSERT INTO harness_health_members (incidentId,sessionKey)
      SELECT ?1,sessionKey FROM sessions
      WHERE harness=?2 AND host=?3 AND state='active'
      ORDER BY sessionKey
      """,
      [incident_id, input.harness, input.host]
    )

    Txn.q(
      txn,
      """
      INSERT INTO harness_health_assignments (incidentId,assignmentId,sessionKey)
      SELECT ?1,a.id,a.holderKey
      FROM assignments a
      JOIN harness_health_members m
        ON m.incidentId=?1 AND m.sessionKey=a.holderKey
      WHERE a.state='open'
      ORDER BY a.id
      """,
      [incident_id]
    )
  end

  defp attach_observation_references(txn, incident_id, observation_id) do
    observation = observation_by_id(txn, observation_id)

    if observation.session_key do
      Txn.q(
        txn,
        "INSERT OR IGNORE INTO harness_health_members (incidentId,sessionKey) VALUES (?1,?2)",
        [incident_id, observation.session_key]
      )

      if observation.assignment_id do
        Txn.q(
          txn,
          """
          INSERT OR IGNORE INTO harness_health_assignments
            (incidentId,assignmentId,sessionKey) VALUES (?1,?2,?3)
          """,
          [incident_id, observation.assignment_id, observation.session_key]
        )
      end
    end
  end

  defp duplicate_or_refuse!(txn, prior, input, evidence_kind) do
    if observation_identity(prior) ==
         observation_identity(%{input | evidence_kind: evidence_kind}) do
      result =
        if prior.incident_id,
          do: Map.put(incident_by_id(txn, prior.incident_id), :observationId, prior.id),
          else: pending(txn, input, prior.id)

      {:duplicate, result}
    else
      raise ArgumentError,
            "harness health correlation #{input.correlation_id} was already used for different evidence"
    end
  end

  defp pending(txn, input, observation_id) do
    %{
      observationId: observation_id,
      distinctSessions: distinct_sessions(txn, input),
      requiredSessions: 2
    }
  end

  defp observation_identity(observation) do
    # observed_at records when this report was received, not which evidence
    # event it describes. Replaying the same correlation naturally has a newer
    # timestamp and must remain idempotent.
    base =
      Map.take(observation, [
        :correlation_id,
        :harness,
        :host,
        :failure_class,
        :evidence_kind,
        :session_key,
        :assignment_id,
        :cause,
        :principal
      ])

    if observation[:failure_class] == @other_failure_class do
      Map.merge(
        base,
        Map.take(observation, [
          :description_digest,
          :observed_state,
          :evidence_mode,
          :exact_observed_error,
          :exact_probe,
          :output_digest,
          :recovery_condition_digest,
          :recovery_satisfied,
          :not_known_class_reason,
          :valid_until,
          :world_status,
          :redaction_confirmed
        ])
      )
    else
      base
    end
  end

  defp observation_by_correlation(txn, correlation_id) do
    case Txn.q(txn, observation_sql() <> " WHERE correlationId=?1", [correlation_id]) do
      [row] -> observation(row)
      [] -> nil
    end
  end

  defp observation_by_id(txn, observation_id) do
    [row] = Txn.q(txn, observation_sql() <> " WHERE id=?1", [observation_id])
    observation(row)
  end

  defp open_incident(txn, input) do
    case Txn.q(
           txn,
           incident_sql() <> " WHERE harness=?1 AND host=?2 AND failureClass=?3 AND state='open'",
           [input.harness, input.host, input.failure_class]
         ) do
      [row] -> incident(row)
      [] -> nil
    end
  end

  defp other_open_incident(txn, input) do
    case Txn.q(
           txn,
           incident_sql() <>
             " WHERE harness=?1 AND host=?2 AND failureClass='other' AND state='open' AND descriptionDigest=?3",
           [input.harness, input.host, input.description_digest]
         ) do
      [row] -> incident(row)
      [] -> nil
    end
  end

  defp incident_by_id(txn, incident_id) do
    [row] = Txn.q(txn, incident_sql() <> " WHERE id=?1", [incident_id])
    incident(row)
  end

  defp observation_sql do
    """
    SELECT id,correlationId,harness,host,failureClass,evidenceKind,sessionKey,
           assignmentId,observedAt,cause,principal,incidentId,description,descriptionDigest,
           observedState,evidenceMode,exactObservedError,exactProbe,outputDigest,
           recoveryCondition,recoveryConditionDigest,recoverySatisfied,notKnownClassReason,
           validUntil,worldStatus,redactionConfirmed
    FROM harness_health_observations
    """
  end

  defp incident_sql do
    """
    SELECT id,harness,host,failureClass,state,openedAt,openObservationId,openedFactId,
           resolvedAt,resolutionObservationId,resolvedFactId,descriptionDigest,expiresAt,
           expiredAt,expiryFactId
    FROM harness_health_incidents
    """
  end

  defp observation(row), do: Map.new(Enum.zip(@observation_columns, row))

  # Routine reads expose operational state only. Evidence-bearing fields stay
  # in the append-only store and require an explicit authorized evidence path;
  # they must not leak through ordinary list/get or lifecycle consumers.
  defp ordinary_incident(incident),
    do: Map.drop(incident, [:descriptionDigest])

  defp ordinary_observation(observation),
    do:
      Map.drop(observation, [
        :cause,
        :description,
        :description_digest,
        :observed_state,
        :evidence_mode,
        :exact_observed_error,
        :exact_probe,
        :output_digest,
        :recovery_condition,
        :recovery_condition_digest,
        :not_known_class_reason,
        :valid_until,
        :redaction_confirmed
      ])

  defp incident(row) do
    @incident_columns
    |> Enum.zip(row)
    |> Map.new()
    |> Map.new(fn
      {:failure_class, value} -> {:failureClass, value}
      {:opened_at, value} -> {:openedAt, value}
      {:open_observation_id, value} -> {:openObservationId, value}
      {:opened_fact_id, value} -> {:openedFactId, value}
      {:resolved_at, value} -> {:resolvedAt, value}
      {:resolution_observation_id, value} -> {:resolutionObservationId, value}
      {:resolved_fact_id, value} -> {:resolvedFactId, value}
      {:description_digest, value} -> {:descriptionDigest, value}
      {:expires_at, value} -> {:expiresAt, value}
      {:expired_at, value} -> {:expiredAt, value}
      {:expiry_fact_id, value} -> {:expiryFactId, value}
      entry -> entry
    end)
  end

  defp normalize_failure!(input) do
    input = normalize_common!(input)

    unless input.evidence_kind in @failure_evidence do
      raise ArgumentError,
            "unknown harness failure evidence kind: #{inspect(input.evidence_kind)}"
    end

    if input.evidence_kind == "terminal-failure" and is_nil(input.session_key) do
      raise ArgumentError, "terminal harness failure evidence requires a session_key"
    end

    input
  end

  defp normalize_other!(input) do
    principal = Map.get(input, :principal, "process:tightbeam")

    accepted_at =
      integer_or_default(Map.get(input, :accepted_at), System.system_time(:millisecond))

    observed_at = integer_or_default(Map.get(input, :observed_at), accepted_at)
    valid_until = integer_or_default(Map.get(input, :valid_until), nil)
    evidence_mode = required_string!(input, :evidence_mode)
    world_status = required_string!(input, :world_status)

    description = required_bounded_string!(input, :description, 2_000)
    observed_state = required_bounded_string!(input, :observed_state, 2_000)
    exact_probe = required_bounded_string!(input, :exact_probe, 4_000)
    recovery_condition = required_bounded_string!(input, :recovery_condition, 2_000)
    not_known_class_reason = required_bounded_string!(input, :not_known_class_reason, 2_000)

    unless observed_at <= accepted_at,
      do: raise(ArgumentError, "stale_other_evidence")

    unless is_integer(valid_until) and valid_until > accepted_at,
      do: raise(ArgumentError, "invalid_other_evidence")

    unless evidence_mode in ~w(exact_error probe_digest),
      do: raise(ArgumentError, "invalid_other_evidence")

    unless world_status in ~w(PROVEN UNKNOWN),
      do: raise(ArgumentError, "invalid_other_evidence")

    exact_observed_error = bounded_string(Map.get(input, :exact_observed_error), 8_000)
    output_digest = bounded_string(Map.get(input, :output_digest), 64)

    cond do
      evidence_mode == "exact_error" and (is_nil(exact_observed_error) or output_digest != nil) ->
        raise(ArgumentError, "invalid_other_evidence")

      evidence_mode == "probe_digest" and
          (exact_observed_error != nil or not sha256_digest?(output_digest)) ->
        raise(ArgumentError, "invalid_other_evidence")

      world_status == "UNKNOWN" and evidence_mode != "exact_error" ->
        raise(ArgumentError, "invalid_other_evidence")

      true ->
        :ok
    end

    unless bool_int(Map.get(input, :redaction_confirmed)) == 1,
      do: raise(ArgumentError, "secret_redaction_unconfirmed")

    evidence_for_redaction =
      Enum.join(
        [
          description,
          observed_state,
          exact_observed_error,
          exact_probe,
          recovery_condition,
          not_known_class_reason
        ],
        "\n"
      )

    if credential_shaped?(evidence_for_redaction),
      do: raise(ArgumentError, "credential_shaped_evidence")

    source_session_key =
      Map.get(input, :source_session_key) || Map.get(input, :session_key) ||
        raise(ArgumentError, "source_not_found")

    idempotency_key = required_string!(input, :idempotency_key)
    description_digest = sha256(description)

    %{
      correlation_id:
        other_correlation(principal, "harness-health-observe-other", idempotency_key, "open"),
      harness: required_bounded_string!(input, :harness, 512),
      host: required_bounded_string!(input, :host, 512),
      failure_class: @other_failure_class,
      evidence_kind: "authoritative-provider",
      session_key: source_session_key,
      source_session_key: source_session_key,
      assignment_id: nil,
      observed_at: observed_at,
      cause: "other:" <> description_digest,
      principal: principal_text(principal),
      principal_identity: principal,
      description: description,
      description_digest: description_digest,
      observed_state: observed_state,
      evidence_mode: evidence_mode,
      exact_observed_error: exact_observed_error,
      exact_probe: exact_probe,
      output_digest: output_digest,
      recovery_condition: recovery_condition,
      recovery_condition_digest: sha256(recovery_condition),
      recovery_satisfied: nil,
      not_known_class_reason: not_known_class_reason,
      valid_until: valid_until,
      world_status: world_status,
      redaction_confirmed: true,
      idempotency_key: idempotency_key,
      conn_registry: Map.get(input, :conn_registry, Tightbeam.ConnRegistry)
    }
  end

  defp normalize_other_recovery!(input) do
    principal = Map.get(input, :principal, "process:tightbeam")
    principal_identity = normalize_principal!(principal)
    idempotency_key = required_string!(input, :idempotency_key)
    incident_id = required_string!(input, :incident_id)

    accepted_at =
      integer_or_default(Map.get(input, :accepted_at), System.system_time(:millisecond))

    observed_at = integer_or_default(Map.get(input, :observed_at), accepted_at)

    exact_probe = required_bounded_string!(input, :exact_probe, 4_000)
    observed_state = required_bounded_string!(input, :observed_state, 2_000)
    recovery_condition_digest = required_string!(input, :recovery_condition_digest)
    cause = required_bounded_string!(input, :cause, 2_000)
    output_digest = bounded_string(Map.get(input, :output_digest), 64)

    unless sha256_digest?(output_digest) and sha256_digest?(recovery_condition_digest) and
             Map.get(input, :recovery_satisfied) in [true, 1],
           do: raise(ArgumentError, "invalid_recovery_evidence")

    unless Map.get(input, :world_status) == "PROVEN" and
             bool_int(Map.get(input, :redaction_confirmed)) == 1,
           do: raise(ArgumentError, "invalid_recovery_evidence")

    unless observed_at <= accepted_at,
      do: raise(ArgumentError, "stale_recovery_evidence")

    if credential_shaped?(Enum.join([observed_state, exact_probe, cause], "\n")),
      do: raise(ArgumentError, "credential_shaped_evidence")

    %{
      correlation_id:
        other_correlation(
          principal,
          "harness-health-resolve-other",
          idempotency_key,
          "resolve"
        ),
      harness: required_bounded_string!(input, :harness, 512),
      host: required_bounded_string!(input, :host, 512),
      failure_class: @other_failure_class,
      evidence_kind: "normal-turn-success",
      session_key: Map.get(input, :session_key),
      incident_id: incident_id,
      assignment_id: nil,
      observed_at: observed_at,
      cause: cause,
      principal: principal_text(principal),
      principal_identity: principal_identity,
      observed_state: observed_state,
      evidence_mode: "probe_digest",
      exact_observed_error: nil,
      exact_probe: exact_probe,
      output_digest: output_digest,
      recovery_condition: nil,
      recovery_condition_digest: recovery_condition_digest,
      recovery_satisfied: 1,
      valid_until: nil,
      world_status: "PROVEN",
      redaction_confirmed: true,
      idempotency_key: idempotency_key
    }
  end

  defp validate_other_source!(txn, input) do
    case Txn.q(
           txn,
           "SELECT ownerUserId,state FROM sessions WHERE sessionKey=?1 AND harness=?2 AND host=?3",
           [input.source_session_key, input.harness, input.host]
         ) do
      [[_owner_user_id, "active"]] ->
        unless other_source_authorized?(input.principal_identity),
          do: raise(ArgumentError, "not_authorized")

      [[_, _]] ->
        raise(ArgumentError, "source_not_active")

      [] ->
        raise(ArgumentError, "source_not_found")
    end
  end

  # Any user, session or automation may report a failure seen on any session.
  defp other_source_authorized?({kind, _value}) when kind in [:session, :user, :process],
    do: true

  defp other_source_authorized?("session:" <> _session), do: true
  defp other_source_authorized?("user:" <> _user), do: true
  defp other_source_authorized?(_principal), do: false

  defp admin_user?(txn, user),
    do: Txn.q(txn, "SELECT 1 FROM users WHERE userId=?1 AND isAdmin=1", [user]) == [[1]]

  defp create_other_review_in_txn(txn, incident_id, input, _recipient) do
    [[recurrence]] =
      Txn.q(
        txn,
        "SELECT COUNT(*) FROM harness_health_incidents WHERE failureClass='other' AND descriptionDigest=?1",
        [input.description_digest]
      )

    promotion_id =
      if recurrence > 1 do
        ensure_promotion_case_in_txn(txn, input.description_digest, input.observed_at)
      end

    routes = build_other_routes(txn, input)
    selected = Enum.find(routes, &(&1.state in ["pending", "alerted"]))
    custodian = selected.target_ref
    route_ordinal = selected.ordinal

    Txn.q(
      txn,
      "INSERT INTO harness_health_other_reviews (incidentId,state,custodian,routeOrdinal,promotionCaseId) VALUES (?1,'pending',?2,?3,?4)",
      [incident_id, custodian, route_ordinal, promotion_id]
    )

    Enum.each(routes, fn route ->
      Txn.q(
        txn,
        """
        INSERT INTO harness_health_other_routes
          (incidentId,ordinal,recipient,targetKind,targetRef,relation,state,closedReason,createdAt)
        VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)
        """,
        [
          incident_id,
          route.ordinal,
          route.recipient,
          route.target_kind,
          route.target_ref,
          route.relation,
          route.state,
          route.closed_reason,
          input.observed_at
        ]
      )
    end)
  end

  defp ensure_promotion_case_in_txn(txn, description_digest, created_at) do
    case Txn.q(
           txn,
           "SELECT id FROM harness_health_class_promotions WHERE descriptionDigest=?1",
           [description_digest]
         ) do
      [[id]] ->
        id

      [] ->
        [[first_id], [second_id]] =
          Txn.q(
            txn,
            """
            SELECT id FROM harness_health_incidents
            WHERE failureClass='other' AND descriptionDigest=?1
            ORDER BY openedAt,id LIMIT 2
            """,
            [description_digest]
          )

        id = "hhcp_" <> description_digest

        Txn.q(
          txn,
          """
          INSERT INTO harness_health_class_promotions
            (id,descriptionDigest,firstIncidentId,secondIncidentId,createdPrincipal,state,createdAt)
          VALUES (?1,?2,?3,?4,'process:tightbeam','open',?5)
          ON CONFLICT(descriptionDigest) DO NOTHING
          """,
          [id, description_digest, first_id, second_id, created_at]
        )

        id
    end
  end

  defp promotion_case_id(txn, description_digest, recurrence) when recurrence > 1 do
    case Txn.q(
           txn,
           "SELECT id FROM harness_health_class_promotions WHERE descriptionDigest=?1 AND state='open'",
           [description_digest]
         ) do
      [[id]] -> id
      [] -> nil
    end
  end

  defp promotion_case_id(_txn, _description_digest, _recurrence), do: nil

  defp build_other_routes(txn, input) do
    owner =
      case Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [
             input.source_session_key
           ]) do
        [[owner]] -> owner
        [] -> nil
      end

    {walked, next_ordinal} =
      walk_other_ancestors(
        txn,
        input.source_session_key,
        owner,
        input.harness,
        input.host,
        0,
        MapSet.new(),
        []
      )

    append_other_owner_fallback(txn, walked, owner, next_ordinal)
  end

  defp append_other_owner_fallback(txn, walked, owner, ordinal) do
    case owner &&
           Txn.q(
             txn,
             "SELECT sessionKey FROM sessions WHERE ownerUserId=?1 AND kind='main' AND state='active' ORDER BY sessionKey LIMIT 1",
             [owner]
           ) do
      [[main]] ->
        if Enum.any?(walked, fn route ->
             route.target_kind == "session" and route.target_ref == main and
               route.state != "skipped"
           end) do
          walked
        else
          walked ++
            [
              %{
                ordinal: ordinal,
                recipient: main,
                target_kind: "session",
                target_ref: main,
                relation: "owner_main",
                state: "pending",
                closed_reason: nil
              }
            ]
        end

      _ when is_binary(owner) ->
        walked ++
          [
            %{
              ordinal: ordinal,
              recipient: "user:" <> owner,
              target_kind: "owner_user",
              target_ref: "user:" <> owner,
              relation: "owner_user",
              state: "pending",
              closed_reason: nil
            }
          ]

      _ ->
        walked ++
          [
            %{
              ordinal: ordinal,
              recipient: "user:unknown",
              target_kind: "owner_user",
              target_ref: "user:unknown",
              relation: "owner_user",
              state: "pending",
              closed_reason: nil
            }
          ]
    end
  end

  defp walk_other_ancestors(_txn, nil, _owner, _harness, _host, ordinal, _seen, routes),
    do: {routes, ordinal}

  defp walk_other_ancestors(_txn, _session, _owner, _harness, _host, ordinal, _seen, routes)
       when ordinal >= 32,
       do:
         {routes ++
            [
              %{
                ordinal: ordinal,
                recipient: "user:unknown",
                target_kind: "owner_user",
                target_ref: "user:unknown",
                relation: "ancestor",
                state: "skipped",
                closed_reason: "hop_limit"
              }
            ], ordinal + 1}

  defp walk_other_ancestors(txn, session, owner, harness, host, ordinal, seen, routes) do
    cond do
      MapSet.member?(seen, session) ->
        {routes ++
           [
             %{
               ordinal: ordinal,
               recipient: session,
               target_kind: "session",
               target_ref: session,
               relation: "ancestor",
               state: "skipped",
               closed_reason: "cycle"
             }
           ], ordinal + 1}

      true ->
        case Txn.q(
               txn,
               """
               SELECT child.spawnedBy,parent.ownerUserId,parent.state,parent.harness,parent.host
               FROM sessions child
               LEFT JOIN sessions parent ON parent.sessionKey=child.spawnedBy
               WHERE child.sessionKey=?1
               """,
               [session]
             ) do
          [[parent, ^owner, state, _parent_harness, _parent_host]] when is_binary(parent) ->
            route =
              if state == "active" and parent != session and not MapSet.member?(seen, parent) do
                %{
                  ordinal: ordinal,
                  recipient: parent,
                  target_kind: "session",
                  target_ref: parent,
                  relation: if(ordinal == 0, do: "parent", else: "ancestor"),
                  state: "pending",
                  closed_reason: nil
                }
              else
                %{
                  ordinal: ordinal,
                  recipient: parent,
                  target_kind: "session",
                  target_ref: parent,
                  relation: if(ordinal == 0, do: "parent", else: "ancestor"),
                  state: "skipped",
                  closed_reason: "inactive"
                }
              end

            walk_other_ancestors(
              txn,
              parent,
              owner,
              harness,
              host,
              ordinal + 1,
              MapSet.put(seen, session),
              routes ++ [route]
            )

          [[_parent, _owner, _state, _parent_harness, _parent_host]] ->
            {routes ++
               [
                 %{
                   ordinal: ordinal,
                   recipient: session,
                   target_kind: "session",
                   target_ref: session,
                   relation: "ancestor",
                   state: "skipped",
                   closed_reason: "foreign_owner"
                 }
               ], ordinal + 1}

          [] ->
            {routes ++
               [
                 %{
                   ordinal: ordinal,
                   recipient: session,
                   target_kind: "session",
                   target_ref: session,
                   relation: "ancestor",
                   state: "skipped",
                   closed_reason: "foreign_owner"
                 }
               ], ordinal + 1}
        end
    end
  end

  defp resolve_other_open(txn, input) do
    {where, params} =
      case Map.get(input, :incident_id) do
        nil ->
          {
            " WHERE harness=?1 AND host=?2 AND failureClass='other' AND state='open' ORDER BY openedAt,id LIMIT 1",
            [input.harness, input.host]
          }

        incident_id ->
          {
            " WHERE id=?1 AND harness=?2 AND host=?3 AND failureClass='other' AND state='open'",
            [incident_id, input.harness, input.host]
          }
      end

    case Txn.q(txn, incident_sql() <> where, params) do
      [] ->
        :already_healthy

      [row] ->
        incident = incident(row)
        opening = observation_by_id(txn, incident.openObservationId)

        unless input.observed_at >= incident.openedAt,
          do: raise(ArgumentError, "stale_recovery_evidence")

        if incident.expiresAt && input.observed_at >= incident.expiresAt do
          expire_other_incidents_in_txn(txn, input.harness, input.host, input.observed_at)
          raise ArgumentError, "incident_expired"
        end

        unless input.recovery_condition_digest == opening.recovery_condition_digest,
          do: raise(ArgumentError, "invalid_other_evidence")

        input = Map.put(input, :description_digest, opening.description_digest)
        recovery_observation = Map.put(input, :recovery_condition, nil)
        reaction_before = Tightbeam.RowReactions.Snapshot.harness_health_hold(txn, incident.id)

        observation_id =
          insert_observation(txn, recovery_observation, incident.id, "normal-turn-success")

        attach_observation_references(txn, incident.id, observation_id)

        fact_id =
          if active_other_count(txn, input.harness, input.host) == 1 do
            %{fact_id: fact_id} =
              ConditionFacts.file_harness_health_in_txn(
                txn,
                input.harness,
                input.host,
                @other_failure_class,
                :retract
              )

            fact_id
          end

        Txn.q(
          txn,
          "UPDATE harness_health_incidents SET state='resolved',resolvedAt=?2,resolutionObservationId=?3,resolvedFactId=?4 WHERE id=?1 AND state='open'",
          [incident.id, input.observed_at, observation_id, fact_id]
        )

        if Txn.changes(txn) != 1, do: raise("harness other incident resolution race")

        :ok = Wakes.clear_harness_health_review_notice_in_txn(txn, incident.id)

        EventLog.lifecycle_in_txn(
          txn,
          "harness_health_incident_resolved",
          incident.id,
          lifecycle_detail(input, observation_id)
        )

        Tightbeam.RowReactions.harness_health_hold_in_txn(
          txn,
          incident.id,
          "resolved",
          input.observed_at,
          reaction_before
        )

        {:resolved,
         Map.merge(incident, %{
           state: "resolved",
           resolvedAt: input.observed_at,
           resolvedFactId: fact_id,
           resolutionObservationId: observation_id
         })}
    end
  end

  defp active_other_count(txn, harness, host) do
    [[count]] =
      Txn.q(
        txn,
        "SELECT COUNT(*) FROM harness_health_incidents WHERE harness=?1 AND host=?2 AND failureClass='other' AND state='open'",
        [harness, host]
      )

    count
  end

  defp expire_other_incidents_in_txn(txn, harness, host, now) do
    rows =
      Txn.q(
        txn,
        incident_sql() <>
          " WHERE harness=?1 AND host=?2 AND failureClass='other' AND state='open' AND expiresAt<=?3 ORDER BY expiresAt,id",
        [harness, host, now]
      )

    Enum.each(rows, fn row ->
      incident = incident(row)

      fact_id =
        if active_other_count(txn, harness, host) == 1 do
          %{fact_id: fact_id} =
            ConditionFacts.file_harness_health_in_txn(
              txn,
              harness,
              host,
              @other_failure_class,
              :retract
            )

          fact_id
        end

      Txn.q(
        txn,
        "UPDATE harness_health_incidents SET state='expired',expiredAt=?2,expiryFactId=?3 WHERE id=?1 AND state='open'",
        [incident.id, now, fact_id]
      )

      :ok = Wakes.clear_harness_health_review_notice_in_txn(txn, incident.id)

      EventLog.lifecycle_in_txn(
        txn,
        "harness_health_incident_expired",
        incident.id,
        JSON.encode!(%{incidentId: incident.id, expiredAt: now})
      )
    end)

    :ok
  end

  @doc "The single transaction-owned availability gate for every prod-shaped consumer."
  @spec prod_shape_gate_in_txn(Txn.t(), String.t(), String.t(), integer()) ::
          :available | {:unavailable, map()}
  def prod_shape_gate_in_txn(%Txn{} = txn, harness, host, now) do
    expire_other_incidents_in_txn(txn, harness, host, now)

    rows =
      Txn.q(
        txn,
        "SELECT id,failureClass,expiresAt FROM harness_health_incidents WHERE harness=?1 AND host=?2 AND state='open' ORDER BY openedAt,id",
        [harness, host]
      )

    case rows do
      [] ->
        :available

      incidents ->
        {:unavailable,
         %{
           incidentIds: Enum.map(incidents, &Enum.at(&1, 0)),
           failureClasses: Enum.map(incidents, &Enum.at(&1, 1)),
           earliestExpiryAt:
             incidents
             |> Enum.map(&Enum.at(&1, 2))
             |> Enum.reject(&is_nil/1)
             |> Enum.min(fn -> nil end)
         }}
    end
  end

  @doc "Run the shared prod-shape gate for a consumer whose caller has no transaction."
  @spec prod_shape_gate(DB.server(), String.t(), String.t()) :: :available | {:unavailable, map()}
  def prod_shape_gate(db \\ DB, harness, host) do
    case DB.transaction(db, fn txn ->
           prod_shape_gate_in_txn(txn, harness, host, System.system_time(:millisecond))
         end) do
      {:ok, result} -> result
      {:error, _} -> {:unavailable, %{incidentIds: [], failureClasses: [], earliestExpiryAt: nil}}
    end
  end

  @doc "Gate and deduplicate a prod-shaped action in one transaction."
  @spec prod_shape_act_in_txn(
          Txn.t(),
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          (-> term())
        ) :: term()
  def prod_shape_act_in_txn(%Txn{} = txn, consumer_kind, candidate_id, harness, host, callback)
      when is_function(callback, 0) do
    unless consumer_kind in @prod_shape_consumers do
      raise ArgumentError, "unreviewed_prod_shape_consumer"
    end

    case prod_shape_gate_in_txn(txn, harness, host, System.system_time(:millisecond)) do
      :available ->
        callback.()

      {:unavailable, gate} ->
        Txn.q(
          txn,
          "INSERT OR IGNORE INTO harness_health_prod_suppressions (consumerKind,candidateId,harness,host,incidentIds,createdAt) VALUES (?1,?2,?3,?4,?5,?6)",
          [
            consumer_kind,
            candidate_id,
            harness,
            host,
            JSON.encode!(gate.incidentIds),
            System.system_time(:millisecond)
          ]
        )

        {:suppressed, gate}
    end
  end

  defp normalize_common!(input) do
    input =
      input
      |> Map.put_new(:session_key, nil)
      |> Map.put_new(:assignment_id, nil)

    unless input.failure_class in @failure_classes do
      raise ArgumentError, "unknown harness failure class: #{inspect(input.failure_class)}"
    end

    input
  end

  defp validate_session_membership!(_txn, %{session_key: nil}), do: :ok

  defp validate_session_membership!(txn, input) do
    case Txn.q(
           txn,
           "SELECT 1 FROM sessions WHERE sessionKey=?1 AND harness=?2 AND host=?3",
           [input.session_key, input.harness, input.host]
         ) do
      [[1]] ->
        :ok

      [] ->
        raise ArgumentError, "harness health evidence session must use the affected harness"
    end
  end

  defp lifecycle_detail(input, observation_id) do
    base = %{
      observationId: observation_id,
      harness: input.harness,
      host: input.host,
      failureClass: input.failure_class,
      evidenceKind: input.evidence_kind,
      correlationId: input.correlation_id,
      principal: input.principal
    }

    if input.failure_class == @other_failure_class do
      JSON.encode!(Map.put(base, :causeClass, "evidence"))
    else
      JSON.encode!(Map.put(base, :cause, input.cause))
    end
  end

  defp incident_recipient(txn, %{failure_class: "auth-dead"} = input),
    do: auth_blocker_recipient(txn, input)

  defp incident_recipient(_txn, _input), do: {:ok, :automatic}

  defp incident_notice_in_txn(
         _txn,
         _incident_id,
         %{failure_class: "rate-limit-dead"},
         _recipient
       ),
       do: nil

  defp incident_notice_in_txn(txn, incident_id, %{failure_class: "auth-dead"} = input, recipient)
       when is_binary(recipient) do
    [[assignment_count]] =
      Txn.q(
        txn,
        "SELECT COUNT(*) FROM harness_health_assignments WHERE incidentId=?1",
        [incident_id]
      )

    message =
      "[shared harness authentication unavailable]\n\n" <>
        "The #{input.harness} harness on #{input.host} rejected its credential. " <>
        "Incident #{incident_id} records #{assignment_count} affected open assignment(s). " <>
        "A human must restore this credential. Ordinary agent retries and alerts for this " <>
        "harness are suppressed until a normal turn succeeds."

    EventLog.notice_in_txn(
      txn,
      "harness_health_auth_blocker",
      incident_id,
      lifecycle_detail(input, input.correlation_id),
      audience: {:session, recipient},
      message: message,
      attention: :high
    )
  end

  defp incident_notice_in_txn(txn, incident_id, %{failure_class: "other"} = input, :automatic) do
    [[target_kind, target_ref, route_ordinal]] =
      Txn.q(
        txn,
        "SELECT targetKind,targetRef,ordinal FROM harness_health_other_routes WHERE incidentId=?1 AND ((state='pending') OR (state='alerted' AND settledAt IS NULL)) AND noticeWakeId IS NULL AND turnSeq IS NULL ORDER BY ordinal LIMIT 1",
        [incident_id]
      )

    message =
      "[shared harness incident: other]\n\n" <>
        "The #{input.harness} harness on #{input.host} opened incident #{incident_id}. " <>
        "Evidence has been retained; review is required and prodding is paused until the " <>
        "review or its bounded expiry."

    if target_kind == "owner_user" do
      EventLog.notice_in_txn(
        txn,
        "harness_health_other_review",
        incident_id,
        lifecycle_detail(input, input.correlation_id),
        audience: :record_only,
        message: message,
        attention: :high
      )

      owner_user = String.replace_prefix(target_ref, "user:", "")

      case Txn.q(
             txn,
             "SELECT kind FROM condition_facts WHERE scope=?1 AND kind IN ('user-alerted','user-alert-cleared') ORDER BY id DESC LIMIT 1",
             [owner_user]
           ) do
        [["user-alerted"]] ->
          :already_standing

        _ ->
          ConditionFacts.file_in_txn(txn, %{
            kind: "user-alerted",
            scope: owner_user,
            origin: "process:tightbeam",
            owner_user_id: owner_user
          })
      end

      Txn.q(
        txn,
        "UPDATE harness_health_other_routes SET state='alerted',closedReason='no_active_main',noticeWakeId=NULL,turnSeq=NULL,settledAt=?3 WHERE incidentId=?1 AND ordinal=?2 AND state='pending' AND settledAt IS NULL",
        [incident_id, route_ordinal, input.observed_at]
      )

      %{
        kind: :other_route,
        plan: [],
        tokenless: true,
        incident_id: incident_id,
        ordinal: route_ordinal,
        settled_at: input.observed_at
      }
    else
      EventLog.lifecycle_in_txn(
        txn,
        "harness_health_other_review",
        incident_id,
        lifecycle_detail(input, input.correlation_id)
      )

      wake_id = "other-review:#{incident_id}:#{target_ref}"
      [[owner]] = Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [target_ref])

      delivery =
        Gateway.deliver_prompt_in_txn(
          txn,
          target_ref,
          "process:tightbeam",
          message,
          wake_id: wake_id,
          request_ref: "other-review:#{incident_id}",
          sender: "process:tightbeam",
          class: "fyi"
        )

      {source_wake_id, turn_seq, plan, staged?} =
        case delivery do
          {:appended, ^target_ref, delivered_message, _opts} ->
            [[delivery_turn_seq]] =
              Txn.q(
                txn,
                "SELECT seq FROM turns WHERE sessionKey=?1 AND messageId=?2 AND wakeId=?3",
                [target_ref, delivered_message.id, wake_id]
              )

            {wake_id, delivery_turn_seq,
             [
               {target_ref, owner, delivered_message.seq,
                Payloads.server_message(delivered_message)}
             ], false}

          {:staged, %{wake_id: source_wake_id}} ->
            {source_wake_id, nil, [], true}

          other ->
            raise "harness health other-route delivery refused: #{inspect(other)}"
        end

      Txn.q(
        txn,
        "UPDATE harness_health_other_routes SET state='pending',noticeWakeId=?3,turnSeq=?4,settledAt=NULL WHERE incidentId=?1 AND ordinal=?2 AND state='pending' AND noticeWakeId IS NULL AND turnSeq IS NULL",
        [incident_id, route_ordinal, source_wake_id, turn_seq]
      )

      %{
        kind: :other_route,
        plan: if(staged?, do: [], else: plan),
        staged?: staged?,
        tokenless: false,
        incident_id: incident_id,
        ordinal: route_ordinal,
        settled_at: input.observed_at
      }
    end
  end

  defp incident_notice_in_txn(txn, incident_id, input, :automatic) do
    audience =
      case Txn.q(
             txn,
             """
             SELECT DISTINCT s.ownerUserId
             FROM harness_health_members m
             JOIN sessions s ON s.sessionKey=m.sessionKey
             WHERE m.incidentId=?1
             ORDER BY s.ownerUserId
             LIMIT 1
             """,
             [incident_id]
           ) do
        [[owner_user_id]] -> {:session, Org.personal_session_key(owner_user_id)}
        [] -> :record_only
      end

    [[assignment_count]] =
      Txn.q(
        txn,
        "SELECT COUNT(*) FROM harness_health_assignments WHERE incidentId=?1",
        [incident_id]
      )

    guidance = repair_guidance(input.failure_class)

    message =
      "[shared harness incident: #{input.failure_class}]\n\n" <>
        "The #{input.harness} harness on #{input.host} opened incident #{incident_id}, " <>
        "covering #{assignment_count} affected open assignment(s). " <>
        guidance.message <> " Prodding for this harness is suppressed until repair succeeds."

    EventLog.notice_in_txn(
      txn,
      if(input.failure_class == "auth-dead",
        do: "harness_health_auth_blocker",
        else: "harness_health_repair_required"
      ),
      incident_id,
      lifecycle_detail(input, input.correlation_id),
      audience: audience,
      message: message,
      attention: :high
    )
  end

  defp auth_blocker_recipient(txn, input) do
    affected_main =
      Txn.q(
        txn,
        """
        SELECT DISTINCT main.sessionKey
        FROM sessions affected
        JOIN sessions main ON main.ownerUserId=affected.ownerUserId
        WHERE affected.harness=?1 AND affected.host=?2 AND affected.state='active'
          AND main.kind='main' AND main.state='active'
        ORDER BY affected.ownerUserId, main.sessionKey
        LIMIT 1
        """,
        [input.harness, input.host]
      )

    case affected_main do
      [[session_key]] ->
        {:ok, session_key}

      [] ->
        case Txn.q(
               txn,
               """
               SELECT sessionKey FROM sessions
               WHERE kind='main' AND state='active'
               ORDER BY ownerUserId, sessionKey
               LIMIT 1
               """
             ) do
          [[session_key]] -> {:ok, session_key}
          [] -> :no_recipient
        end
    end
  end

  defp with_repair_guidance(incident),
    do: Map.put(incident, :repair, repair_guidance(incident.failureClass))

  defp repair_guidance("model_unavailable"),
    do: %{
      action: "tune",
      requires: ["model"],
      message:
        "An opener or admin must tune the holder to an explicitly named available catalog model."
    }

  defp repair_guidance("adapter_unavailable"),
    do: %{
      action: "restart",
      requires: [],
      message: "An opener or admin must restart the holder's shared harness adapter."
    }

  defp repair_guidance("task_crash"),
    do: %{
      action: "restart",
      requires: [],
      message:
        "An opener or admin must restart the shared adapter before retrying the failed turn."
    }

  defp repair_guidance("interrupted-outcome-unknown"),
    do: %{
      action: "rerun",
      requires: ["outcome=not-completed"],
      message:
        "An opener or admin must reconcile the external outcome, then explicitly rerun the terminal turn only when it did not complete."
    }

  defp repair_guidance("rate-limit-dead"),
    do: %{
      action: "resume",
      requires: [],
      message:
        "The harness remains parked until an opener or admin explicitly resumes it after the limit clears."
    }

  defp repair_guidance("auth-dead"),
    do: %{
      action: "resume",
      requires: [],
      message:
        "A human must restore this credential. Then an opener or admin explicitly resumes the holder."
    }

  defp repair_guidance("other"),
    do: %{
      action: "review",
      requires: ["living-authority", "bounded-expiry"],
      message:
        "A living authority must review this evidence; the incident pauses prodding until review or its bounded expiry."
    }

  defp required_string!(input, key) do
    case Map.get(input, key) do
      value when is_binary(value) ->
        value = String.trim(value)
        if value == "", do: raise(ArgumentError, "invalid_other_evidence"), else: value

      _ ->
        raise ArgumentError, "invalid_other_evidence"
    end
  end

  defp required_bounded_string!(input, key, max) do
    value = required_string!(input, key)

    if String.length(value) > max, do: raise(ArgumentError, "invalid_other_evidence")
    value
  end

  defp bounded_string(nil, _max), do: nil

  defp bounded_string(value, max) when is_binary(value) do
    value = String.trim(value)

    if value == "",
      do: nil,
      else:
        if(String.length(value) <= max,
          do: value,
          else: raise(ArgumentError, "invalid_other_evidence")
        )
  end

  defp bounded_string(_value, _max), do: raise(ArgumentError, "invalid_other_evidence")

  defp integer_or_default(nil, default), do: default
  defp integer_or_default(value, _default) when is_integer(value), do: value
  defp integer_or_default(_value, _default), do: raise(ArgumentError, "invalid_other_evidence")

  defp bool_int(true), do: 1
  defp bool_int(1), do: 1
  defp bool_int(false), do: 0
  defp bool_int(0), do: 0
  defp bool_int(nil), do: nil
  defp bool_int(_), do: 0

  defp sha256(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp sha256_digest?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp valid_promoted_class?(value) when is_binary(value) do
    value != @other_failure_class and value not in @failure_classes and
      byte_size(value) <= 64 and Regex.match?(~r/\A[a-z][a-z0-9_-]*\z/, value)
  end

  defp valid_promoted_class?(_value), do: false

  defp commit_ref_matches?(encoded, candidate) when is_binary(encoded) and is_binary(candidate) do
    with true <- Regex.match?(~r/\A[0-9a-f]{40}\z/, candidate),
         {:ok, refs} when is_list(refs) <- JSON.decode(encoded) do
      Enum.any?(refs, fn ref -> is_map(ref) and ref["commit"] == candidate end)
    else
      _ -> false
    end
  end

  defp commit_ref_matches?(_encoded, _candidate), do: false

  defp credential_shaped?(text) do
    Regex.match?(~r/-----BEGIN [^-]*PRIVATE KEY-----/, text) or
      Regex.match?(~r/(authorization|api[-_]key|token|password|secret)\s*[:=]\s*\S+/i, text) or
      Regex.match?(~r/\b(sk_|ghp_|github_pat_|tbc_|tbs_|tbt_|tbp_)[A-Za-z0-9_-]{8,}/, text)
  end

  defp principal_text({kind, value}), do: "#{kind}:#{value}"
  defp principal_text(value) when is_binary(value), do: value
  defp principal_text(value), do: inspect(value)

  defp normalize_principal!({kind, value})
       when kind in [:session, :user, :process] and is_binary(value),
       do: {kind, value}

  defp normalize_principal!("session:" <> value) when value != "", do: {:session, value}
  defp normalize_principal!("user:" <> value) when value != "", do: {:user, value}
  defp normalize_principal!("process:tightbeam"), do: "process:tightbeam"
  defp normalize_principal!("process:" <> value), do: {:process, value}
  defp normalize_principal!(_), do: raise(ArgumentError, "not_authorized")

  defp principal_ref(principal), do: principal_text(principal)

  defp other_correlation(principal, mutation, idempotency_key, phase) do
    canonical = principal_text(principal)
    digest = sha256(canonical <> <<0>> <> mutation <> <<0>> <> idempotency_key)
    "other-#{phase}:" <> digest
  end

  defp now(input), do: Map.get(input, :observed_at, System.system_time(:millisecond))

  defp other_fingerprint(input) do
    input
    |> Map.take([
      :harness,
      :host,
      :source_session_key,
      :description,
      :observed_state,
      :evidence_mode,
      :exact_observed_error,
      :exact_probe,
      :output_digest,
      :recovery_condition,
      :not_known_class_reason,
      :observed_at,
      :valid_until,
      :world_status
    ])
    |> JSON.encode!()
    |> sha256()
  end

  defp review_fingerprint(input) do
    input
    |> Map.take([:incident_id, :outcome, :named_class, :cause])
    |> Map.put(:principal, principal_text(Map.get(input, :principal, "process:tightbeam")))
    |> JSON.encode!()
    |> sha256()
  end

  defp other_recovery_fingerprint(input) do
    input
    |> Map.take([
      :incident_id,
      :harness,
      :host,
      :session_key,
      :observed_at,
      :cause,
      :observed_state,
      :exact_probe,
      :output_digest,
      :recovery_condition_digest,
      :recovery_satisfied,
      :world_status,
      :redaction_confirmed
    ])
    |> JSON.encode!()
    |> sha256()
  end

  defp other_idempotency(txn, principal_ref, idempotency_key, operation) do
    case Txn.q(
           txn,
           "SELECT requestFingerprint,response FROM harness_health_other_idempotency WHERE principalRef=?1 AND operation=?2 AND idempotencyKey=?3",
           [principal_ref, operation, idempotency_key]
         ) do
      [[fingerprint, response]] -> %{request_fingerprint: fingerprint, response: response}
      [] -> nil
    end
  end

  defp store_other_idempotency(
         txn,
         principal_ref,
         idempotency_key,
         fingerprint,
         {status, detail},
         operation
       ) do
    Txn.q(
      txn,
      "INSERT INTO harness_health_other_idempotency (principalRef,operation,idempotencyKey,requestFingerprint,response) VALUES (?1,?2,?3,?4,?5)",
      [
        principal_ref,
        operation,
        idempotency_key,
        fingerprint,
        JSON.encode!(%{status: status, detail: strip_publication(detail)})
      ]
    )
  end

  defp decode_other_idempotency(response) do
    decoded = JSON.decode!(response)

    unless decoded["status"] in ~w(opened attached duplicate resolved reviewed promotion_closed) do
      raise ArgumentError, "invalid idempotency response #{inspect(decoded["status"])}"
    end

    {:duplicate, decoded["detail"]}
  end

  defp other_error_code(%ArgumentError{message: message}) do
    if message in ~w(missing_other_evidence invalid_other_evidence stale_other_evidence stale_recovery_evidence invalid_recovery_evidence incident_expired secret_redaction_unconfirmed credential_shaped_evidence source_not_found source_not_active not_authorized evidence_not_found idempotency_conflict review_not_pending invalid_review_outcome promotion_required invalid_promotion_close promotion_closed promotion_not_found),
      do: message,
      else: "invalid_other_evidence"
  end

  @doc false
  @spec settle_other_route_in_txn(Txn.t(), integer(), String.t(), integer()) :: map() | nil
  def settle_other_route_in_txn(%Txn{} = txn, turn_seq, terminal_state, settled_at)
      when is_integer(turn_seq) do
    reason =
      case terminal_state do
        "delivered" -> nil
        :delivered -> nil
        "canceled" -> "canceled"
        :canceled -> "canceled"
        "target_retired" -> "target_retired"
        :target_retired -> "target_retired"
        "failed" -> "failed"
        :failed -> "failed"
        _ -> "failed_unknown"
      end

    current =
      case Txn.q(
             txn,
             """
             SELECT r.incidentId,r.ordinal
             FROM harness_health_other_routes r
             LEFT JOIN turns t ON t.wakeId=r.noticeWakeId
             WHERE (r.turnSeq=?1 OR t.seq=?1) AND r.state IN ('pending','alerted')
             ORDER BY r.ordinal LIMIT 1
             """,
             [turn_seq]
           ) do
        [[incident_id, ordinal]] -> {incident_id, ordinal}
        [] -> nil
      end

    case current do
      nil ->
        nil

      {incident_id, ordinal} ->
        if reason do
          Txn.q(
            txn,
            "UPDATE harness_health_other_routes SET state='non_delivered',closedReason=?3,resolvedAt=?4,settledAt=?4 WHERE incidentId=?1 AND ordinal=?2 AND state IN ('pending','alerted')",
            [incident_id, ordinal, reason, settled_at]
          )
        else
          Txn.q(
            txn,
            "UPDATE harness_health_other_routes SET state='delivered',closedReason=NULL,resolvedAt=?3,settledAt=?3 WHERE incidentId=?1 AND ordinal=?2 AND state IN ('pending','alerted')",
            [incident_id, ordinal, settled_at]
          )
        end

        if Txn.changes(txn) != 1 do
          nil
        else
          Txn.q(
            txn,
            "UPDATE harness_health_other_reviews SET custodian=(SELECT recipient FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=?2),routeOrdinal=?2 WHERE incidentId=?1 AND state='pending'",
            [incident_id, ordinal]
          )

          if reason do
            advance_other_route_in_txn(txn, incident_id, settled_at)
          else
            nil
          end
        end
    end
  end

  defp settle_other_route_notice_in_txn(txn, incident_id, ordinal, publication, settled_at) do
    case publication do
      [] ->
        Txn.q(
          txn,
          "UPDATE harness_health_other_routes SET state='non_delivered',closedReason='target_retired',resolvedAt=?3,settledAt=?3 WHERE incidentId=?1 AND ordinal=?2 AND state IN ('pending','alerted')",
          [incident_id, ordinal, settled_at]
        )

      _ ->
        :ok
    end

    if Txn.changes(txn) == 1 do
      advance_other_route_in_txn(txn, incident_id, settled_at)
    else
      nil
    end
  end

  defp advance_other_route_in_txn(txn, incident_id, settled_at) when is_binary(incident_id) do
    next =
      case Txn.q(
             txn,
             "SELECT ordinal FROM harness_health_other_routes WHERE incidentId=?1 AND state IN ('pending','alerted') AND noticeWakeId IS NULL AND turnSeq IS NULL AND settledAt IS NULL ORDER BY ordinal LIMIT 1",
             [incident_id]
           ) do
        [[ordinal]] -> ordinal
        [] -> nil
      end

    Txn.q(
      txn,
      """
      UPDATE harness_health_other_reviews
      SET routeOrdinal=COALESCE(?2,
        (SELECT COALESCE(MAX(ordinal)+1,0) FROM harness_health_other_routes WHERE incidentId=?1))
      WHERE incidentId=?1 AND state='pending'
        AND routeOrdinal < COALESCE(?2,
          (SELECT COALESCE(MAX(ordinal)+1,0) FROM harness_health_other_routes WHERE incidentId=?1))
      """,
      [incident_id, next]
    )

    case next do
      nil -> nil
      _ordinal -> publish_next_other_route_in_txn(txn, incident_id, settled_at)
    end
  end

  defp publish_next_other_route_in_txn(txn, incident_id, settled_at) do
    input =
      case Txn.q(
             txn,
             """
             SELECT i.harness,i.host,i.failureClass,o.evidenceKind,o.correlationId,o.principal
             FROM harness_health_incidents i
             JOIN harness_health_observations o ON o.id=i.openObservationId
             WHERE i.id=?1
             """,
             [incident_id]
           ) do
        [[harness, host, failure_class, evidence_kind, correlation_id, principal]] ->
          %{
            harness: harness,
            host: host,
            failure_class: failure_class,
            evidence_kind: evidence_kind,
            correlation_id: correlation_id,
            principal: principal,
            observed_at: settled_at
          }

        [] ->
          nil
      end

    if input do
      case incident_notice_in_txn(txn, incident_id, input, :automatic) do
        %{kind: :other_route, plan: [], tokenless: true} = publication ->
          publication

        %{kind: :other_route, plan: []} = publication ->
          settle_other_route_notice_in_txn(
            txn,
            publication.incident_id,
            publication.ordinal,
            publication.plan,
            publication.settled_at
          )

        %{kind: :other_route} = publication ->
          publication

        _ ->
          nil
      end
    end
  end

  @doc false
  @spec resume_other_routes(DB.server()) :: :ok
  def resume_other_routes(db \\ DB) do
    publications =
      transaction_with_row_commits!(db, fn txn ->
        # Recover a source-owned turn link after a crash between prompt delivery
        # and the harness-route consumer's post-commit read. Delivery itself
        # remains source-blind; the deliveredTurnSeq is the durable receipt.
        Txn.q(
          txn,
          """
          UPDATE harness_health_other_routes
          SET turnSeq=(SELECT deliveredTurnSeq FROM wakes WHERE wakeId=noticeWakeId)
          WHERE state='pending' AND turnSeq IS NULL AND noticeWakeId IS NOT NULL
            AND EXISTS (
              SELECT 1 FROM wakes WHERE wakeId=noticeWakeId AND deliveredTurnSeq IS NOT NULL
            )
          """,
          []
        )

        marked =
          Txn.q(
            txn,
            "SELECT r.incidentId,r.ordinal,r.turnSeq,t.status FROM harness_health_other_routes r LEFT JOIN turns t ON t.seq=r.turnSeq WHERE r.state='pending' AND r.turnSeq IS NOT NULL ORDER BY r.incidentId,r.ordinal",
            []
          )
          |> Enum.flat_map(fn [incident_id, ordinal, turn_seq, status] ->
            case reconcile_marked_other_route_in_txn(
                   txn,
                   incident_id,
                   ordinal,
                   turn_seq,
                   status,
                   System.system_time(:millisecond)
                 ) do
              %{kind: :other_route} = publication -> [publication]
              _ -> []
            end
          end)

        # Unsent later rungs are not missing publications. Only recover the
        # current rung; a terminal non-delivery explicitly advances routeOrdinal.
        fresh =
          Txn.q(
            txn,
            """
            SELECT r.incidentId
            FROM harness_health_other_reviews v
            JOIN harness_health_other_routes r
              ON r.incidentId=v.incidentId AND r.ordinal=v.routeOrdinal
            WHERE v.state='pending' AND r.state='pending'
              AND r.noticeWakeId IS NULL AND r.turnSeq IS NULL AND r.settledAt IS NULL
            ORDER BY r.incidentId
            """,
            []
          )
          |> Enum.flat_map(fn [incident_id] ->
            case publish_next_other_route_in_txn(
                   txn,
                   incident_id,
                   System.system_time(:millisecond)
                 ) do
              %{kind: :other_route} = publication -> [publication]
              _ -> []
            end
          end)

        marked ++ fresh
      end)

    Enum.each(publications, fn publication ->
      EventLog.publish(publication.plan)
    end)

    :ok
  end

  @doc false
  @spec reconcile_delivered_turn(DB.server(), integer()) :: :ok
  def reconcile_delivered_turn(db \\ DB, turn_seq)

  def reconcile_delivered_turn(db, turn_seq) when is_integer(turn_seq) and turn_seq > 0 do
    publications =
      transaction_with_row_commits!(db, fn txn ->
        Txn.q(
          txn,
          """
          UPDATE harness_health_other_routes
          SET turnSeq=?1
          WHERE state='pending' AND turnSeq IS NULL
            AND noticeWakeId IN (
              SELECT wakeId FROM wakes WHERE deliveredTurnSeq=?1
            )
          """,
          [turn_seq]
        )

        Txn.q(
          txn,
          """
          SELECT r.incidentId,r.ordinal,r.turnSeq,t.status
          FROM harness_health_other_routes r
          JOIN turns t ON t.seq=r.turnSeq
          WHERE r.turnSeq=?1 AND r.state='pending'
          ORDER BY r.incidentId,r.ordinal
          """,
          [turn_seq]
        )
        |> Enum.flat_map(fn [incident_id, ordinal, seq, status] ->
          case reconcile_marked_other_route_in_txn(
                 txn,
                 incident_id,
                 ordinal,
                 seq,
                 status,
                 System.system_time(:millisecond)
               ) do
            %{kind: :other_route} = publication -> [publication]
            _ -> []
          end
        end)
      end)

    Enum.each(publications, fn publication ->
      EventLog.publish(publication.plan)
    end)

    :ok
  end

  def reconcile_delivered_turn(_db, _turn_seq), do: :ok

  defp reconcile_marked_other_route_in_txn(
         txn,
         _incident_id,
         _ordinal,
         turn_seq,
         status,
         settled_at
       )
       when status in ~w(delivered canceled failed failed_unknown) do
    settle_other_route_in_txn(txn, turn_seq, status, settled_at)
  end

  defp reconcile_marked_other_route_in_txn(
         _txn,
         _incident_id,
         _ordinal,
         _turn_seq,
         _status,
         _settled_at
       ),
       do: nil

  defp post_commit(result, registry \\ Tightbeam.ConnRegistry, db \\ DB)

  defp post_commit({_status, %{notice_publication: nil}}, _registry, _db), do: nil

  defp post_commit(
         {_status, %{notice_publication: %{kind: :other_route} = publication}},
         registry,
         db
       ) do
    fn ->
      EventLog.publish(publication.plan, conn_registry: registry)

      # A non-empty publication is only an enqueue into the connection
      # registry. Keep the route pending until the delivery/terminal callback
      # settles it; treating publication as delivery loses the retry rung.
      if publication.plan == [] and not Map.get(publication, :tokenless, false) and
           not Map.get(publication, :staged?, false) do
        case DB.transaction(db, fn txn ->
               settle_other_route_notice_in_txn(
                 txn,
                 publication.incident_id,
                 publication.ordinal,
                 publication.plan,
                 publication.settled_at
               )
             end) do
          {:ok, %{kind: :other_route, plan: next_plan}} when is_list(next_plan) ->
            EventLog.publish(next_plan, conn_registry: registry)

          _ ->
            :ok
        end
      end

      :ok
    end
  end

  defp post_commit({_status, %{notice_publication: publication}}, registry, _db) do
    fn -> EventLog.publish(publication, conn_registry: registry) end
  end

  defp post_commit(_result, _registry, _db), do: nil

  defp after_harness_health_commit({status, _detail} = result)
       when status in [:opened, :attached] do
    publication = post_commit(result)

    fn ->
      Tightbeam.HarnessHealth.RecoveryScheduler.refresh()
      if is_function(publication, 0), do: publication.()
    end
  end

  defp after_harness_health_commit(_result), do: nil

  defp strip_publication({status, detail}),
    do: {status, Map.delete(detail, :notice_publication)}

  defp strip_publication(detail) when is_map(detail),
    do: Map.delete(detail, :notice_publication)

  defp contains_any?(text, patterns), do: Enum.any?(patterns, &String.contains?(text, &1))

  defp evidence_text(evidence) when is_binary(evidence), do: evidence

  defp evidence_text(evidence) do
    try do
      JSON.encode!(evidence)
    rescue
      _ -> inspect(evidence, limit: 50, printable_limit: 4_000)
    end
  end

  defp transaction!(db, fun) do
    case DB.transaction(db, fun) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  defp transaction_with_row_commits!(db, fun) do
    case DB.transaction_then(db, fun, fn txn, result ->
           Tightbeam.Wakes.row_commit_in_txn(txn, [])
           result
         end) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end
end
