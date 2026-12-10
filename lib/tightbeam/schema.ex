defmodule Tightbeam.Schema do
  @moduledoc "The single production-owned schema bootstrap for a Tightbeam database."

  alias Tightbeam.{DB, NoticeTransition}
  alias Tightbeam.DB.Txn
  require Logger
  require Tightbeam.Schema.Restoration

  @work_item_body_objects [
    %{
      type: "table",
      name: "work_item_bodies",
      sql: """
      CREATE TABLE work_item_bodies (
        workItemId TEXT PRIMARY KEY REFERENCES work_items(id),
        body TEXT,
        updatedByUser TEXT REFERENCES users(userId),
        updatedBySession TEXT REFERENCES sessions(sessionKey),
        updatedAt INTEGER NOT NULL CHECK(updatedAt >= 0),
        CHECK(body IS NULL OR (typeof(body) = 'text' AND length(CAST(body AS BLOB)) <= 65536)),
        CHECK((updatedByUser IS NOT NULL) != (updatedBySession IS NOT NULL))
      )
      """
    },
    %{
      type: "table",
      name: "work_item_body_activation",
      sql: """
      CREATE TABLE work_item_body_activation (
        id INTEGER PRIMARY KEY CHECK(id = 0),
        activatedAt INTEGER NOT NULL CHECK(activatedAt >= 0),
        cause TEXT NOT NULL CHECK(cause = 'schema_activation'),
        principal TEXT NOT NULL CHECK(principal = 'process:tightbeam')
      )
      """
    }
  ]

  @schema_modules [
    Tightbeam.Ledger,
    Tightbeam.EventLog,
    Tightbeam.Assets,
    Tightbeam.Artifacts,
    Tightbeam.CausalEvents,
    Tightbeam.Devices,
    Tightbeam.Idempotency,
    Tightbeam.ConditionFacts,
    Tightbeam.FactProducers,
    Tightbeam.RuntimeChanges,
    Tightbeam.SubagentMarkers,
    Tightbeam.Escalation,
    Tightbeam.Wakes,
    Tightbeam.HarklightWakes,
    Tightbeam.NoticeBatcher,
    Tightbeam.AdminProjection,
    Tightbeam.Projection,
    Tightbeam.AttachmentDelivery,
    Tightbeam.Org,
    Tightbeam.HarnessSwitchContext,
    Tightbeam.CriticalLeases,
    Tightbeam.Roles,
    Tightbeam.WorkItems,
    Tightbeam.Assignments,
    Tightbeam.CommandExecutions,
    Tightbeam.AssignmentCommitRefCorrections,
    Tightbeam.DeliveryResponsibilities,
    Tightbeam.EffortCheckin,
    Tightbeam.Placement,
    Tightbeam.RecurrenceSuppression,
    Tightbeam.RailRemedy,
    Tightbeam.Supervision,
    Tightbeam.WorkState,
    Tightbeam.Productions.BubbleSweeper,
    Tightbeam.HarnessProcess,
    Tightbeam.HarnessHealth,
    Tightbeam.HarnessHealth.CompactionObservation,
    Tightbeam.Toplines
  ]

  @neutral_trigger_sources ~w(batch human agent process other)
  @generic_trigger_sources ~w(batch agent process other)
  @trigger_source_constraint_regex ~r/triggerSource\s+TEXT\s+CHECK\s*\(\s*triggerSource\s+IS\s+NULL\s+OR\s+triggerSource\s+IN\s*\(([^)]*)\)\s*\)/i
  @trigger_source_check_marker ~r/\bCHECK\s*\([^)]*\btriggerSource\b/is
  @turns_table_name_regex ~r/^\s*CREATE TABLE\s+(?:IF NOT EXISTS\s+)?(?:"turns"|`turns`|\[turns\]|turns)(?=\s|\()/i
  @neutral_trigger_source_constraint "triggerSource TEXT CHECK (triggerSource IS NULL OR triggerSource IN ('batch','human','agent','process','other'))"

  # The shape this build writes. Bump it when a production table changes in a
  # way that makes an older database unreadable, and give the refusal below a
  # sentence saying what changed.
  @decision_carrier_requests_ddl """
  CREATE TABLE decision_requests_agent_v1 (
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
  """

  @decision_carrier_predecessor_columns """
  id,kind,raiserId,raiserSessionKey,ownerUserId,assignmentId,
  expecterSessionKey,expecterUserId,lineageRung,effortGeneration,deadlineWakeId,
  raisedAt,deadlineAt,statuteName,actionKey,question,options,context,status,
  decision,rationale,ruledBy,ruledViaPrincipal,ruledViaSessionKey,
  ruledViaSessionState,ruledAt,rulingFactId,consumedAt,parkWakeId,withdrawnBy,
  withdrawnReason,withdrawnAt
  """

  @decision_carrier_indexes_ddl """
  CREATE INDEX decision_requests_owner
    ON decision_requests (ownerUserId, status);
  CREATE INDEX decision_requests_key
    ON decision_requests (raiserId, statuteName, actionKey);
  CREATE UNIQUE INDEX decision_requests_one_open
    ON decision_requests (raiserId, statuteName, actionKey)
    WHERE kind = 'statute' AND status = 'open';
  CREATE UNIQUE INDEX decision_requests_effort_generation
    ON decision_requests (assignmentId, effortGeneration) WHERE kind = 'effort';
  CREATE UNIQUE INDEX decision_requests_operator_open
    ON decision_requests (ownerUserId, raiserId, actionKey)
    WHERE kind = 'operator' AND status = 'open';
  CREATE INDEX decision_requests_asked
    ON decision_requests (expecterSessionKey, status) WHERE kind = 'agent';
  """

  @decision_row_version_triggers """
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
  """

  @decision_pre_version_triggers """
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
  """

  @r1_shape "row-driven-r1-v1-019"
  # Composed 019: R1 storage plus the complete Firehose schema suffix.
  @firehose_shape "firehose-r1-v1-019"
  @reparent_shape "session-reparent-v1-019"
  # Artifact durability successor: captured content storage over the reparent shape.
  @durability_shape "artifact-content-v1-019"
  @o2_shape "row-driven-o2-v1-019"
  @o2_pre_liveness_shape "row-driven-o2-pre-liveness-v1-019"
  @shape "row-driven-admission-v1-019"

  @supervision_batch_delivery_previous_trigger """
  CREATE TRIGGER IF NOT EXISTS supervision_lineage_fire_requires_sidecar
  BEFORE UPDATE OF state ON wakes
  WHEN OLD.state = 'pending' AND NEW.state = 'fired'
    AND NEW.consumer = 'prompt'
    AND NEW.origin = 'process:tightbeam'
    AND NEW.assignmentId IS NOT NULL
    AND NEW.reresolve = 'lineage'
    AND (
      NOT EXISTS (
        SELECT 1 FROM supervision_liveness_sidecar s
        WHERE s.wakeId = NEW.wakeId AND s.assignmentId = NEW.assignmentId
          AND s.wakeKind = 'escalation'
          AND (
            (s.controllerOrigin = 'scheduled' AND s.controllerState = 'settled'
             AND s.chargedGeneration > 0)
            OR
            (s.controllerOrigin = 'retirement_elevation' AND s.controllerState = 'settled'
             AND s.chargedGeneration IS NULL)
          )
      )
      OR NOT EXISTS (
        SELECT 1 FROM turns t
        WHERE t.wakeId = NEW.wakeId AND t.assignmentId = NEW.assignmentId
      )
    )
  BEGIN
    SELECT RAISE(ABORT, 'supervision lineage wake requires controller sidecar');
  END
  """
  @supervision_batch_delivery_previous_triggers [
    {
      "supervision_lineage_fire_requires_sidecar",
      @supervision_batch_delivery_previous_trigger
    },
    {
      "supervision_fired_lineage_sidecar_required_delete",
      """
      CREATE TRIGGER IF NOT EXISTS supervision_fired_lineage_sidecar_required_delete
      BEFORE DELETE ON supervision_liveness_sidecar
      WHEN EXISTS (
        SELECT 1 FROM wakes w
        WHERE w.wakeId = OLD.wakeId AND w.assignmentId = OLD.assignmentId
          AND w.state = 'fired' AND w.consumer = 'prompt'
          AND w.origin = 'process:tightbeam' AND w.reresolve = 'lineage'
      )
      BEGIN
        SELECT RAISE(ABORT, 'fired supervision lineage sidecar is required');
      END
      """
    },
    {
      "supervision_fired_lineage_sidecar_identity_immutable",
      """
      CREATE TRIGGER IF NOT EXISTS supervision_fired_lineage_sidecar_identity_immutable
      BEFORE UPDATE OF wakeId, assignmentId, controllerOrigin, wakeKind, controllerState,
                       chargedGeneration
      ON supervision_liveness_sidecar
      WHEN EXISTS (
        SELECT 1 FROM wakes w
        WHERE w.wakeId = OLD.wakeId AND w.assignmentId = OLD.assignmentId
          AND w.state = 'fired' AND w.consumer = 'prompt'
          AND w.origin = 'process:tightbeam' AND w.reresolve = 'lineage'
      )
      BEGIN
        SELECT RAISE(ABORT, 'fired supervision lineage sidecar identity is immutable');
      END
      """
    }
  ]
  @admission_previous_shape "row-driven-coverage-v1-019"
  @admission_pre_liveness_previous_shape "row-driven-coverage-pre-liveness-v1-019"
  @row_driven_coverage_previous_shape "row-driven-waits-v1-019"
  @coverage_pre_liveness_previous_shape "row-driven-waits-pre-liveness-v1-019"
  @pre_liveness_shape "row-driven-admission-pre-liveness-v1-019"
  @pre_liveness_rules_shape "row-driven-rules-pre-liveness-v1-019"
  @pre_liveness_identity_shape "identity-universal-root-render-pre-liveness-v1-019"
  @row_driven_waits_previous_shape "row-driven-rules-v1-019"
  @row_driven_rules_previous_shape "liveness-progress-receipts-v1-019"
  @pi_shape "pi-providers-artifact-content-v1-019"
  @addressed_po_shape "addressed-po-consultation-v1-019"
  # PR31 wrote this stamp before the addressed-PO schema existed. Keep it as
  # an exact predecessor; the composed schema needs its own unambiguous stamp.
  @legacy_cursor_provider_shape "cursor-provider-v1-020"
  @cursor_provider_shape "cursor-provider-addressed-po-v1-020"
  @settlement_shape "stale-turn-settlement-v1-019"
  @terminal_credential_shape "terminal-credential-failure-v1-019"
  @agent_reparent_shape "delivery-owner-reparent-v1-019"
  @artifact_origin_shape "artifact-origin-v1-019"
  @fresh_owner_link_origin_table "schema_bootstrap_origin"
  @fresh_owner_link_origin_ddl """
  CREATE TABLE IF NOT EXISTS #{@fresh_owner_link_origin_table} (
    id INTEGER PRIMARY KEY CHECK(id=1),
    origin TEXT NOT NULL CHECK(origin='fresh'),
    createdAt INTEGER NOT NULL
  );
  """
  @work_item_owner_link_shape "work-item-delivery-owner-v1-019"
  @session_custody_shape "session-custody-v1-0116"
  @assignment_source_replacement_shape "assignment-source-replacement-v1-019"
  @effort_holder_activity_cancellation_shape "effort-holder-activity-cancellation-v1-019"
  @notice_source_payload_shape "notice-source-storage-v1-019"
  @decision_request_row_schema_shape "decision-request-row-schema-v2-019"
  @launch_preparation_boot_shape "launch-preparation-boot-v1-0110"
  @evidence_release_shape "launch-preparation-evidence-v1-0112"
  @session_identity_shape "session-identity-v1-0114"
  @closed_assignment_reconciliation_shape "closed-assignment-cannot-proceed-reconciliation-v1-015"
  @artifact_process_attribution_shape "artifact-process-attribution-v1-015"
  # The 0.1.16 release line stamped artifact process attribution while main
  # stamped session custody, both directly after closed-assignment
  # reconciliation. A database carrying both changes needs its own exact stamp,
  # reachable from either predecessor.
  @session_custody_artifact_process_shape "session-custody-artifact-process-attribution-v1-0117"
  @attest_lifecycle_actor_shape "attest-lifecycle-actor-v1-0117"
  @holder_role_shape "holder-role-provenance-v1-0118"
  @identity_publication_denial_diagnostic_previous_shape @artifact_origin_shape
  @identity_publication_denial_diagnostic_shape "identity-publication-denial-diagnostic-v1-019"
  @supervision_receipt_cancellation_shape "supervision-receipt-cancellation-v1-019"
  @cursor_provider_previous_shape @addressed_po_shape
  @liveness_progress_receipts_previous_shape "identity-universal-root-render-v1-019"
  @cannot_proceed_shape "cannot-proceed-v1-019"
  @artifact_durability_objects ~w(
    artifact_contents
    artifacts_released_requires_content_insert
    artifacts_released_requires_content_update
    artifact_contents_released_immutable
    artifact_contents_released_retained
  )
  @artifact_durability_current_shapes [
    @legacy_cursor_provider_shape,
    @cannot_proceed_shape,
    @addressed_po_shape,
    @pi_shape,
    @durability_shape,
    @cursor_provider_shape,
    @settlement_shape,
    @terminal_credential_shape,
    @agent_reparent_shape,
    @artifact_origin_shape,
    @identity_publication_denial_diagnostic_shape,
    @notice_source_payload_shape,
    @launch_preparation_boot_shape,
    @session_identity_shape,
    @closed_assignment_reconciliation_shape,
    @session_custody_shape,
    @artifact_process_attribution_shape,
    @session_custody_artifact_process_shape,
    @attest_lifecycle_actor_shape,
    @holder_role_shape,
    @evidence_release_shape,
    @decision_request_row_schema_shape,
    @assignment_source_replacement_shape,
    @work_item_owner_link_shape
  ]
  @identity_render_stamp_previous_shape "effort-request-exit-v1-019"
  @effort_request_exit_shape "effort-request-exit-v1-019"
  @effort_request_exit_previous_shape "notice-batching-v1-019"
  @notice_batching_pre_liveness_shape "notice-batching-pre-liveness-v1-019"
  @terminal_decision_shape "terminal-operator-decision-parity-v1"
  @terminal_decision_liveness_shape "terminal-operator-decision-parity-liveness-v1-019"
  @operator_decision_shape "operator-decision-requests-v1"
  @model_identity_shape "model-identity-v1"
  @sessions_indexes_ddl """
  CREATE INDEX sessions_owner ON sessions (ownerUserId, state);
  CREATE UNIQUE INDEX sessions_cli_token ON sessions(cliToken);
  """

  @cursor_session_columns "sessionKey,displayName,kind,orderIndex,isBuiltIn,adopted," <>
                            "ownerUserId,origin,spawnedBy,handle,archetype,overrides," <>
                            "identityName,identityRevision,identityRenderContract," <>
                            "identityGuidanceDigest,cliToken,harness,provider,model," <>
                            "thinkingLevel,modelContext,host,clearedThroughSeq,state,createdAt,updatedAt," <>
                            "mechanicalStatus"
  @cursor_marker_columns "id,kind,principal,subagentRef,sourceEventRef,harness,at,assignmentId"
  # Exact target for the one stamped predecessor. Legacy wakes acquire no
  # classification or batching state: every old row copies with NULL class
  # provenance and false digest/summon flags.
  @notice_batching_wakes_ddl """
  CREATE TABLE wakes_notice_batching_v1 (
    wakeId     TEXT PRIMARY KEY,
    sessionKey TEXT NOT NULL,
    targetRole TEXT,
    origin     TEXT NOT NULL,
    prompt     TEXT,
    consumer   TEXT NOT NULL DEFAULT 'prompt',
    dueAt      INTEGER NOT NULL,
    state      TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending','fired','canceled')),
    createdAt  INTEGER NOT NULL,
    firedAt    INTEGER,
    reresolve  TEXT NULL CHECK (reresolve IN ('lineage')),
    reresolveSeed TEXT NULL,
    reresolveRung INTEGER NULL,
    conditionKind TEXT NULL,
    conditionScope TEXT NULL,
    conditionAfterId INTEGER NULL,
    firedBy TEXT NULL CHECK (firedBy IN ('condition','fallback')),
    creatorSessionKey TEXT NULL,
    rumination INTEGER NOT NULL DEFAULT 0,
    work_item_id TEXT,
    assignmentId TEXT,
    canceledAt INTEGER,
    targetGate INTEGER NOT NULL DEFAULT 1,
    class TEXT,
    classElection TEXT CHECK (classElection IN ('sender','classifier','batcher')),
    deliveryRule TEXT,
    digest INTEGER NOT NULL DEFAULT 0 CHECK (digest IN (0,1)),
    summon INTEGER NOT NULL DEFAULT 0 CHECK (summon IN (0,1)),
    CHECK (consumer != 'prompt' OR prompt IS NOT NULL),
    CHECK ((class IS NULL) = (classElection IS NULL)),
    CHECK (digest = 0 OR class IS NOT NULL)
  );
  """

  # The one predecessor shape this build can migrate. This is deliberately a
  # complete target table, not an ALTER inferred from sqlite_master: the stamp
  # identifies the exact source contract, and this DDL names the exact target.
  # The temporary name also keeps the live request-site audit honest: this is a
  # bulk schema copy, not a new decision request that owes a prompt wake.
  @operator_decision_requests_ddl """
  CREATE TABLE decision_requests_new (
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
  """

  @operator_decision_requests_indexes_ddl """
  CREATE INDEX decision_requests_owner
    ON decision_requests (ownerUserId, status);
  CREATE INDEX decision_requests_key
    ON decision_requests (raiserId, statuteName, actionKey);
  CREATE UNIQUE INDEX decision_requests_one_open
    ON decision_requests (raiserId, statuteName, actionKey)
    WHERE kind = 'statute' AND status = 'open';
  CREATE UNIQUE INDEX decision_requests_effort_generation
    ON decision_requests (assignmentId, effortGeneration) WHERE kind = 'effort';
  CREATE UNIQUE INDEX decision_requests_operator_open
    ON decision_requests (ownerUserId, raiserId, actionKey)
    WHERE kind = 'operator' AND status = 'open';
  """

  @operator_messages_ddl """
  CREATE TABLE messages_new (
    seq                    INTEGER PRIMARY KEY AUTOINCREMENT,
    id                     TEXT NOT NULL UNIQUE,
    sessionKey             TEXT NOT NULL,
    role                   TEXT NOT NULL CHECK (role IN ('user','assistant')),
    content                TEXT NOT NULL,
    timestamp              INTEGER NOT NULL,
    sender                 TEXT,
    deviceId               TEXT,
    clientMessageId        TEXT,
    replyToMessageId       TEXT,
    replyToClientMessageId TEXT,
    llmVisibleMessageId    TEXT NOT NULL,
    attachments            TEXT NOT NULL DEFAULT '[]',
    attentionTier          INTEGER NOT NULL DEFAULT 0,
    messageType            TEXT,
    markerKind             TEXT CHECK (
      markerKind IS NULL OR markerKind IN ('harness-switch','model-retune','session-restart')
    ),
    markerFrom             TEXT,
    markerTo               TEXT,
    CHECK (
      (messageType IS 'marker' AND markerKind IS NOT NULL AND markerFrom IS NOT NULL AND markerTo IS NOT NULL)
      OR
      (messageType IS NOT 'marker' AND markerKind IS NULL AND markerFrom IS NULL AND markerTo IS NULL)
    )
  );
  """

  @operator_messages_indexes_ddl """
  CREATE INDEX messages_session ON messages (sessionKey, seq);
  CREATE UNIQUE INDEX messages_client_dedupe
    ON messages (sessionKey, deviceId, clientMessageId)
    WHERE clientMessageId IS NOT NULL AND deviceId IS NOT NULL;
  """

  # These schema objects are shared by the stamped liveness shapes below.
  @shared_liveness_before_cancellations [
    %{
      type: "table",
      name: "supervision_entitlements",
      sql: """
      CREATE TABLE IF NOT EXISTS supervision_entitlements (
        assignmentId TEXT PRIMARY KEY REFERENCES assignments(id),
        generation INTEGER NOT NULL CHECK (generation > 0),
        dueAt INTEGER,
        state TEXT NOT NULL CHECK (state IN ('armed','claimed','terminus')),
        lastAttemptGeneration INTEGER,
        claimClock INTEGER,
        basisKind TEXT NOT NULL CHECK (basisKind IN (
          'assignment_open','prod_scheduled','escalation_scheduled','policy_denied',
          'progress','no_terminal','parent_retirement','recovery_backfill'
        )),
        basisId TEXT NOT NULL,
        terminusAt INTEGER,
        cause TEXT NOT NULL CHECK (cause IN (
          'assignment_open','progress','deadline','new_terminal','pending_turn','pending_wake',
          'work_blocked','prod_scheduled','escalation_scheduled','policy_denied','no_terminal',
          'terminal_disposition','holder_retired','parent_elevated','terminus',
          'parent_target_retired','recovery_backfill','stale_generation'
        )),
        principal TEXT NOT NULL,
        supervisionIntervalMs INTEGER,
        CHECK (
          (state = 'armed' AND dueAt >= 0 AND supervisionIntervalMs > 0 AND
           claimClock IS NULL AND terminusAt IS NULL)
          OR
          (state = 'claimed' AND dueAt >= 0 AND supervisionIntervalMs > 0 AND
           claimClock >= 0 AND terminusAt IS NULL)
          OR
          (state = 'terminus' AND dueAt IS NULL AND supervisionIntervalMs IS NULL AND
           claimClock IS NULL AND lastAttemptGeneration IS NULL AND terminusAt >= 0)
        ),
        CHECK (
          lastAttemptGeneration IS NULL OR
          (lastAttemptGeneration > 0 AND lastAttemptGeneration <= generation)
        )
      )
      """
    },
    %{
      type: "table",
      name: "supervision_progress_absorptions",
      sql: """
      CREATE TABLE IF NOT EXISTS supervision_progress_absorptions (
        attestId TEXT PRIMARY KEY REFERENCES attests(id),
        assignmentId TEXT NOT NULL REFERENCES assignments(id),
        attestTs INTEGER NOT NULL CHECK (attestTs >= 0),
        generation INTEGER NOT NULL CHECK (generation > 0),
        recoveryBaseline INTEGER NOT NULL CHECK (recoveryBaseline IN (0,1)),
        cause TEXT NOT NULL CHECK (cause IN ('progress','recovery_backfill')),
        principal TEXT NOT NULL,
        CHECK (
          (recoveryBaseline = 0 AND cause = 'progress') OR
          (recoveryBaseline = 1 AND cause = 'recovery_backfill' AND
           principal = 'process:tightbeam')
        )
      )
      """
    },
    %{
      type: "table",
      name: "supervision_liveness_sidecar",
      sql: """
      CREATE TABLE IF NOT EXISTS supervision_liveness_sidecar (
        wakeId TEXT PRIMARY KEY REFERENCES wakes(wakeId),
        assignmentId TEXT NOT NULL REFERENCES assignments(id),
        controllerOrigin TEXT CHECK (controllerOrigin IN ('scheduled','retirement_elevation','holder_continuation')),
        wakeKind TEXT CHECK (wakeKind IN ('prod','escalation')),
        controllerState TEXT CHECK (controllerState IN ('pending','settled')),
        chargedGeneration INTEGER CHECK (chargedGeneration > 0),
        transferEvidenceId TEXT,
        retirementEpoch INTEGER CHECK (retirementEpoch >= 0),
        retiringSessionKey TEXT REFERENCES sessions(sessionKey),
        retirementOutcomeKind TEXT CHECK (
          retirementOutcomeKind IN ('child_rearm','parent_elevation','main_elevation')
        ),
        retirementOutcomeId TEXT,
        retirementTargetSessionKey TEXT REFERENCES sessions(sessionKey),
        retirementCause TEXT CHECK (
          retirementCause IN ('parent_target_retired','legacy_parent_target_retired')
        ),
        retirementPrincipal TEXT,
        retirementActionNeeded INTEGER CHECK (retirementActionNeeded IN (0,1)),
        CHECK (
          (controllerOrigin IS NULL AND wakeKind IS NULL AND controllerState IS NULL AND
           chargedGeneration IS NULL)
          OR
          (controllerOrigin = 'scheduled' AND wakeKind IN ('prod','escalation') AND
           controllerState IN ('pending','settled') AND chargedGeneration > 0)
          OR
          (controllerOrigin = 'retirement_elevation' AND wakeKind = 'escalation' AND
           controllerState = 'settled' AND chargedGeneration IS NULL)
          OR
          (controllerOrigin = 'holder_continuation' AND wakeKind IS NULL AND
           controllerState IN ('pending','settled') AND chargedGeneration IS NULL)
        ),
        CHECK (
          (transferEvidenceId IS NULL AND retirementEpoch IS NULL AND
           retiringSessionKey IS NULL AND retirementOutcomeKind IS NULL AND
           retirementOutcomeId IS NULL AND retirementTargetSessionKey IS NULL AND
           retirementCause IS NULL AND retirementPrincipal IS NULL AND
           retirementActionNeeded IS NULL)
          OR
          (transferEvidenceId IS NOT NULL AND retirementEpoch >= 0 AND
           retiringSessionKey IS NOT NULL AND retirementOutcomeKind IS NOT NULL AND
           retirementOutcomeId IS NOT NULL AND retirementCause IS NOT NULL AND
           retirementPrincipal IS NOT NULL AND retirementActionNeeded IN (0,1) AND
           ((retirementOutcomeKind = 'child_rearm' AND
             retirementTargetSessionKey IS NULL AND retirementActionNeeded = 0)
            OR
            (retirementOutcomeKind = 'parent_elevation' AND
             retirementTargetSessionKey IS NOT NULL AND retirementActionNeeded = 0)
            OR
            (retirementOutcomeKind = 'main_elevation' AND
             retirementTargetSessionKey IS NOT NULL AND retirementActionNeeded = 1)))
        ),
        CHECK (
          retirementCause IS NULL OR retirementCause = 'parent_target_retired' OR
          (retirementCause = 'legacy_parent_target_retired' AND
           retirementOutcomeKind = 'main_elevation' AND
           retirementPrincipal = 'process:tightbeam' AND retirementActionNeeded = 1)
        ),
        CHECK (controllerOrigin IS NOT NULL OR transferEvidenceId IS NOT NULL)
      )
      """
    }
  ]
  @shared_liveness_after_cancellations [
    %{
      type: "table",
      name: "supervision_liveness_epoch",
      sql: """
      CREATE TABLE IF NOT EXISTS supervision_liveness_epoch (
        id INTEGER PRIMARY KEY CHECK (id = 0),
        activatedAt INTEGER NOT NULL CHECK (activatedAt >= 0),
        cause TEXT NOT NULL CHECK (cause = 'schema_activation'),
        principal TEXT NOT NULL CHECK (principal = 'process:tightbeam')
      )
      """
    },
    %{
      type: "index",
      name: "supervision_progress_assignment",
      sql:
        "CREATE INDEX IF NOT EXISTS supervision_progress_assignment ON supervision_progress_absorptions(assignmentId, attestTs, attestId)"
    },
    %{
      type: "index",
      name: "supervision_liveness_assignment",
      sql:
        "CREATE INDEX IF NOT EXISTS supervision_liveness_assignment ON supervision_liveness_sidecar(assignmentId, wakeId)"
    },
    %{
      type: "index",
      name: "supervision_liveness_pending_controller",
      sql:
        "CREATE UNIQUE INDEX IF NOT EXISTS supervision_liveness_pending_controller ON supervision_liveness_sidecar(assignmentId) WHERE controllerState = 'pending' AND controllerOrigin = 'scheduled'"
    },
    %{
      type: "index",
      name: "supervision_liveness_retirement_dedupe",
      sql:
        "CREATE UNIQUE INDEX IF NOT EXISTS supervision_liveness_retirement_dedupe ON supervision_liveness_sidecar(transferEvidenceId, retirementEpoch, retirementCause) WHERE transferEvidenceId IS NOT NULL"
    },
    %{
      type: "index",
      name: "wakes_cancellation_state",
      sql:
        "CREATE UNIQUE INDEX IF NOT EXISTS wakes_cancellation_state ON wakes(wakeId, state, canceledAt)"
    },
    %{
      type: "trigger",
      name: "wake_cancellations_pending_insert",
      sql: """
      CREATE TRIGGER IF NOT EXISTS wake_cancellations_pending_insert
      BEFORE INSERT ON wake_cancellations
      WHEN NOT EXISTS (
        SELECT 1 FROM wakes
        WHERE wakeId = NEW.wakeId AND state = 'pending' AND canceledAt IS NULL
      )
      BEGIN
        SELECT RAISE(ABORT, 'wake cancellation carrier requires a pending wake');
      END
      """
    },
    %{
      type: "trigger",
      name: "wakes_typed_cancellation_required",
      sql: """
      CREATE TRIGGER IF NOT EXISTS wakes_typed_cancellation_required
      BEFORE UPDATE OF state, canceledAt ON wakes
      WHEN NEW.state = 'canceled' AND OLD.state != 'canceled' AND NOT EXISTS (
        SELECT 1 FROM wake_cancellations c
        WHERE c.wakeId = NEW.wakeId AND c.wakeState = NEW.state AND
          c.canceledAt = NEW.canceledAt
      )
      BEGIN
        SELECT RAISE(ABORT, 'pending wake cancellation requires typed provenance');
      END
      """
    },
    %{
      type: "trigger",
      name: "supervision_liveness_retirement_immutable_update",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_liveness_retirement_immutable_update
      BEFORE UPDATE ON supervision_liveness_sidecar
      WHEN OLD.transferEvidenceId IS NOT NULL
      BEGIN
        SELECT RAISE(ABORT, 'supervision retirement outcome is immutable');
      END
      """
    },
    %{
      type: "trigger",
      name: "supervision_liveness_retirement_immutable_delete",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_liveness_retirement_immutable_delete
      BEFORE DELETE ON supervision_liveness_sidecar
      WHEN OLD.transferEvidenceId IS NOT NULL
      BEGIN
        SELECT RAISE(ABORT, 'supervision retirement outcome is immutable');
      END
      """
    }
  ]

  @wake_cancellations_supervision %{
    type: "table",
    name: "wake_cancellations",
    sql: """
    CREATE TABLE IF NOT EXISTS wake_cancellations (
      wakeId TEXT PRIMARY KEY,
      wakeState TEXT NOT NULL DEFAULT 'canceled' CHECK (wakeState = 'canceled'),
      canceledAt INTEGER NOT NULL CHECK (canceledAt >= 0),
      requesterKind TEXT NOT NULL CHECK (requesterKind IN ('user','session','process')),
      requesterId TEXT NOT NULL,
      reasonKind TEXT NOT NULL CHECK (reasonKind IN (
        'requester_withdrew','superseded','obligation_disposed',
        'routing_bracket_satisfied','target_retired','production_unmatched',
        'consumer_unavailable','target_unresolvable'
      )),
      causalSourceKind TEXT NOT NULL CHECK (causalSourceKind IN (
        'verb_call','wake','progress_attest','condition_fact','assignment_transition',
        'work_item_transition','decision_request','monitor_generation','routing_bracket',
        'session_transition','scheduler_delivery'
      )),
      causalSourceId TEXT NOT NULL,
      outcomeKind TEXT NOT NULL CHECK (
        outcomeKind IN ('replacement','disposition','no_replacement')
      ),
      replacementWakeId TEXT REFERENCES wakes(wakeId) DEFERRABLE INITIALLY DEFERRED,
      dispositionKind TEXT CHECK (dispositionKind IN (
        'assignment_transition','work_item_transition',
        'decision_request_transition','monitor_generation_transition'
      )),
      dispositionId TEXT,
      primaryWorkKind TEXT CHECK (primaryWorkKind IN ('assignment','work_item')),
      primaryWorkId TEXT,
      workImpactKind TEXT NOT NULL CHECK (
        workImpactKind IN ('no_linked_work','linked_work_not_open','linked_work_open')
      ),
      livenessTriggerKind TEXT CHECK (livenessTriggerKind IN (
        'supervision_entitlement','supervision_transfer','pending_wake','routing_bracket'
      )),
      livenessTriggerId TEXT,
      actionNeeded INTEGER NOT NULL CHECK (actionNeeded IN (0,1)),
      FOREIGN KEY (wakeId, wakeState, canceledAt)
        REFERENCES wakes(wakeId, state, canceledAt) DEFERRABLE INITIALLY DEFERRED,
      CHECK (
        (workImpactKind = 'no_linked_work' AND primaryWorkKind IS NULL AND
         primaryWorkId IS NULL)
        OR
        (workImpactKind IN ('linked_work_not_open','linked_work_open') AND
         primaryWorkKind IS NOT NULL AND primaryWorkId IS NOT NULL)
      ),
      CHECK (
        (outcomeKind = 'replacement' AND replacementWakeId IS NOT NULL AND
         replacementWakeId != wakeId AND dispositionKind IS NULL AND dispositionId IS NULL AND
         livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
         workImpactKind != 'linked_work_not_open')
        OR
        (outcomeKind = 'disposition' AND replacementWakeId IS NULL AND
         dispositionKind IS NOT NULL AND dispositionId IS NOT NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND
           reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND
           dispositionKind = 'decision_request_transition' AND
           causalSourceId = dispositionId)
          OR
          (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
        OR
        (outcomeKind = 'no_replacement' AND replacementWakeId IS NULL AND
         dispositionKind IS NULL AND dispositionId IS NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
      ),
      CHECK (
        (reasonKind = 'requester_withdrew' AND causalSourceKind = 'verb_call' AND
         outcomeKind = 'no_replacement')
        OR
        (requesterKind = 'process' AND (
          (requesterId = 'tightbeam:wake-scheduler' AND
           ((reasonKind = 'production_unmatched' AND causalSourceKind = 'condition_fact' AND
             outcomeKind = 'no_replacement')
            OR
            (reasonKind IN ('consumer_unavailable','target_unresolvable') AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'no_replacement')))
          OR
          (requesterId = 'tightbeam:work-items' AND
           reasonKind = 'routing_bracket_satisfied' AND
           causalSourceKind IN ('assignment_transition','work_item_transition','routing_bracket') AND
           outcomeKind IN ('replacement','disposition'))
          OR
          (requesterId = 'tightbeam:assignments' AND
           reasonKind = 'obligation_disposed' AND causalSourceKind = 'assignment_transition' AND
           outcomeKind = 'disposition')
          OR
          (requesterId = 'tightbeam:effort-checkin' AND
           ((reasonKind = 'superseded' AND
             causalSourceKind IN ('wake','monitor_generation','decision_request') AND
             outcomeKind = 'replacement')
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind IN ('work_item_transition','decision_request','monitor_generation') AND
             outcomeKind = 'disposition')))
        OR
        (requesterId = 'tightbeam:supervision' AND reasonKind = 'superseded' AND
         causalSourceKind = 'progress_attest' AND outcomeKind = 'no_replacement')
        OR
        -- The batcher consumes exactly one member by naming the digest wake
        -- that replaces it. No other cancellation shape is admitted.
        (requesterId = 'tightbeam:batcher' AND reasonKind = 'superseded' AND
         causalSourceKind = 'wake' AND outcomeKind = 'replacement')
        OR
        (requesterId = 'tightbeam:retirement' AND
           ((reasonKind = 'target_retired' AND causalSourceKind = 'session_transition' AND
             outcomeKind IN ('replacement','no_replacement'))
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')))
        ))
      )
    )
    """
  }

  @supervision_liveness_objects @shared_liveness_before_cancellations ++
                                  [
                                    @wake_cancellations_supervision
                                    | @shared_liveness_after_cancellations
                                  ]

  @supervision_liveness_enforcement_objects [
    %{
      type: "table",
      name: "supervision_liveness_receipt_state",
      sql: """
      CREATE TABLE IF NOT EXISTS supervision_liveness_receipt_state (
        assignmentId TEXT PRIMARY KEY REFERENCES assignments(id),
        artifactCursor INTEGER NOT NULL CHECK (artifactCursor >= 0),
        attestCursor INTEGER NOT NULL CHECK (attestCursor >= 0),
        workItemEventCursor INTEGER NOT NULL CHECK (workItemEventCursor >= 0),
        wakeCursor INTEGER NOT NULL CHECK (wakeCursor >= 0),
        baselineCause TEXT NOT NULL CHECK (baselineCause IN (
          'assignment_open','first_prod','recovery_backfill'
        )),
        baselinePrincipal TEXT NOT NULL
      )
      """
    },
    %{
      type: "table",
      name: "supervision_liveness_receipts",
      sql: """
      CREATE TABLE IF NOT EXISTS supervision_liveness_receipts (
        receiptId INTEGER PRIMARY KEY AUTOINCREMENT,
        assignmentId TEXT NOT NULL REFERENCES assignments(id),
        sourceKind TEXT NOT NULL CHECK (sourceKind IN (
          'artifact','work_item_update','verdict','progress','checkpoint'
        )),
        sourceId TEXT NOT NULL,
        sourceAt INTEGER NOT NULL CHECK (sourceAt >= 0),
        acceptedAt INTEGER NOT NULL CHECK (acceptedAt >= 0),
        generation INTEGER NOT NULL CHECK (generation > 0),
        expiresAt INTEGER CHECK (expiresAt >= 0),
        UNIQUE (assignmentId, sourceKind, sourceId),
        CHECK (
          (sourceKind = 'checkpoint' AND expiresAt > acceptedAt)
          OR
          (sourceKind != 'checkpoint' AND expiresAt IS NULL)
        )
      )
      """
    },
    %{
      type: "index",
      name: "supervision_liveness_receipts_assignment",
      sql:
        "CREATE INDEX IF NOT EXISTS supervision_liveness_receipts_assignment ON supervision_liveness_receipts(assignmentId, receiptId)"
    },
    %{
      type: "table",
      name: "supervision_liveness_checkpoint_bindings",
      sql: """
      CREATE TABLE IF NOT EXISTS supervision_liveness_checkpoint_bindings (
        wakeId TEXT PRIMARY KEY REFERENCES wakes(wakeId),
        assignmentId TEXT NOT NULL REFERENCES assignments(id),
        holderSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
        sourceTurnSeq INTEGER NOT NULL REFERENCES turns(seq),
        boundAt INTEGER NOT NULL CHECK (boundAt >= 0),
        principal TEXT NOT NULL CHECK (principal = 'process:tightbeam')
      )
      """
    },
    %{
      type: "trigger",
      name: "supervision_checkpoint_binding_insert_coherent",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_checkpoint_binding_insert_coherent
      BEFORE INSERT ON supervision_liveness_checkpoint_bindings
      WHEN NOT EXISTS (
        SELECT 1
        FROM wakes w
        JOIN assignments a ON a.id=NEW.assignmentId
        JOIN turns t ON t.seq=NEW.sourceTurnSeq
        JOIN supervision_entitlements e ON e.assignmentId=a.id
        WHERE w.wakeId=NEW.wakeId
          AND w.sessionKey=NEW.holderSessionKey
          AND w.creatorSessionKey=NEW.holderSessionKey
          AND w.consumer='prompt' AND w.state='pending'
          AND w.dueAt > w.createdAt
          AND a.holderKey=NEW.holderSessionKey AND a.state='open'
          AND t.sessionKey=NEW.holderSessionKey AND t.status='running'
          AND t.assignmentId=NEW.assignmentId
          AND e.state IN ('armed','claimed')
      )
      BEGIN
        SELECT RAISE(ABORT, 'supervision checkpoint binding requires a running held assignment');
      END
      """
    },
    %{
      type: "table",
      name: "supervision_liveness_migrations",
      sql: """
      CREATE TABLE IF NOT EXISTS supervision_liveness_migrations (
        migrationId TEXT PRIMARY KEY,
        appliedAt INTEGER NOT NULL,
        affectedRows INTEGER NOT NULL CHECK (affectedRows >= 0),
        cause TEXT NOT NULL,
        principal TEXT NOT NULL
      )
      """
    },
    %{
      type: "trigger",
      name: "supervision_liveness_sidecar_insert_coherent",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_liveness_sidecar_insert_coherent
      BEFORE INSERT ON supervision_liveness_sidecar
      WHEN NOT EXISTS (
        SELECT 1 FROM wakes w
        WHERE w.wakeId=NEW.wakeId AND w.assignmentId=NEW.assignmentId
          AND w.consumer='prompt'
          AND (w.origin='process:tightbeam' OR NEW.controllerOrigin='holder_continuation')
      )
      OR (
        NEW.controllerOrigin IN ('scheduled','retirement_elevation')
        AND NOT EXISTS (
          SELECT 1 FROM wakes w
          WHERE w.wakeId=NEW.wakeId AND w.assignmentId=NEW.assignmentId
            AND w.state='pending' AND w.consumer='prompt'
            AND w.origin='process:tightbeam'
            AND (
              (NEW.wakeKind='prod' AND w.reresolve IS NULL
               AND w.reresolveSeed IS NULL AND w.reresolveRung IS NULL)
              OR
              (NEW.wakeKind='escalation' AND w.reresolve='lineage'
               AND w.reresolveSeed IS NOT NULL AND w.reresolveRung > 0)
            )
        )
      )
      OR (
        NEW.controllerOrigin='holder_continuation'
        AND NOT EXISTS (
          SELECT 1 FROM wakes w
          JOIN assignments a ON a.id=w.assignmentId
          JOIN sessions s ON s.sessionKey=a.holderKey
          WHERE w.wakeId=NEW.wakeId AND w.state='pending' AND a.state='open'
            AND w.obligationRef=a.id AND w.sessionKey=a.holderKey
            AND w.ownerUserId=s.ownerUserId
            AND EXISTS (
              WITH RECURSIVE lineage(sessionKey,spawnedBy) AS (
                SELECT sessionKey,spawnedBy FROM sessions
                  WHERE sessionKey=a.holderKey AND ownerUserId=w.ownerUserId
                UNION
                SELECT ancestor.sessionKey,ancestor.spawnedBy
                  FROM sessions ancestor JOIN lineage child ON ancestor.sessionKey=child.spawnedBy
                  WHERE ancestor.ownerUserId=w.ownerUserId
              )
              SELECT 1 FROM lineage WHERE sessionKey=w.creatorSessionKey
            )
            AND w.waitMode IN ('dependency','after-turn') AND w.prompt IS NOT NULL
            AND (w.originatingTurnSeq IS NULL OR EXISTS (
              SELECT 1 FROM turns t WHERE t.seq=w.originatingTurnSeq
                AND t.sessionKey=w.creatorSessionKey AND t.status='running'
            ))
        )
      )
      BEGIN
        SELECT RAISE(ABORT, 'supervision sidecar requires coherent pending wake');
      END
      """
    },
    %{
      type: "trigger",
      name: "supervision_pending_controller_sidecar_update",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_pending_controller_sidecar_update
      BEFORE UPDATE ON supervision_liveness_sidecar
      WHEN OLD.controllerOrigin='scheduled' AND OLD.controllerState='pending'
        AND EXISTS (
          SELECT 1 FROM wakes w
          WHERE w.wakeId=OLD.wakeId AND w.assignmentId=OLD.assignmentId
            AND w.state='pending'
        )
        AND NOT (
          NEW.wakeId IS OLD.wakeId AND NEW.assignmentId IS OLD.assignmentId
          AND NEW.controllerOrigin IS OLD.controllerOrigin
          AND NEW.wakeKind IS OLD.wakeKind
          AND NEW.chargedGeneration IS OLD.chargedGeneration
          AND NEW.transferEvidenceId IS OLD.transferEvidenceId
          AND NEW.retirementEpoch IS OLD.retirementEpoch
          AND NEW.retiringSessionKey IS OLD.retiringSessionKey
          AND NEW.retirementOutcomeKind IS OLD.retirementOutcomeKind
          AND NEW.retirementOutcomeId IS OLD.retirementOutcomeId
          AND NEW.retirementTargetSessionKey IS OLD.retirementTargetSessionKey
          AND NEW.retirementCause IS OLD.retirementCause
          AND NEW.retirementPrincipal IS OLD.retirementPrincipal
          AND NEW.retirementActionNeeded IS OLD.retirementActionNeeded
          AND NEW.controllerState='settled'
        )
      BEGIN
        SELECT RAISE(ABORT, 'pending supervision controller permits settlement only');
      END
      """
    },
    %{
      type: "trigger",
      name: "supervision_pending_controller_sidecar_delete",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_pending_controller_sidecar_delete
      BEFORE DELETE ON supervision_liveness_sidecar
      WHEN OLD.controllerOrigin='scheduled' AND OLD.controllerState='pending'
        AND EXISTS (
          SELECT 1 FROM wakes w
          WHERE w.wakeId=OLD.wakeId AND w.assignmentId=OLD.assignmentId
            AND w.state='pending'
        )
      BEGIN
        SELECT RAISE(ABORT, 'pending supervision controller sidecar is required');
      END
      """
    },
    %{
      type: "trigger",
      name: "supervision_pending_controller_wake_identity_immutable",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_pending_controller_wake_identity_immutable
      BEFORE UPDATE OF wakeId, sessionKey, origin, consumer, assignmentId,
                       reresolve, reresolveSeed, reresolveRung
      ON wakes
      WHEN OLD.state='pending'
        AND EXISTS (
          SELECT 1 FROM supervision_liveness_sidecar s
          WHERE s.wakeId=OLD.wakeId AND s.assignmentId=OLD.assignmentId
            AND s.controllerOrigin='scheduled' AND s.controllerState='pending'
        )
        AND (
          NEW.wakeId IS NOT OLD.wakeId OR NEW.sessionKey IS NOT OLD.sessionKey
          OR NEW.origin IS NOT OLD.origin OR NEW.consumer IS NOT OLD.consumer
          OR NEW.assignmentId IS NOT OLD.assignmentId
          OR NEW.reresolve IS NOT OLD.reresolve
          OR NEW.reresolveSeed IS NOT OLD.reresolveSeed
          OR NEW.reresolveRung IS NOT OLD.reresolveRung
        )
      BEGIN
        SELECT RAISE(ABORT, 'pending supervision controller wake identity is immutable');
      END
      """
    },
    %{
      type: "trigger",
      name: "supervision_lineage_fire_requires_sidecar",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_lineage_fire_requires_sidecar
      BEFORE UPDATE OF state ON wakes
      WHEN OLD.state = 'pending' AND NEW.state = 'fired'
        AND NEW.consumer = 'prompt'
        AND NEW.origin = 'process:tightbeam'
        AND NEW.assignmentId IS NOT NULL
        AND NEW.reresolve = 'lineage'
        AND (
          NOT EXISTS (
            SELECT 1 FROM supervision_liveness_sidecar s
            WHERE s.wakeId = NEW.wakeId AND s.assignmentId = NEW.assignmentId
              AND s.wakeKind = 'escalation'
              AND (
                (s.controllerOrigin = 'scheduled' AND s.controllerState = 'settled'
                 AND s.chargedGeneration > 0)
                OR
                (s.controllerOrigin = 'retirement_elevation' AND s.controllerState = 'settled'
                 AND s.chargedGeneration IS NULL)
              )
          )
          OR NOT EXISTS (
            SELECT 1 FROM turns t
            WHERE t.wakeId = NEW.wakeId AND t.assignmentId = NEW.assignmentId
            UNION ALL
            SELECT 1 FROM turns t
            JOIN notice_batches b ON b.deliveryWakeId=t.wakeId
            JOIN notice_batch_members m ON m.batchId=b.batchId AND m.state='included'
            JOIN wakes source ON source.wakeId=m.sourceWakeId
            WHERE source.wakeId=NEW.wakeId AND source.assignmentId=NEW.assignmentId
          )
        )
      BEGIN
        SELECT RAISE(ABORT, 'supervision lineage wake requires controller sidecar');
      END
      """
    },
    %{
      type: "trigger",
      name: "supervision_fired_lineage_sidecar_required_delete",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_fired_lineage_sidecar_required_delete
      BEFORE DELETE ON supervision_liveness_sidecar
      WHEN EXISTS (
        SELECT 1 FROM wakes w
        WHERE w.wakeId = OLD.wakeId AND w.assignmentId = OLD.assignmentId
          AND w.state = 'fired' AND w.consumer = 'prompt'
          AND w.origin = 'process:tightbeam' AND w.reresolve = 'lineage'
        UNION ALL
        SELECT 1 FROM notice_batch_members m
        JOIN notice_batches b ON b.batchId=m.batchId AND b.deliveryWakeId=OLD.wakeId
        JOIN wakes w ON w.wakeId=m.sourceWakeId
        WHERE m.state='included' AND w.state='fired' AND w.consumer='prompt'
          AND w.origin='process:tightbeam' AND w.reresolve='lineage'
      )
      BEGIN
        SELECT RAISE(ABORT, 'fired supervision lineage sidecar is required');
      END
      """
    },
    %{
      type: "trigger",
      name: "supervision_fired_lineage_sidecar_identity_immutable",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_fired_lineage_sidecar_identity_immutable
      BEFORE UPDATE OF wakeId, assignmentId, controllerOrigin, wakeKind, controllerState,
                       chargedGeneration
      ON supervision_liveness_sidecar
      WHEN EXISTS (
        SELECT 1 FROM wakes w
        WHERE w.wakeId = OLD.wakeId AND w.assignmentId = OLD.assignmentId
          AND w.state = 'fired' AND w.consumer = 'prompt'
          AND w.origin = 'process:tightbeam' AND w.reresolve = 'lineage'
        UNION ALL
        SELECT 1 FROM notice_batch_members m
        JOIN notice_batches b ON b.batchId=m.batchId AND b.deliveryWakeId=OLD.wakeId
        JOIN wakes w ON w.wakeId=m.sourceWakeId
        WHERE m.state='included' AND w.state='fired' AND w.consumer='prompt'
          AND w.origin='process:tightbeam' AND w.reresolve='lineage'
      )
      BEGIN
        SELECT RAISE(ABORT, 'fired supervision lineage sidecar identity is immutable');
      END
      """
    },
    %{
      type: "trigger",
      name: "supervision_fired_lineage_turn_immutable_update",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_fired_lineage_turn_immutable_update
      BEFORE UPDATE OF seq, sessionKey, wakeId, assignmentId ON turns
      WHEN EXISTS (
        SELECT 1 FROM wakes w
        WHERE w.wakeId = OLD.wakeId AND w.assignmentId = OLD.assignmentId
          AND w.state = 'fired' AND w.consumer = 'prompt'
          AND w.origin = 'process:tightbeam' AND w.reresolve = 'lineage'
      )
        AND (
          NEW.seq IS NOT OLD.seq OR NEW.sessionKey IS NOT OLD.sessionKey
          OR NEW.wakeId IS NOT OLD.wakeId OR NEW.assignmentId IS NOT OLD.assignmentId
        )
      BEGIN
        SELECT RAISE(ABORT, 'fired supervision lineage turn attribution is immutable');
      END
      """
    },
    %{
      type: "trigger",
      name: "supervision_fired_lineage_turn_immutable_delete",
      sql: """
      CREATE TRIGGER IF NOT EXISTS supervision_fired_lineage_turn_immutable_delete
      BEFORE DELETE ON turns
      WHEN EXISTS (
        SELECT 1 FROM wakes w
        WHERE w.wakeId = OLD.wakeId AND w.assignmentId = OLD.assignmentId
          AND w.state = 'fired' AND w.consumer = 'prompt'
          AND w.origin = 'process:tightbeam' AND w.reresolve = 'lineage'
      )
      BEGIN
        SELECT RAISE(ABORT, 'fired supervision lineage turn is required');
      END
      """
    }
  ]

  defmodule ShapeError do
    @moduledoc "A database whose stamped shape this build cannot read or migrate exactly."
    defexception [:message]
  end

  @doc """
  Create every production schema in dependency-safe order.

  Refuses a database this build cannot read. Every `ensure_schema/1` below is
  `CREATE TABLE IF NOT EXISTS`, which is silent about a table that already
  exists in an OLDER shape: it adds no column, so the first query naming one
  dies as an accidental `no such column`, and a column added by hand would be
  worse — `sessions.model` from before the structured identity holds packed
  values like `claude-fable-5[1m]`, which this build would read as a FAMILY.
  A wrong answer, from data that was right when it was written.

  So the shape is STAMPED at creation and CHECKED here, per the house rule: a
  missing or unknown stamp is a refusal and a bug report, never an inference.
  Note the direction — the one existence question below is asked to REFUSE,
  never to deduce a shape and accommodate it. Each migration is selected by an
  exact predecessor stamp; none sniffs stored DDL or infers from a column name.
  """
  # Historical O2 databases may contain typed cancellation rows from the
  # retired review-notice reconciler. Preserve those rows during migration;
  # active code no longer creates or validates new review-remedy cancellations.
  @wake_cancellations_o2 %{
    type: "table",
    name: "wake_cancellations",
    sql: """
    CREATE TABLE IF NOT EXISTS wake_cancellations (
      wakeId TEXT PRIMARY KEY,
      wakeState TEXT NOT NULL DEFAULT 'canceled' CHECK (wakeState = 'canceled'),
      canceledAt INTEGER NOT NULL CHECK (canceledAt >= 0),
      requesterKind TEXT NOT NULL CHECK (requesterKind IN ('user','session','process')),
      requesterId TEXT NOT NULL,
      reasonKind TEXT NOT NULL CHECK (reasonKind IN (
        'requester_withdrew','superseded','obligation_disposed',
        'routing_bracket_satisfied','target_retired','production_unmatched',
        'consumer_unavailable','target_unresolvable'
      )),
      causalSourceKind TEXT NOT NULL CHECK (causalSourceKind IN (
        'verb_call','wake','progress_attest','condition_fact','assignment_transition',
        'work_item_transition','decision_request','monitor_generation','routing_bracket',
        'session_transition','scheduler_delivery'
      )),
      causalSourceId TEXT NOT NULL,
      outcomeKind TEXT NOT NULL CHECK (
        outcomeKind IN ('replacement','disposition','no_replacement')
      ),
      replacementWakeId TEXT REFERENCES wakes(wakeId) DEFERRABLE INITIALLY DEFERRED,
      dispositionKind TEXT CHECK (dispositionKind IN (
        'assignment_transition','work_item_transition',
        'decision_request_transition','monitor_generation_transition'
      )),
      dispositionId TEXT,
      primaryWorkKind TEXT CHECK (primaryWorkKind IN ('assignment','work_item')),
      primaryWorkId TEXT,
      workImpactKind TEXT NOT NULL CHECK (
        workImpactKind IN ('no_linked_work','linked_work_not_open','linked_work_open')
      ),
      livenessTriggerKind TEXT CHECK (livenessTriggerKind IN (
        'supervision_entitlement','supervision_transfer','pending_wake','routing_bracket'
      )),
      livenessTriggerId TEXT,
      actionNeeded INTEGER NOT NULL CHECK (actionNeeded IN (0,1)),
      FOREIGN KEY (wakeId, wakeState, canceledAt)
        REFERENCES wakes(wakeId, state, canceledAt) DEFERRABLE INITIALLY DEFERRED,
      CHECK (
        (workImpactKind = 'no_linked_work' AND primaryWorkKind IS NULL AND
         primaryWorkId IS NULL)
        OR
        (workImpactKind IN ('linked_work_not_open','linked_work_open') AND
         primaryWorkKind IS NOT NULL AND primaryWorkId IS NOT NULL)
      ),
      CHECK (
        (outcomeKind = 'replacement' AND replacementWakeId IS NOT NULL AND
         replacementWakeId != wakeId AND dispositionKind IS NULL AND dispositionId IS NULL AND
         livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
         workImpactKind != 'linked_work_not_open')
        OR
        (outcomeKind = 'disposition' AND replacementWakeId IS NULL AND
         dispositionKind IS NOT NULL AND dispositionId IS NOT NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND
           reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND
           dispositionKind = 'decision_request_transition' AND
           causalSourceId = dispositionId)
          OR
          (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
        OR
        (outcomeKind = 'no_replacement' AND replacementWakeId IS NULL AND
         dispositionKind IS NULL AND dispositionId IS NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND
           livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:rail-remedy' AND
           reasonKind = 'superseded' AND causalSourceKind = 'wake')
     OR
          (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
      ),
      CHECK (
        (reasonKind = 'requester_withdrew' AND causalSourceKind = 'verb_call' AND
         outcomeKind = 'no_replacement')
        OR
        (requesterKind = 'process' AND (
                (requesterId = 'tightbeam:rail-remedy' AND
           ((reasonKind = 'target_unresolvable' AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'replacement')
            OR
            (reasonKind = 'superseded' AND
             causalSourceKind = 'wake' AND outcomeKind = 'no_replacement')))
          OR
    (requesterId = 'tightbeam:wake-scheduler' AND
           ((reasonKind = 'production_unmatched' AND causalSourceKind = 'condition_fact' AND
             outcomeKind = 'no_replacement')
            OR
            (reasonKind IN ('consumer_unavailable','target_unresolvable') AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'no_replacement')))
          OR
          (requesterId = 'tightbeam:work-items' AND
           reasonKind = 'routing_bracket_satisfied' AND
           causalSourceKind IN ('assignment_transition','work_item_transition','routing_bracket') AND
           outcomeKind IN ('replacement','disposition'))
          OR
          (requesterId = 'tightbeam:assignments' AND
           reasonKind = 'obligation_disposed' AND causalSourceKind = 'assignment_transition' AND
           outcomeKind = 'disposition')
          OR
          (requesterId = 'tightbeam:effort-checkin' AND
           ((reasonKind = 'superseded' AND
             causalSourceKind IN ('wake','monitor_generation','decision_request') AND
             outcomeKind = 'replacement')
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind IN ('work_item_transition','decision_request','monitor_generation') AND
             outcomeKind = 'disposition')))
        OR
        (requesterId = 'tightbeam:supervision' AND reasonKind = 'superseded' AND
         causalSourceKind = 'progress_attest' AND outcomeKind = 'no_replacement')
        OR
        -- The batcher consumes exactly one member by naming the digest wake
        -- that replaces it. No other cancellation shape is admitted.
        (requesterId = 'tightbeam:batcher' AND reasonKind = 'superseded' AND
         causalSourceKind = 'wake' AND outcomeKind = 'replacement')
        OR
        (requesterId = 'tightbeam:retirement' AND
           ((reasonKind = 'target_retired' AND causalSourceKind = 'session_transition' AND
             outcomeKind IN ('replacement','no_replacement'))
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')))
        ))
      )
    )
    """
  }

  @o2_liveness_objects @shared_liveness_before_cancellations ++
                         [@wake_cancellations_o2 | @shared_liveness_after_cancellations]

  # The current successor widens only the typed cancellation carrier. Keep the
  # O2 list byte-exact for every historical predecessor and select this list
  # only after the cannot-proceed stamp has landed.
  @wake_cancellations_cannot_proceed %{
    type: "table",
    name: "wake_cancellations",
    sql: """
    CREATE TABLE IF NOT EXISTS wake_cancellations (
      wakeId TEXT PRIMARY KEY,
      wakeState TEXT NOT NULL DEFAULT 'canceled' CHECK (wakeState = 'canceled'),
      canceledAt INTEGER NOT NULL CHECK (canceledAt >= 0),
      requesterKind TEXT NOT NULL CHECK (requesterKind IN ('user','session','process')),
      requesterId TEXT NOT NULL,
      reasonKind TEXT NOT NULL CHECK (reasonKind IN (
        'requester_withdrew','superseded','obligation_disposed','cannot_proceed_released',
        'routing_bracket_satisfied','target_retired','production_unmatched',
        'consumer_unavailable','target_unresolvable'
      )),
      causalSourceKind TEXT NOT NULL CHECK (causalSourceKind IN (
        'verb_call','wake','progress_attest','condition_fact','assignment_transition',
        'work_item_transition','decision_request','monitor_generation','routing_bracket',
        'session_transition','scheduler_delivery'
      )),
      causalSourceId TEXT NOT NULL,
      outcomeKind TEXT NOT NULL CHECK (
        outcomeKind IN ('replacement','disposition','no_replacement')
      ),
      replacementWakeId TEXT REFERENCES wakes(wakeId) DEFERRABLE INITIALLY DEFERRED,
      dispositionKind TEXT CHECK (dispositionKind IN (
        'assignment_transition','work_item_transition',
        'decision_request_transition','monitor_generation_transition'
      )),
      dispositionId TEXT,
      primaryWorkKind TEXT CHECK (primaryWorkKind IN ('assignment','work_item')),
      primaryWorkId TEXT,
      workImpactKind TEXT NOT NULL CHECK (
        workImpactKind IN ('no_linked_work','linked_work_not_open','linked_work_open')
      ),
      livenessTriggerKind TEXT CHECK (livenessTriggerKind IN (
        'supervision_entitlement','supervision_transfer','pending_wake','routing_bracket'
      )),
      livenessTriggerId TEXT,
      actionNeeded INTEGER NOT NULL CHECK (actionNeeded IN (0,1)),
      FOREIGN KEY (wakeId, wakeState, canceledAt)
        REFERENCES wakes(wakeId, state, canceledAt) DEFERRABLE INITIALLY DEFERRED,
      CHECK (
        (workImpactKind = 'no_linked_work' AND primaryWorkKind IS NULL AND
         primaryWorkId IS NULL)
        OR
        (workImpactKind IN ('linked_work_not_open','linked_work_open') AND
         primaryWorkKind IS NOT NULL AND primaryWorkId IS NOT NULL)
      ),
      CHECK (
        (outcomeKind = 'replacement' AND replacementWakeId IS NOT NULL AND
         replacementWakeId != wakeId AND dispositionKind IS NULL AND dispositionId IS NULL AND
         livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
         workImpactKind != 'linked_work_not_open')
        OR
        (outcomeKind = 'disposition' AND replacementWakeId IS NULL AND
         dispositionKind IS NOT NULL AND dispositionId IS NOT NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND
           reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND
           dispositionKind = 'decision_request_transition' AND
           causalSourceId = dispositionId)
          OR
          (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
        OR
        (outcomeKind = 'no_replacement' AND replacementWakeId IS NULL AND
         dispositionKind IS NULL AND dispositionId IS NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND
           livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:rail-remedy' AND
           reasonKind = 'superseded' AND causalSourceKind = 'wake')
     OR
          (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
      ),
      CHECK (
        (reasonKind = 'requester_withdrew' AND causalSourceKind = 'verb_call' AND
         outcomeKind = 'no_replacement')
        OR
        (requesterKind = 'process' AND (
                (requesterId = 'tightbeam:rail-remedy' AND
           ((reasonKind = 'target_unresolvable' AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'replacement')
            OR
            (reasonKind = 'superseded' AND
             causalSourceKind = 'wake' AND outcomeKind = 'no_replacement')))
          OR
    (requesterId = 'tightbeam:wake-scheduler' AND
           ((reasonKind = 'production_unmatched' AND causalSourceKind = 'condition_fact' AND
             outcomeKind = 'no_replacement')
            OR
            (reasonKind IN ('consumer_unavailable','target_unresolvable') AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'no_replacement')))
          OR
          (requesterId = 'tightbeam:work-items' AND
           reasonKind = 'routing_bracket_satisfied' AND
           causalSourceKind IN ('assignment_transition','work_item_transition','routing_bracket') AND
           outcomeKind IN ('replacement','disposition'))
          OR
              (requesterId = 'tightbeam:assignments' AND
         ((reasonKind = 'obligation_disposed' AND
           causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')
          OR
          (reasonKind = 'cannot_proceed_released' AND
           causalSourceKind = 'condition_fact' AND outcomeKind = 'no_replacement')))

          OR
          (requesterId = 'tightbeam:effort-checkin' AND
           ((reasonKind = 'superseded' AND
             causalSourceKind IN ('wake','monitor_generation','decision_request') AND
             outcomeKind = 'replacement')
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind IN ('work_item_transition','decision_request','monitor_generation') AND
             outcomeKind = 'disposition')))
        OR
        (requesterId = 'tightbeam:supervision' AND reasonKind = 'superseded' AND
         causalSourceKind = 'progress_attest' AND outcomeKind = 'no_replacement')
        OR
        -- The batcher consumes exactly one member by naming the digest wake
        -- that replaces it. No other cancellation shape is admitted.
        (requesterId = 'tightbeam:batcher' AND reasonKind = 'superseded' AND
         causalSourceKind = 'wake' AND outcomeKind = 'replacement')
        OR
        (requesterId = 'tightbeam:retirement' AND
           ((reasonKind = 'target_retired' AND causalSourceKind = 'session_transition' AND
             outcomeKind IN ('replacement','no_replacement'))
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')))
        ))
      )
    )
    """
  }

  @cannot_proceed_liveness_objects @shared_liveness_before_cancellations ++
                                     [
                                       @wake_cancellations_cannot_proceed
                                       | @shared_liveness_after_cancellations
                                     ]

  # Receipt-driven controller cancellation names the durable ledger row that
  # superseded the scheduled wake. Preserve the prior liveness DDL for its
  # stamped shape and migrate only from the current 0.1.9 schema.
  @cancellation_epoch_supervision_receipt %{
    type: "table",
    name: "supervision_receipt_cancellation_epoch",
    sql: """
    CREATE TABLE IF NOT EXISTS supervision_receipt_cancellation_epoch (
      id INTEGER PRIMARY KEY CHECK(id = 0),
      shape TEXT NOT NULL CHECK(shape = 'supervision-receipt-cancellation-v1-019'),
      activatedAt INTEGER NOT NULL CHECK(activatedAt >= 0),
      principal TEXT NOT NULL CHECK(principal = 'process:tightbeam')
    )
    """
  }

  @wake_cancellations_supervision_receipt %{
    type: "table",
    name: "wake_cancellations",
    sql: """
    CREATE TABLE IF NOT EXISTS wake_cancellations (
      wakeId TEXT PRIMARY KEY,
      wakeState TEXT NOT NULL DEFAULT 'canceled' CHECK (wakeState = 'canceled'),
      canceledAt INTEGER NOT NULL CHECK (canceledAt >= 0),
      requesterKind TEXT NOT NULL CHECK (requesterKind IN ('user','session','process')),
      requesterId TEXT NOT NULL,
      reasonKind TEXT NOT NULL CHECK (reasonKind IN (
        'requester_withdrew','superseded','obligation_disposed','cannot_proceed_released',
        'routing_bracket_satisfied','target_retired','production_unmatched',
        'consumer_unavailable','target_unresolvable'
      )),
      causalSourceKind TEXT NOT NULL CHECK (causalSourceKind IN (
        'verb_call','wake','progress_attest','condition_fact','assignment_transition',
        'work_item_transition','decision_request','monitor_generation','routing_bracket',
        'session_transition','scheduler_delivery','supervision_receipt'
      )),
      causalSourceId TEXT NOT NULL,
      outcomeKind TEXT NOT NULL CHECK (
        outcomeKind IN ('replacement','disposition','no_replacement')
      ),
      replacementWakeId TEXT REFERENCES wakes(wakeId) DEFERRABLE INITIALLY DEFERRED,
      dispositionKind TEXT CHECK (dispositionKind IN (
        'assignment_transition','work_item_transition',
        'decision_request_transition','monitor_generation_transition'
      )),
      dispositionId TEXT,
      primaryWorkKind TEXT CHECK (primaryWorkKind IN ('assignment','work_item')),
      primaryWorkId TEXT,
      workImpactKind TEXT NOT NULL CHECK (
        workImpactKind IN ('no_linked_work','linked_work_not_open','linked_work_open')
      ),
      livenessTriggerKind TEXT CHECK (livenessTriggerKind IN (
        'supervision_entitlement','supervision_transfer','pending_wake','routing_bracket'
      )),
      livenessTriggerId TEXT,
      actionNeeded INTEGER NOT NULL CHECK (actionNeeded IN (0,1)),
      FOREIGN KEY (wakeId, wakeState, canceledAt)
        REFERENCES wakes(wakeId, state, canceledAt) DEFERRABLE INITIALLY DEFERRED,
      CHECK (
        (workImpactKind = 'no_linked_work' AND primaryWorkKind IS NULL AND
         primaryWorkId IS NULL)
        OR
        (workImpactKind IN ('linked_work_not_open','linked_work_open') AND
         primaryWorkKind IS NOT NULL AND primaryWorkId IS NOT NULL)
      ),
      CHECK (
        (outcomeKind = 'replacement' AND replacementWakeId IS NOT NULL AND
         replacementWakeId != wakeId AND dispositionKind IS NULL AND dispositionId IS NULL AND
         livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
         workImpactKind != 'linked_work_not_open')
        OR
        (outcomeKind = 'disposition' AND replacementWakeId IS NULL AND
         dispositionKind IS NOT NULL AND dispositionId IS NOT NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND
           reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND
           dispositionKind = 'decision_request_transition' AND
           causalSourceId = dispositionId)
          OR
          (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
        OR
        (outcomeKind = 'no_replacement' AND replacementWakeId IS NULL AND
         dispositionKind IS NULL AND dispositionId IS NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND
           livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:rail-remedy' AND
           reasonKind = 'superseded' AND causalSourceKind = 'wake')
     OR
          (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
      ),
      CHECK (
        (reasonKind = 'requester_withdrew' AND causalSourceKind = 'verb_call' AND
         outcomeKind = 'no_replacement')
        OR
        (requesterKind = 'process' AND (
                (requesterId = 'tightbeam:rail-remedy' AND
           ((reasonKind = 'target_unresolvable' AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'replacement')
            OR
            (reasonKind = 'superseded' AND
             causalSourceKind = 'wake' AND outcomeKind = 'no_replacement')))
          OR
    (requesterId = 'tightbeam:wake-scheduler' AND
           ((reasonKind = 'production_unmatched' AND causalSourceKind = 'condition_fact' AND
             outcomeKind = 'no_replacement')
            OR
            (reasonKind IN ('consumer_unavailable','target_unresolvable') AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'no_replacement')))
          OR
          (requesterId = 'tightbeam:work-items' AND
           reasonKind = 'routing_bracket_satisfied' AND
           causalSourceKind IN ('assignment_transition','work_item_transition','routing_bracket') AND
           outcomeKind IN ('replacement','disposition'))
          OR
              (requesterId = 'tightbeam:assignments' AND
         ((reasonKind = 'obligation_disposed' AND
           causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')
          OR
          (reasonKind = 'cannot_proceed_released' AND
           causalSourceKind = 'condition_fact' AND outcomeKind = 'no_replacement')))

          OR
          (requesterId = 'tightbeam:effort-checkin' AND
           ((reasonKind = 'superseded' AND
             causalSourceKind IN ('wake','monitor_generation','decision_request') AND
             outcomeKind = 'replacement')
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind IN ('work_item_transition','decision_request','monitor_generation') AND
             outcomeKind = 'disposition')))
        OR
        (requesterId = 'tightbeam:supervision' AND reasonKind = 'superseded' AND
         causalSourceKind IN ('progress_attest','supervision_receipt') AND outcomeKind = 'no_replacement')
        OR
        -- The batcher consumes exactly one member by naming the digest wake
        -- that replaces it. No other cancellation shape is admitted.
        (requesterId = 'tightbeam:batcher' AND reasonKind = 'superseded' AND
         causalSourceKind = 'wake' AND outcomeKind = 'replacement')
        OR
        (requesterId = 'tightbeam:retirement' AND
           ((reasonKind = 'target_retired' AND causalSourceKind = 'session_transition' AND
             outcomeKind IN ('replacement','no_replacement'))
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')))
        ))
      )
    )
    """
  }

  @supervision_receipt_cancellation_liveness_objects [@cancellation_epoch_supervision_receipt] ++
                                                       @shared_liveness_before_cancellations ++
                                                       [
                                                         @wake_cancellations_supervision_receipt
                                                         | @shared_liveness_after_cancellations
                                                       ]

  # Explicit sender replacement of an unsealed assignment notice is a distinct
  # typed cancellation route. Its caller proves the durable replacement request
  # and exact assignment before this shape admits the cancellation row.
  @wake_cancellations_assignment_source_replacement %{
    type: "table",
    name: "wake_cancellations",
    sql: """
    CREATE TABLE IF NOT EXISTS wake_cancellations (
      wakeId TEXT PRIMARY KEY,
      wakeState TEXT NOT NULL DEFAULT 'canceled' CHECK (wakeState = 'canceled'),
      canceledAt INTEGER NOT NULL CHECK (canceledAt >= 0),
      requesterKind TEXT NOT NULL CHECK (requesterKind IN ('user','session','process')),
      requesterId TEXT NOT NULL,
      reasonKind TEXT NOT NULL CHECK (reasonKind IN (
        'requester_withdrew','superseded','obligation_disposed','cannot_proceed_released',
        'routing_bracket_satisfied','target_retired','production_unmatched',
        'consumer_unavailable','target_unresolvable'
      )),
      causalSourceKind TEXT NOT NULL CHECK (causalSourceKind IN (
        'verb_call','wake','progress_attest','condition_fact','assignment_transition',
        'work_item_transition','decision_request','monitor_generation','routing_bracket',
        'session_transition','scheduler_delivery','supervision_receipt'
      )),
      causalSourceId TEXT NOT NULL,
      outcomeKind TEXT NOT NULL CHECK (
        outcomeKind IN ('replacement','disposition','no_replacement')
      ),
      replacementWakeId TEXT REFERENCES wakes(wakeId) DEFERRABLE INITIALLY DEFERRED,
      dispositionKind TEXT CHECK (dispositionKind IN (
        'assignment_transition','work_item_transition',
        'decision_request_transition','monitor_generation_transition'
      )),
      dispositionId TEXT,
      primaryWorkKind TEXT CHECK (primaryWorkKind IN ('assignment','work_item')),
      primaryWorkId TEXT,
      workImpactKind TEXT NOT NULL CHECK (
        workImpactKind IN ('no_linked_work','linked_work_not_open','linked_work_open')
      ),
      livenessTriggerKind TEXT CHECK (livenessTriggerKind IN (
        'supervision_entitlement','supervision_transfer','pending_wake','routing_bracket'
      )),
      livenessTriggerId TEXT,
      actionNeeded INTEGER NOT NULL CHECK (actionNeeded IN (0,1)),
      FOREIGN KEY (wakeId, wakeState, canceledAt)
        REFERENCES wakes(wakeId, state, canceledAt) DEFERRABLE INITIALLY DEFERRED,
      CHECK (
        (workImpactKind = 'no_linked_work' AND primaryWorkKind IS NULL AND
         primaryWorkId IS NULL)
        OR
        (workImpactKind IN ('linked_work_not_open','linked_work_open') AND
         primaryWorkKind IS NOT NULL AND primaryWorkId IS NOT NULL)
      ),
      CHECK (
        (outcomeKind = 'replacement' AND replacementWakeId IS NOT NULL AND
         replacementWakeId != wakeId AND dispositionKind IS NULL AND dispositionId IS NULL AND
         livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
         workImpactKind != 'linked_work_not_open')
        OR
        (outcomeKind = 'disposition' AND replacementWakeId IS NULL AND
         dispositionKind IS NOT NULL AND dispositionId IS NOT NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND
           reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND
           dispositionKind = 'decision_request_transition' AND
           causalSourceId = dispositionId)
          OR
          (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
        OR
        (outcomeKind = 'no_replacement' AND replacementWakeId IS NULL AND
         dispositionKind IS NULL AND dispositionId IS NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND
           livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:rail-remedy' AND
           reasonKind = 'superseded' AND causalSourceKind = 'wake')
     OR
          (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
      ),
      CHECK (
        (reasonKind = 'requester_withdrew' AND causalSourceKind = 'verb_call' AND
         outcomeKind = 'no_replacement')
        OR
        (requesterKind = 'process' AND (
                (requesterId = 'tightbeam:rail-remedy' AND
           ((reasonKind = 'target_unresolvable' AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'replacement')
            OR
            (reasonKind = 'superseded' AND
             causalSourceKind = 'wake' AND outcomeKind = 'no_replacement')))
          OR
    (requesterId = 'tightbeam:wake-scheduler' AND
           ((reasonKind = 'production_unmatched' AND causalSourceKind = 'condition_fact' AND
             outcomeKind = 'no_replacement')
            OR
            (reasonKind IN ('consumer_unavailable','target_unresolvable') AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'no_replacement')))
          OR
          (requesterId = 'tightbeam:work-items' AND
           reasonKind = 'routing_bracket_satisfied' AND
           causalSourceKind IN ('assignment_transition','work_item_transition','routing_bracket') AND
           outcomeKind IN ('replacement','disposition'))
          OR
              (requesterId = 'tightbeam:assignments' AND
         ((reasonKind = 'obligation_disposed' AND
           causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')
          OR
          (reasonKind = 'cannot_proceed_released' AND
           causalSourceKind = 'condition_fact' AND outcomeKind = 'no_replacement')))

          OR
          (requesterId = 'tightbeam:assignments' AND reasonKind = 'superseded' AND
     causalSourceKind = 'wake' AND outcomeKind = 'replacement')
    OR
    (requesterId = 'tightbeam:effort-checkin' AND
           ((reasonKind = 'superseded' AND
             causalSourceKind IN ('wake','monitor_generation','decision_request') AND
             outcomeKind = 'replacement')
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind IN ('work_item_transition','decision_request','monitor_generation') AND
             outcomeKind = 'disposition')))
        OR
        (requesterId = 'tightbeam:supervision' AND reasonKind = 'superseded' AND
         causalSourceKind IN ('progress_attest','supervision_receipt') AND outcomeKind = 'no_replacement')
        OR
        -- The batcher consumes exactly one member by naming the digest wake
        -- that replaces it. No other cancellation shape is admitted.
        (requesterId = 'tightbeam:batcher' AND reasonKind = 'superseded' AND
         causalSourceKind = 'wake' AND outcomeKind = 'replacement')
        OR
        (requesterId = 'tightbeam:retirement' AND
           ((reasonKind = 'target_retired' AND causalSourceKind = 'session_transition' AND
             outcomeKind IN ('replacement','no_replacement'))
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')))
        ))
      )
    )
    """
  }

  @assignment_source_replacement_liveness_objects [@cancellation_epoch_supervision_receipt] ++
                                                    @shared_liveness_before_cancellations ++
                                                    [
                                                      @wake_cancellations_assignment_source_replacement
                                                      | @shared_liveness_after_cancellations
                                                    ]

  # A current holder's progress attest clears its pending effort prod directly;
  # no later liveness action is owed for that exact source event. Keep the
  # earlier stamped cancellation DDL byte-exact and migrate this narrow route
  # behind its own activation marker.
  @cancellation_epoch_effort_holder_activity %{
    type: "table",
    name: "effort_holder_activity_cancellation_epoch",
    sql: """
    CREATE TABLE IF NOT EXISTS effort_holder_activity_cancellation_epoch (
      id INTEGER PRIMARY KEY CHECK(id = 0),
      shape TEXT NOT NULL CHECK(shape = 'effort-holder-activity-cancellation-v1-019'),
      activatedAt INTEGER NOT NULL CHECK(activatedAt >= 0),
      principal TEXT NOT NULL CHECK(principal = 'process:tightbeam')
    )
    """
  }

  @wake_cancellations_effort_holder_activity %{
    type: "table",
    name: "wake_cancellations",
    sql: """
    CREATE TABLE IF NOT EXISTS wake_cancellations (
      wakeId TEXT PRIMARY KEY,
      wakeState TEXT NOT NULL DEFAULT 'canceled' CHECK (wakeState = 'canceled'),
      canceledAt INTEGER NOT NULL CHECK (canceledAt >= 0),
      requesterKind TEXT NOT NULL CHECK (requesterKind IN ('user','session','process')),
      requesterId TEXT NOT NULL,
      reasonKind TEXT NOT NULL CHECK (reasonKind IN (
        'requester_withdrew','superseded','obligation_disposed','cannot_proceed_released',
        'routing_bracket_satisfied','target_retired','production_unmatched',
        'consumer_unavailable','target_unresolvable','condition_cleared'
      )),
      causalSourceKind TEXT NOT NULL CHECK (causalSourceKind IN (
        'verb_call','wake','progress_attest','condition_fact','assignment_transition',
        'work_item_transition','decision_request','monitor_generation','routing_bracket',
        'session_transition','scheduler_delivery','sentinel_transition','harness_health_transition','supervision_receipt'
      )),
      causalSourceId TEXT NOT NULL,
      outcomeKind TEXT NOT NULL CHECK (
        outcomeKind IN ('replacement','disposition','no_replacement')
      ),
      replacementWakeId TEXT REFERENCES wakes(wakeId) DEFERRABLE INITIALLY DEFERRED,
      dispositionKind TEXT CHECK (dispositionKind IN (
        'assignment_transition','work_item_transition',
        'decision_request_transition','monitor_generation_transition'
      )),
      dispositionId TEXT,
      primaryWorkKind TEXT CHECK (primaryWorkKind IN ('assignment','work_item')),
      primaryWorkId TEXT,
      workImpactKind TEXT NOT NULL CHECK (
        workImpactKind IN ('no_linked_work','linked_work_not_open','linked_work_open')
      ),
      livenessTriggerKind TEXT CHECK (livenessTriggerKind IN (
        'supervision_entitlement','supervision_transfer','pending_wake','routing_bracket'
      )),
      livenessTriggerId TEXT,
      actionNeeded INTEGER NOT NULL CHECK (actionNeeded IN (0,1)),
      FOREIGN KEY (wakeId, wakeState, canceledAt)
        REFERENCES wakes(wakeId, state, canceledAt) DEFERRABLE INITIALLY DEFERRED,
      CHECK (
        (workImpactKind = 'no_linked_work' AND primaryWorkKind IS NULL AND
         primaryWorkId IS NULL)
        OR
        (workImpactKind IN ('linked_work_not_open','linked_work_open') AND
         primaryWorkKind IS NOT NULL AND primaryWorkId IS NOT NULL)
      ),
      CHECK (
        (outcomeKind = 'replacement' AND replacementWakeId IS NOT NULL AND
         replacementWakeId != wakeId AND dispositionKind IS NULL AND dispositionId IS NULL AND
         livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
         workImpactKind != 'linked_work_not_open')
        OR
        (outcomeKind = 'disposition' AND replacementWakeId IS NULL AND
         dispositionKind IS NOT NULL AND dispositionId IS NOT NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND
           reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND
           dispositionKind = 'decision_request_transition' AND
           causalSourceId = dispositionId)
          OR
            (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:assignments' AND reasonKind = 'obligation_disposed' AND
       causalSourceKind = 'assignment_transition' AND dispositionKind = 'assignment_transition' AND
       causalSourceId = dispositionId)
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:escalation' AND reasonKind = 'obligation_disposed' AND
       causalSourceKind = 'decision_request' AND dispositionKind = 'decision_request_transition' AND
       causalSourceId = dispositionId)
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:retirement' AND reasonKind = 'obligation_disposed' AND
       causalSourceKind = 'assignment_transition' AND dispositionKind = 'assignment_transition' AND
       causalSourceId = dispositionId)
      OR
    (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
        OR
        (outcomeKind = 'no_replacement' AND replacementWakeId IS NULL AND
         dispositionKind IS NULL AND dispositionId IS NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND
           livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:rail-remedy' AND
           reasonKind = 'superseded' AND causalSourceKind = 'wake')
     OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND reasonKind = 'superseded' AND causalSourceKind = 'progress_attest') OR
                  (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:retirement' AND reasonKind = 'target_retired' AND
       causalSourceKind = 'session_transition')
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:assignments' AND reasonKind = 'cannot_proceed_released' AND
       causalSourceKind = 'condition_fact')
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:sentinel-supervisor' AND reasonKind = 'condition_cleared' AND
       causalSourceKind = 'sentinel_transition')
      OR
    (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
      ),
      CHECK (
        (reasonKind = 'requester_withdrew' AND causalSourceKind = 'verb_call' AND
         outcomeKind = 'no_replacement')
        OR
        (requesterKind = 'process' AND (
                (requesterId = 'tightbeam:rail-remedy' AND
           ((reasonKind = 'target_unresolvable' AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'replacement')
            OR
            (reasonKind = 'superseded' AND
             causalSourceKind = 'wake' AND outcomeKind = 'no_replacement')))
          OR
    (requesterId = 'tightbeam:wake-scheduler' AND
           ((reasonKind = 'production_unmatched' AND causalSourceKind = 'condition_fact' AND
             outcomeKind = 'no_replacement')
            OR
            (reasonKind IN ('consumer_unavailable','target_unresolvable') AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'no_replacement')))
          OR
          (requesterId = 'tightbeam:work-items' AND
           reasonKind = 'routing_bracket_satisfied' AND
           causalSourceKind IN ('assignment_transition','work_item_transition','routing_bracket') AND
           outcomeKind IN ('replacement','disposition'))
          OR
              (requesterId = 'tightbeam:assignments' AND
         ((reasonKind = 'obligation_disposed' AND
           causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')
          OR
          (reasonKind = 'cannot_proceed_released' AND
           causalSourceKind = 'condition_fact' AND outcomeKind = 'no_replacement')))

          OR
          (requesterId = 'tightbeam:assignments' AND reasonKind = 'superseded' AND
     causalSourceKind = 'wake' AND outcomeKind = 'replacement')
    OR
    (requesterId = 'tightbeam:effort-checkin' AND
           ((reasonKind = 'superseded' AND
             causalSourceKind IN ('wake','monitor_generation','decision_request') AND
             outcomeKind = 'replacement')
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind IN ('work_item_transition','decision_request','monitor_generation') AND
             outcomeKind = 'disposition')))
        OR
        (requesterId = 'tightbeam:effort-checkin' AND reasonKind = 'superseded' AND
         causalSourceKind = 'progress_attest' AND outcomeKind = 'no_replacement')
        OR
        (requesterId = 'tightbeam:escalation' AND reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND outcomeKind = 'disposition')
        OR
        (requesterId = 'tightbeam:sentinel-supervisor' AND reasonKind = 'condition_cleared' AND causalSourceKind = 'sentinel_transition' AND outcomeKind = 'no_replacement')
        OR
        (requesterId = 'tightbeam:harness-health' AND reasonKind = 'condition_cleared' AND causalSourceKind = 'harness_health_transition' AND outcomeKind = 'no_replacement')
        OR
        (requesterId = 'tightbeam:supervision' AND reasonKind = 'superseded' AND
         causalSourceKind IN ('progress_attest','supervision_receipt') AND outcomeKind = 'no_replacement')
        OR
        -- The batcher consumes exactly one member by naming the digest wake
        -- that replaces it. No other cancellation shape is admitted.
        (requesterId = 'tightbeam:batcher' AND reasonKind = 'superseded' AND
         causalSourceKind = 'wake' AND outcomeKind = 'replacement')
        OR
        (requesterId = 'tightbeam:retirement' AND
           ((reasonKind = 'target_retired' AND causalSourceKind = 'session_transition' AND
             outcomeKind IN ('replacement','no_replacement'))
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')))
        ))
      )
    )
    """
  }

  @effort_holder_activity_cancellation_objects [
                                                 @cancellation_epoch_effort_holder_activity,
                                                 @cancellation_epoch_supervision_receipt
                                               ] ++
                                                 @shared_liveness_before_cancellations ++
                                                 [
                                                   @wake_cancellations_effort_holder_activity
                                                   | @shared_liveness_after_cancellations
                                                 ]

  # Pending elected notices may be withdrawn when their rail no longer matches.
  # Only the requester carrier changes; linked-work liveness checks stay intact.
  @row_reaction_cancellation_migration "row-reaction-cancellation/v1"

  @wake_cancellations_row_reaction %{
    type: "table",
    name: "wake_cancellations",
    sql: """
    CREATE TABLE IF NOT EXISTS wake_cancellations (
      wakeId TEXT PRIMARY KEY,
      wakeState TEXT NOT NULL DEFAULT 'canceled' CHECK (wakeState = 'canceled'),
      canceledAt INTEGER NOT NULL CHECK (canceledAt >= 0),
      requesterKind TEXT NOT NULL CHECK (requesterKind IN ('user','session','process')),
      requesterId TEXT NOT NULL,
      reasonKind TEXT NOT NULL CHECK (reasonKind IN (
        'requester_withdrew','superseded','obligation_disposed','cannot_proceed_released',
        'routing_bracket_satisfied','target_retired','production_unmatched',
        'consumer_unavailable','target_unresolvable','condition_cleared'
      )),
      causalSourceKind TEXT NOT NULL CHECK (causalSourceKind IN (
        'verb_call','wake','progress_attest','condition_fact','assignment_transition',
        'work_item_transition','decision_request','monitor_generation','routing_bracket',
        'session_transition','scheduler_delivery','sentinel_transition','harness_health_transition','supervision_receipt'
      )),
      causalSourceId TEXT NOT NULL,
      outcomeKind TEXT NOT NULL CHECK (
        outcomeKind IN ('replacement','disposition','no_replacement')
      ),
      replacementWakeId TEXT REFERENCES wakes(wakeId) DEFERRABLE INITIALLY DEFERRED,
      dispositionKind TEXT CHECK (dispositionKind IN (
        'assignment_transition','work_item_transition',
        'decision_request_transition','monitor_generation_transition'
      )),
      dispositionId TEXT,
      primaryWorkKind TEXT CHECK (primaryWorkKind IN ('assignment','work_item')),
      primaryWorkId TEXT,
      workImpactKind TEXT NOT NULL CHECK (
        workImpactKind IN ('no_linked_work','linked_work_not_open','linked_work_open')
      ),
      livenessTriggerKind TEXT CHECK (livenessTriggerKind IN (
        'supervision_entitlement','supervision_transfer','pending_wake','routing_bracket'
      )),
      livenessTriggerId TEXT,
      actionNeeded INTEGER NOT NULL CHECK (actionNeeded IN (0,1)),
      FOREIGN KEY (wakeId, wakeState, canceledAt)
        REFERENCES wakes(wakeId, state, canceledAt) DEFERRABLE INITIALLY DEFERRED,
      CHECK (
        (workImpactKind = 'no_linked_work' AND primaryWorkKind IS NULL AND
         primaryWorkId IS NULL)
        OR
        (workImpactKind IN ('linked_work_not_open','linked_work_open') AND
         primaryWorkKind IS NOT NULL AND primaryWorkId IS NOT NULL)
      ),
      CHECK (
        (outcomeKind = 'replacement' AND replacementWakeId IS NOT NULL AND
         replacementWakeId != wakeId AND dispositionKind IS NULL AND dispositionId IS NULL AND
         livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
         workImpactKind != 'linked_work_not_open')
        OR
        (outcomeKind = 'disposition' AND replacementWakeId IS NULL AND
         dispositionKind IS NOT NULL AND dispositionId IS NOT NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND
           reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND
           dispositionKind = 'decision_request_transition' AND
           causalSourceId = dispositionId)
          OR
            (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:assignments' AND reasonKind = 'obligation_disposed' AND
       causalSourceKind = 'assignment_transition' AND dispositionKind = 'assignment_transition' AND
       causalSourceId = dispositionId)
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:escalation' AND reasonKind = 'obligation_disposed' AND
       causalSourceKind = 'decision_request' AND dispositionKind = 'decision_request_transition' AND
       causalSourceId = dispositionId)
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:retirement' AND reasonKind = 'obligation_disposed' AND
       causalSourceKind = 'assignment_transition' AND dispositionKind = 'assignment_transition' AND
       causalSourceId = dispositionId)
      OR
    (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
        OR
        (outcomeKind = 'no_replacement' AND replacementWakeId IS NULL AND
         dispositionKind IS NULL AND dispositionId IS NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND
           livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:rail-remedy' AND
           reasonKind = 'superseded' AND causalSourceKind = 'wake')
     OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND reasonKind = 'superseded' AND causalSourceKind = 'progress_attest') OR
                  (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:retirement' AND reasonKind = 'target_retired' AND
       causalSourceKind = 'session_transition')
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:assignments' AND reasonKind = 'cannot_proceed_released' AND
       causalSourceKind = 'condition_fact')
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:sentinel-supervisor' AND reasonKind = 'condition_cleared' AND
       causalSourceKind = 'sentinel_transition')
      OR
    (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
      ),
      CHECK (
        (reasonKind = 'requester_withdrew' AND causalSourceKind = 'verb_call' AND
         outcomeKind = 'no_replacement')
        OR
        (requesterKind = 'process' AND (
                (requesterId = 'tightbeam:rail-remedy' AND
           ((reasonKind = 'target_unresolvable' AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'replacement')
            OR
            (reasonKind = 'superseded' AND
             causalSourceKind = 'wake' AND outcomeKind = 'no_replacement')))
          OR
    (requesterId = 'tightbeam:wake-scheduler' AND
           ((reasonKind = 'production_unmatched' AND causalSourceKind = 'condition_fact' AND
             outcomeKind = 'no_replacement')
            OR
            (reasonKind IN ('consumer_unavailable','target_unresolvable') AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'no_replacement')))
          OR
          (requesterId = 'tightbeam:work-items' AND
           reasonKind = 'routing_bracket_satisfied' AND
           causalSourceKind IN ('assignment_transition','work_item_transition','routing_bracket') AND
           outcomeKind IN ('replacement','disposition'))
          OR
              (requesterId = 'tightbeam:assignments' AND
         ((reasonKind = 'obligation_disposed' AND
           causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')
          OR
          (reasonKind = 'cannot_proceed_released' AND
           causalSourceKind = 'condition_fact' AND outcomeKind = 'no_replacement')))

          OR
          (requesterId = 'tightbeam:assignments' AND reasonKind = 'superseded' AND
     causalSourceKind = 'wake' AND outcomeKind = 'replacement')
    OR
    (requesterId = 'tightbeam:effort-checkin' AND
           ((reasonKind = 'superseded' AND
             causalSourceKind IN ('wake','monitor_generation','decision_request') AND
             outcomeKind = 'replacement')
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind IN ('work_item_transition','decision_request','monitor_generation') AND
             outcomeKind = 'disposition')))
        OR
        (requesterId = 'tightbeam:effort-checkin' AND reasonKind = 'superseded' AND
         causalSourceKind = 'progress_attest' AND outcomeKind = 'no_replacement')
        OR
        (requesterId = 'tightbeam:escalation' AND reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND outcomeKind = 'disposition')
        OR
        (requesterId = 'tightbeam:sentinel-supervisor' AND reasonKind = 'condition_cleared' AND causalSourceKind = 'sentinel_transition' AND outcomeKind = 'no_replacement')
        OR
        (requesterId = 'tightbeam:harness-health' AND reasonKind = 'condition_cleared' AND causalSourceKind = 'harness_health_transition' AND outcomeKind = 'no_replacement')
        OR
        (requesterId = 'tightbeam:row-reactions' AND reasonKind = 'superseded' AND causalSourceKind = 'wake' AND outcomeKind = 'no_replacement')
     OR
     (requesterId = 'tightbeam:supervision' AND reasonKind = 'superseded' AND
         causalSourceKind IN ('progress_attest','supervision_receipt') AND outcomeKind = 'no_replacement')
        OR
        -- The batcher consumes exactly one member by naming the digest wake
        -- that replaces it. No other cancellation shape is admitted.
        (requesterId = 'tightbeam:batcher' AND reasonKind = 'superseded' AND
         causalSourceKind = 'wake' AND outcomeKind = 'replacement')
        OR
        (requesterId = 'tightbeam:retirement' AND
           ((reasonKind = 'target_retired' AND causalSourceKind = 'session_transition' AND
             outcomeKind IN ('replacement','no_replacement'))
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')))
        ))
      )
    )
    """
  }

  @row_reaction_cancellation_objects [
                                       @cancellation_epoch_effort_holder_activity,
                                       @cancellation_epoch_supervision_receipt
                                     ] ++
                                       @shared_liveness_before_cancellations ++
                                       [
                                         @wake_cancellations_row_reaction
                                         | @shared_liveness_after_cancellations
                                       ]

  @retirement_cancellation_migration "retirement-continuation-cancellation/v1"

  @wake_cancellations_retirement %{
    type: "table",
    name: "wake_cancellations",
    sql: """
    CREATE TABLE IF NOT EXISTS wake_cancellations (
      wakeId TEXT PRIMARY KEY,
      wakeState TEXT NOT NULL DEFAULT 'canceled' CHECK (wakeState = 'canceled'),
      canceledAt INTEGER NOT NULL CHECK (canceledAt >= 0),
      requesterKind TEXT NOT NULL CHECK (requesterKind IN ('user','session','process')),
      requesterId TEXT NOT NULL,
      reasonKind TEXT NOT NULL CHECK (reasonKind IN (
        'requester_withdrew','superseded','obligation_disposed','cannot_proceed_released',
        'routing_bracket_satisfied','target_retired','production_unmatched',
        'consumer_unavailable','target_unresolvable','condition_cleared'
      )),
      causalSourceKind TEXT NOT NULL CHECK (causalSourceKind IN (
        'verb_call','wake','progress_attest','condition_fact','assignment_transition',
        'work_item_transition','decision_request','monitor_generation','routing_bracket',
        'session_transition','scheduler_delivery','retirement_transition','sentinel_transition','harness_health_transition','supervision_receipt'
      )),
      causalSourceId TEXT NOT NULL,
      outcomeKind TEXT NOT NULL CHECK (
        outcomeKind IN ('replacement','disposition','no_replacement')
      ),
      replacementWakeId TEXT REFERENCES wakes(wakeId) DEFERRABLE INITIALLY DEFERRED,
      dispositionKind TEXT CHECK (dispositionKind IN (
        'assignment_transition','work_item_transition',
        'decision_request_transition','monitor_generation_transition','retirement_transition'
      )),
      dispositionId TEXT,
      primaryWorkKind TEXT CHECK (primaryWorkKind IN ('assignment','work_item')),
      primaryWorkId TEXT,
      workImpactKind TEXT NOT NULL CHECK (
        workImpactKind IN ('no_linked_work','linked_work_not_open','linked_work_open')
      ),
      livenessTriggerKind TEXT CHECK (livenessTriggerKind IN (
        'supervision_entitlement','supervision_transfer','pending_wake','routing_bracket'
      )),
      livenessTriggerId TEXT,
      actionNeeded INTEGER NOT NULL CHECK (actionNeeded IN (0,1)),
      FOREIGN KEY (wakeId, wakeState, canceledAt)
        REFERENCES wakes(wakeId, state, canceledAt) DEFERRABLE INITIALLY DEFERRED,
      CHECK (
        (workImpactKind = 'no_linked_work' AND primaryWorkKind IS NULL AND
         primaryWorkId IS NULL)
        OR
        (workImpactKind IN ('linked_work_not_open','linked_work_open') AND
         primaryWorkKind IS NOT NULL AND primaryWorkId IS NOT NULL)
      ),
      CHECK (
        (outcomeKind = 'replacement' AND replacementWakeId IS NOT NULL AND
         replacementWakeId != wakeId AND dispositionKind IS NULL AND dispositionId IS NULL AND
         livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
         workImpactKind != 'linked_work_not_open')
        OR
        (outcomeKind = 'disposition' AND replacementWakeId IS NULL AND
         dispositionKind IS NOT NULL AND dispositionId IS NOT NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND
           reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND
           dispositionKind = 'decision_request_transition' AND
           causalSourceId = dispositionId)
          OR
            (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:assignments' AND reasonKind = 'obligation_disposed' AND
       causalSourceKind = 'assignment_transition' AND dispositionKind = 'assignment_transition' AND
       causalSourceId = dispositionId)
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:escalation' AND reasonKind = 'obligation_disposed' AND
       causalSourceKind = 'decision_request' AND dispositionKind = 'decision_request_transition' AND
       causalSourceId = dispositionId)
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:retirement' AND reasonKind = 'obligation_disposed' AND
       causalSourceKind = 'assignment_transition' AND dispositionKind = 'assignment_transition' AND
       causalSourceId = dispositionId)
      OR
    (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
        OR
        (outcomeKind = 'no_replacement' AND replacementWakeId IS NULL AND
         dispositionKind IS NULL AND dispositionId IS NULL AND
         ((workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NOT NULL AND
           livenessTriggerId IS NOT NULL AND actionNeeded = 1)
          OR
          (workImpactKind = 'linked_work_open' AND
           livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND
           requesterKind = 'process' AND requesterId = 'tightbeam:rail-remedy' AND
           reasonKind = 'superseded' AND causalSourceKind = 'wake')
     OR
          (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND requesterId = 'tightbeam:effort-checkin' AND reasonKind = 'superseded' AND causalSourceKind = 'progress_attest') OR
                  (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:retirement' AND reasonKind = 'target_retired' AND
       causalSourceKind = 'session_transition')
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:assignments' AND reasonKind = 'cannot_proceed_released' AND
       causalSourceKind = 'condition_fact')
      OR
      (workImpactKind = 'linked_work_open' AND livenessTriggerKind IS NULL AND
       livenessTriggerId IS NULL AND actionNeeded = 0 AND requesterKind = 'process' AND
       requesterId = 'tightbeam:sentinel-supervisor' AND reasonKind = 'condition_cleared' AND
       causalSourceKind = 'sentinel_transition')
      OR
    (workImpactKind != 'linked_work_open' AND livenessTriggerKind IS NULL AND
           livenessTriggerId IS NULL AND actionNeeded = 0)))
      ),
      CHECK (
        (reasonKind = 'requester_withdrew' AND causalSourceKind = 'verb_call' AND
         outcomeKind = 'no_replacement')
        OR
        (requesterKind = 'process' AND (
                (requesterId = 'tightbeam:rail-remedy' AND
           ((reasonKind = 'target_unresolvable' AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'replacement')
            OR
            (reasonKind = 'superseded' AND
             causalSourceKind = 'wake' AND outcomeKind = 'no_replacement')))
          OR
    (requesterId = 'tightbeam:wake-scheduler' AND
           ((reasonKind = 'production_unmatched' AND causalSourceKind = 'condition_fact' AND
             outcomeKind = 'no_replacement')
            OR
            (reasonKind IN ('consumer_unavailable','target_unresolvable') AND
             causalSourceKind = 'scheduler_delivery' AND outcomeKind = 'no_replacement')))
          OR
          (requesterId = 'tightbeam:work-items' AND
           reasonKind = 'routing_bracket_satisfied' AND
           causalSourceKind IN ('assignment_transition','work_item_transition','routing_bracket') AND
           outcomeKind IN ('replacement','disposition'))
          OR
              (requesterId = 'tightbeam:assignments' AND
         ((reasonKind = 'obligation_disposed' AND
           causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')
          OR
          (reasonKind = 'cannot_proceed_released' AND
           causalSourceKind = 'condition_fact' AND outcomeKind = 'no_replacement')))

          OR
          (requesterId = 'tightbeam:assignments' AND reasonKind = 'superseded' AND
     causalSourceKind = 'wake' AND outcomeKind = 'replacement')
    OR
    (requesterId = 'tightbeam:effort-checkin' AND
           ((reasonKind = 'superseded' AND
             causalSourceKind IN ('wake','monitor_generation','decision_request') AND
             outcomeKind = 'replacement')
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind IN ('work_item_transition','decision_request','monitor_generation') AND
             outcomeKind = 'disposition')))
        OR
        (requesterId = 'tightbeam:effort-checkin' AND reasonKind = 'superseded' AND
         causalSourceKind = 'progress_attest' AND outcomeKind = 'no_replacement')
        OR
        (requesterId = 'tightbeam:escalation' AND reasonKind = 'obligation_disposed' AND causalSourceKind = 'decision_request' AND outcomeKind = 'disposition')
        OR
        (requesterId = 'tightbeam:sentinel-supervisor' AND reasonKind = 'condition_cleared' AND causalSourceKind = 'sentinel_transition' AND outcomeKind = 'no_replacement')
        OR
        (requesterId = 'tightbeam:harness-health' AND reasonKind = 'condition_cleared' AND causalSourceKind = 'harness_health_transition' AND outcomeKind = 'no_replacement')
        OR
        (requesterId = 'tightbeam:row-reactions' AND reasonKind = 'superseded' AND causalSourceKind = 'wake' AND outcomeKind = 'no_replacement')
     OR
     (requesterId = 'tightbeam:supervision' AND reasonKind = 'superseded' AND
         causalSourceKind IN ('progress_attest','supervision_receipt') AND outcomeKind = 'no_replacement')
        OR
        -- The batcher consumes exactly one member by naming the digest wake
        -- that replaces it. No other cancellation shape is admitted.
        (requesterId = 'tightbeam:batcher' AND reasonKind = 'superseded' AND
         causalSourceKind = 'wake' AND outcomeKind = 'replacement')
        OR
        (requesterId = 'tightbeam:retirement' AND reasonKind = 'obligation_disposed' AND causalSourceKind = 'retirement_transition' AND outcomeKind = 'disposition' AND dispositionKind = 'retirement_transition' AND causalSourceId = dispositionId) OR (requesterId = 'tightbeam:retirement' AND
           ((reasonKind = 'target_retired' AND causalSourceKind = 'session_transition' AND
             outcomeKind IN ('replacement','no_replacement'))
            OR
            (reasonKind = 'obligation_disposed' AND
             causalSourceKind = 'assignment_transition' AND outcomeKind = 'disposition')))
        ))
      )
    )
    """
  }

  @retirement_cancellation_objects [
                                     @cancellation_epoch_effort_holder_activity,
                                     @cancellation_epoch_supervision_receipt
                                   ] ++
                                     @shared_liveness_before_cancellations ++
                                     [
                                       @wake_cancellations_retirement
                                       | @shared_liveness_after_cancellations
                                     ]

  @doc false
  def live_base_upgrade_predecessor, do: @operator_decision_shape

  @doc false
  def retirement_cancellation_predecessor_ddl do
    @row_reaction_cancellation_objects
    |> Enum.find(&(&1.name == "wake_cancellations"))
    |> Map.fetch!(:sql)
  end

  @doc false
  def assignment_source_replacement_cancellation_ddl do
    @assignment_source_replacement_liveness_objects
    |> Enum.find(&(&1.name == "wake_cancellations"))
    |> Map.fetch!(:sql)
  end

  # Legacy boot still executes its own migrations. Each admission rank is
  # declared on one of the edges that owns that endpoint. A nil rank means
  # the same endpoint's rank is already declared on another edge.
  @legacy_upgrade_edges [
    {:model_identity, @model_identity_shape, @terminal_decision_liveness_shape, {47, nil}},
    {:operator_decision, @operator_decision_shape, @terminal_decision_liveness_shape, {46, nil}},
    {:notice_batching, @terminal_decision_shape, @effort_request_exit_previous_shape, {44, nil}},
    {:notice_batching, @terminal_decision_liveness_shape, @effort_request_exit_previous_shape,
     {45, nil}},
    {:effort_request_exit, @effort_request_exit_previous_shape, @effort_request_exit_shape,
     {42, nil}},
    {:identity_render_stamp, @identity_render_stamp_previous_shape,
     @liveness_progress_receipts_previous_shape, {41, nil}},
    {:identity_render_stamp, @notice_batching_pre_liveness_shape, @pre_liveness_identity_shape,
     {43, nil}},
    {:liveness_progress_receipts, @liveness_progress_receipts_previous_shape,
     @row_driven_waits_previous_shape, {40, nil}},
    {:liveness_progress_receipts, @pre_liveness_identity_shape, @pre_liveness_rules_shape,
     {37, nil}},
    {:row_driven_rules, @row_driven_rules_previous_shape, @row_driven_waits_previous_shape,
     {39, nil}},
    {:row_driven_waits, @row_driven_waits_previous_shape, @row_driven_coverage_previous_shape,
     {38, nil}},
    {:row_driven_waits, @pre_liveness_rules_shape, @coverage_pre_liveness_previous_shape,
     {36, nil}},
    {:row_driven_coverage, @row_driven_coverage_previous_shape, @shape, {33, nil}},
    {:row_driven_coverage, @coverage_pre_liveness_previous_shape, @pre_liveness_shape, {34, nil}},
    {:wait_admission, @admission_previous_shape, @shape, {31, nil}},
    {:wait_admission, @admission_pre_liveness_previous_shape, @pre_liveness_shape, {32, nil}},
    {:o2, @shape, @o2_shape, {30, nil}},
    {:o2, @pre_liveness_shape, @o2_pre_liveness_shape, {35, nil}},
    {:supervision_liveness, @o2_pre_liveness_shape, @o2_shape, {29, nil}},
    {:r1, @o2_shape, @r1_shape, {28, nil}},
    {:firehose_r1, @r1_shape, @firehose_shape, {27, nil}},
    {:session_reparent, @firehose_shape, @reparent_shape, {26, nil}},
    {:artifact_durability, @reparent_shape, @durability_shape, {25, nil}},
    {:pi_providers, @durability_shape, @pi_shape, {24, nil}},
    {:addressed_po_consultation, @pi_shape, @addressed_po_shape, {23, nil}},
    {:addressed_po_consultation, @legacy_cursor_provider_shape, @cursor_provider_shape,
     {21, nil}},
    {:cursor_provider, @addressed_po_shape, @cursor_provider_shape, {22, nil}},
    {:cannot_proceed, @cursor_provider_shape, @cannot_proceed_shape, {20, nil}},
    {:stale_turn_settlement, @cannot_proceed_shape, @settlement_shape, {19, nil}},
    {:terminal_credential_failure, @settlement_shape, @terminal_credential_shape, {18, nil}},
    {:agent_reparent, @terminal_credential_shape, @agent_reparent_shape, {17, nil}},
    {:artifact_origins, @agent_reparent_shape, @artifact_origin_shape, {16, nil}},
    {:identity_publication_denial_diagnostic,
     @identity_publication_denial_diagnostic_previous_shape,
     @identity_publication_denial_diagnostic_shape, {15, nil}},
    {:work_item_delivery_owner_link, @identity_publication_denial_diagnostic_shape,
     @work_item_owner_link_shape, {14, nil}},
    {:assignment_source_replacement, @work_item_owner_link_shape,
     @assignment_source_replacement_shape, {13, nil}},
    {:notice_source_payload, @assignment_source_replacement_shape, @notice_source_payload_shape,
     {12, nil}},
    {:decision_request_row_schema, @notice_source_payload_shape,
     @decision_request_row_schema_shape, {11, nil}},
    {:launch_preparation_boot, @decision_request_row_schema_shape, @launch_preparation_boot_shape,
     {10, nil}},
    {:evidence_release, @launch_preparation_boot_shape, @evidence_release_shape, {9, nil}},
    {:session_identity, @evidence_release_shape, @session_identity_shape, {8, nil}},
    {:closed_assignment_reconciliation, @session_identity_shape,
     @closed_assignment_reconciliation_shape, {7, nil}},
    {:artifact_process_attribution, @closed_assignment_reconciliation_shape,
     @artifact_process_attribution_shape, {6, nil}},
    {:artifact_process_attribution, @session_custody_shape,
     @session_custody_artifact_process_shape, {4, nil}},
    {:session_custody, @artifact_process_attribution_shape,
     @session_custody_artifact_process_shape, {5, nil}},
    {:attest_lifecycle_actor, @session_custody_artifact_process_shape,
     @attest_lifecycle_actor_shape, {3, nil}},
    {:holder_role, @attest_lifecycle_actor_shape, @holder_role_shape, {2, 1}}
  ]
  @holder_prod_upgrade_phase :holder_prod_agent_pending_storage
  @recognition_upgrade_phase :recognition_data_format
  @harklight_briefing_upgrade_phase :harklight_briefing_storage
  @command_execution_upgrade_phase :command_execution_storage
  @harness_process_upgrade_phase :harness_process_storage
  @wake_storage_upgrade_phase :wake_storage
  @upgrade_registry Tightbeam.Schema.UpgradeRegistry.assemble!(@legacy_upgrade_edges, [
                      @recognition_upgrade_phase,
                      @holder_prod_upgrade_phase,
                      @harklight_briefing_upgrade_phase,
                      @command_execution_upgrade_phase,
                      @harness_process_upgrade_phase,
                      @wake_storage_upgrade_phase
                    ])

  @doc false
  def legacy_upgrade_edges, do: @legacy_upgrade_edges

  @doc false
  def stamped_upgrade_steps do
    Enum.map(@legacy_upgrade_edges, fn {id, predecessor, target, _admission} ->
      {id, predecessor, target}
    end)
  end

  @doc false
  def stored_upgrade_shapes(%Txn{} = txn) do
    table_columns = fn table ->
      Txn.q(txn, "SELECT name FROM pragma_table_info(?1)", [table])
      |> List.flatten()
    end

    table_shape = fn table, classify ->
      case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='table' AND name=?1", [table]) do
        [[ddl]] -> classify.(ddl)
        [] -> :absent
      end
    end

    turn_columns = table_columns.("turns")

    neutral_turn_trigger_source =
      if "triggerSource" in turn_columns do
        table_shape.("turns", fn ddl ->
          case turn_trigger_source_schema!(ddl) do
            :unconstrained -> unconstrained_turn_trigger_source!(txn)
            shape -> shape
          end
        end)
      else
        :missing_column
      end

    %{
      supervision_liveness_activation: supervision_liveness_object_shape(txn),
      harklight_outage_checkpoint:
        column_shape(table_columns.("harklight_listener_outages"), ["checkpoint"]),
      assignment_commit_ref_corrections:
        Tightbeam.AssignmentCommitRefCorrections.upgrade_shape(txn),
      record_fyis: Tightbeam.RecordFyis.upgrade_shape(txn),
      health_redelivery:
        Tightbeam.Wakes.health_redelivery_schema_kind(
          table_columns.("health_redelivery_attempts")
        ),
      supervision_batch_delivery_guards: supervision_batch_delivery_guard_shape(txn),
      continuation_retry_guard: continuation_retry_guard_shape(txn),
      work_item_body:
        case Enum.count(@work_item_body_objects, &owned_object_present?(txn, &1)) do
          0 -> :missing
          2 -> :present
          _ -> :incompatible
        end,
      assignment_parent: column_shape(table_columns.("assignments"), ["parentAssignmentId"]),
      turn_chat_provenance:
        column_shape(turn_columns, ~w(triggerSource batchMemberCount isBatchCarrier)),
      neutral_turn_trigger_source: neutral_turn_trigger_source,
      notice_batch_chat_message_format:
        column_shape(table_columns.("notice_batches"), ["chatMessageFormat"]),
      wake_retry_source_scope:
        table_shape.("wake_retry_attempts", &wake_retry_source_scope_shape/1),
      retirement_parent_moves: retirement_parent_moves_shape(txn),
      message_submitter: column_shape(table_columns.("messages"), ["submitter"]),
      record_events: Tightbeam.RecordEvents.upgrade_shape(txn),
      running_model:
        column_shape(
          table_columns.("sessions"),
          ~w(runningModelId runningModelLabel runningModelHarness)
        ),
      compactor_model_rate_limit_source:
        column_shape(table_columns.("harness_model_rate_limits"), ["compactionAttemptKey"]),
      coordinator_operator:
        table_shape.("decision_requests", fn ddl ->
          if Tightbeam.Escalation.coordinator_operator_schema_current?(ddl),
            do: :current,
            else: :predecessor
        end),
      work_item_close_reason: column_shape(table_columns.("work_items"), ["closeReason"])
    }
  end

  defp supervision_liveness_object_shape(txn) do
    case Enum.count(@supervision_liveness_objects, &owned_object_present?(txn, &1)) do
      0 -> :uninstalled
      count when count == length(@supervision_liveness_objects) -> :current
      _ -> :incompatible
    end
  end

  defp supervision_batch_delivery_guard_shape(txn) do
    pending =
      Enum.flat_map(@supervision_batch_delivery_previous_triggers, fn {name, previous_sql} ->
        expected = Enum.find(@supervision_liveness_enforcement_objects, &(&1.name == name))

        case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?1", [name]) do
          [] ->
            [name]

          [[actual]] ->
            if same_schema_sql?(actual, previous_sql) and
                 not same_schema_sql?(actual, expected.sql),
               do: [name],
               else: []
        end
      end)

    if pending == [], do: :current, else: {:pending_triggers, pending}
  end

  defp continuation_retry_guard_shape(txn) do
    {name, current, supported} = continuation_retry_guard_shapes(txn)

    case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?1", [name]) do
      [[actual]] ->
        cond do
          same_schema_sql?(actual, current.sql) -> :current
          continuation_retry_guard_predecessor(actual, supported) -> :predecessor
          true -> :incompatible
        end

      [] ->
        :absent
    end
  end

  defp retirement_parent_moves_shape(txn) do
    pending =
      Tightbeam.Org.retirement_parent_moves_schema_objects()
      |> Enum.reject(&owned_object_present?(txn, &1))
      |> Enum.map(& &1.name)

    {previous, current} = retirement_parent_move_guard_shapes()

    guard_pending? =
      case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?1", [
             current.name
           ]) do
        [[actual]] -> trigger_shape(actual, current.sql, previous.sql) == :predecessor
        [] -> false
      end

    pending = if guard_pending?, do: pending ++ [current.name], else: pending
    if pending == [], do: :current, else: {:pending_objects, pending}
  end

  defp column_shape([], _required), do: :absent

  defp column_shape(columns, required) do
    case required -- columns do
      [] -> :current
      missing -> {:missing_columns, missing}
    end
  end

  @doc false
  def guard_compatible_stamps, do: @upgrade_registry.admission

  @doc false
  def recognition_data_format_upgrades do
    Map.get(@upgrade_registry.phases, @recognition_upgrade_phase, [])
  end

  @doc false
  def ensure_command_execution_storage(db) do
    run_storage_steps(
      db,
      @command_execution_upgrade_phase,
      Tightbeam.Schema.CommandExecutionStorage
    )
  end

  @doc false
  def apply_binding_key_upgrade(db) do
    marker = "harklight-briefing-binding-key/v1"

    case DB.migration_transaction(db, :harklight_briefing_binding_key, [], [], fn txn ->
           case Txn.q(
                  txn,
                  "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1",
                  [marker]
                ) do
             [[1]] ->
               :ok

             [] ->
               :ok =
                 Txn.exec(
                   txn,
                   "ALTER TABLE harklight_decision_briefings ADD COLUMN bindingKey TEXT NOT NULL DEFAULT 'legacy'"
                 )

               :ok =
                 Txn.exec(txn, """
                 CREATE UNIQUE INDEX harklight_decision_briefings_binding
                   ON harklight_decision_briefings(requestId,bindingKey)
                 """)

               Txn.q(
                 txn,
                 """
                 INSERT INTO supervision_liveness_migrations
                   (migrationId,appliedAt,affectedRows,cause,principal)
                 VALUES(?1,?2,0,'release_upgrade','process:tightbeam')
                 """,
                 [marker, System.system_time(:millisecond)]
               )

               :ok
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  @harklight_briefing_columns "requestId,ownerUserId,state,disposition,actorSessionKey,sessionKey,wakeId,sendOpId,handle,senderId,messageId,createdAt,updatedAt,bindingKey"

  @doc false
  def apply_multi_binding_upgrade(db) do
    marker = "harklight-briefing-multi-binding/v1"

    case DB.migration_transaction(db, :harklight_briefing_multi_binding, [], [], fn txn ->
           case Txn.q(
                  txn,
                  "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1",
                  [marker]
                ) do
             [[1]] ->
               :ok

             [] ->
               :ok =
                 Txn.exec(txn, """
                 CREATE TABLE harklight_decision_briefings_multi_binding (
                   requestId TEXT NOT NULL,
                   ownerUserId TEXT NOT NULL,
                   state TEXT NOT NULL CHECK(state IN (
                     'staged','reuse_staged','admitted','reserved','pending','bound',
                     'reused','unresolved','excluded'
                   )),
                   disposition TEXT NOT NULL,
                   actorSessionKey TEXT,
                   sessionKey TEXT,
                   wakeId TEXT,
                   sendOpId TEXT,
                   handle TEXT,
                   senderId TEXT,
                   messageId TEXT,
                   createdAt INTEGER NOT NULL,
                   updatedAt INTEGER NOT NULL,
                   bindingKey TEXT NOT NULL DEFAULT 'legacy',
                   PRIMARY KEY(requestId,bindingKey)
                 )
                 """)

               :ok =
                 Txn.exec(
                   txn,
                   "INSERT INTO harklight_decision_briefings_multi_binding(#{@harklight_briefing_columns}) SELECT #{@harklight_briefing_columns} FROM harklight_decision_briefings"
                 )

               [[rows]] = Txn.q(txn, "SELECT count(*) FROM harklight_decision_briefings")
               :ok = Txn.exec(txn, "DROP TABLE harklight_decision_briefings")

               :ok =
                 Txn.exec(
                   txn,
                   "ALTER TABLE harklight_decision_briefings_multi_binding RENAME TO harklight_decision_briefings"
                 )

               :ok =
                 Txn.exec(txn, """
                 CREATE UNIQUE INDEX harklight_decision_briefings_operation
                   ON harklight_decision_briefings(sendOpId) WHERE sendOpId IS NOT NULL
                 """)

               :ok =
                 Txn.exec(txn, """
                 CREATE INDEX harklight_decision_briefings_thread
                   ON harklight_decision_briefings(handle,senderId,messageId)
                 """)

               Txn.q(
                 txn,
                 """
                 INSERT INTO supervision_liveness_migrations
                   (migrationId,appliedAt,affectedRows,cause,principal)
                 VALUES(?1,?2,?3,'release_upgrade','process:tightbeam')
                 """,
                 [marker, System.system_time(:millisecond), rows]
               )

               :ok
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  defp ensure_harness_process_storage(db) do
    run_storage_steps(db, @harness_process_upgrade_phase, __MODULE__)
  end

  @doc false
  def install_harness_process_storage_v1(db) do
    case DB.query(db, """
         SELECT count(*) FROM sqlite_schema
         WHERE (type='table' AND name IN ('harness_processes', 'harness_park_fences', 'harness_park_fence_owners'))
            OR (type='index' AND name='harness_processes_adapter_launch_sequence')
         """) do
      {:ok, [[4]]} ->
        :ok

      {:ok, [[_missing_objects]]} ->
        Tightbeam.HarnessProcess.ensure_schema(db)

      {:error, error} ->
        {:error, error}
    end
  end

  @wake_message_objects [
    {"table", "wake_messages",
     """
     CREATE TABLE IF NOT EXISTS wake_messages (
       messageId INTEGER PRIMARY KEY,
       prompt TEXT NOT NULL
     );
     """},
    {"table", "wake_message_links",
     """
     CREATE TABLE IF NOT EXISTS wake_message_links (
       wakeId TEXT NOT NULL PRIMARY KEY REFERENCES wakes(wakeId) ON DELETE CASCADE,
       messageId INTEGER NOT NULL REFERENCES wake_messages(messageId)
     );
     """},
    {"index", "wake_message_links_message",
     """
     CREATE INDEX IF NOT EXISTS wake_message_links_message
       ON wake_message_links (messageId);
     """}
  ]

  @wake_trigger_objects [
    {"table", "wake_triggers",
     """
     CREATE TABLE IF NOT EXISTS wake_triggers (
       wakeId TEXT NOT NULL PRIMARY KEY REFERENCES wakes(wakeId) ON DELETE CASCADE,
       dueAt INTEGER NOT NULL,
       conditionKind TEXT, conditionScope TEXT, conditionAfterId INTEGER,
       waitMode TEXT CHECK (waitMode IN ('dependency','after-turn')),
       predicate TEXT,
       resolverKind TEXT CHECK (resolverKind IN ('assignment','decision_request')),
       resolverId TEXT, resolverHolder TEXT, resolverAddressee TEXT,
       originatingTurnSeq INTEGER,
       recognitionAt INTEGER,
       recognitionPath TEXT CHECK (recognitionPath IN ('success','reconsideration','fallback','after-turn')),
       recognitionReason TEXT CHECK (recognitionReason IN ('resolver-terminal','verification-challenged','verification-terminal')),
       recognitionEvidence TEXT, recognitionDisposition TEXT, recognitionTransition TEXT
     );
     """},
    {"index", "wake_triggers_due",
     """
     CREATE INDEX IF NOT EXISTS wake_triggers_due
       ON wake_triggers(dueAt, wakeId) WHERE dueAt < 253402300799000;
     """},
    {"index", "wake_triggers_condition",
     """
     CREATE INDEX IF NOT EXISTS wake_triggers_condition
       ON wake_triggers(conditionKind, conditionScope, conditionAfterId, wakeId)
       WHERE conditionKind IS NOT NULL;
     """}
  ]

  @doc false
  def install_wake_triggers_v1(db), do: install_wake_storage_objects(db, @wake_trigger_objects)

  @doc false
  def install_wake_messages_v1(db), do: install_wake_storage_objects(db, @wake_message_objects)

  @cron_wake_job_objects [
    {"table", "cron_wake_jobs",
     """
     CREATE TABLE IF NOT EXISTS cron_wake_jobs (
       wakeId TEXT NOT NULL PRIMARY KEY REFERENCES wakes(wakeId) ON DELETE CASCADE,
       schedule TEXT NOT NULL,
       nextDueAt INTEGER NOT NULL
     );
     """},
    {"index", "cron_wake_jobs_due",
     """
     CREATE INDEX IF NOT EXISTS cron_wake_jobs_due
       ON cron_wake_jobs(nextDueAt, wakeId);
     """}
  ]

  @doc false
  def install_cron_wake_jobs_v1(db), do: install_wake_storage_objects(db, @cron_wake_job_objects)

  @wake_holder_activity_sql """
  CREATE INDEX IF NOT EXISTS wakes_holder_activity
    ON wakes(sessionKey, assignmentId,
             MAX(createdAt, COALESCE(firedAt,0), COALESCE(canceledAt,0)) DESC)
    WHERE state IN ('fired','canceled') AND consumer='prompt' AND digest=0;
  """
  @wake_holder_activity_retired "wake-holder-activity-retired/v1"

  # Keep the historical transition but never build its now-unused index.
  # A predecessor binary still recreates it on rollback; validate and remove
  # that exact index again on the next forward boot.
  @doc false
  def install_wake_holder_activity_v1(db) do
    case DB.transaction(db, &verify_wake_holder_activity_in_txn/1) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp verify_wake_holder_activity_in_txn(txn) do
    case Txn.q(txn, "SELECT sql FROM sqlite_schema WHERE name='wakes_holder_activity'") do
      [] ->
        :ok

      [[actual]] ->
        unless normalize_wake_storage_sql(actual) ==
                 normalize_wake_storage_sql(@wake_holder_activity_sql),
               do: incompatible_wake_storage_object!("wakes_holder_activity")
    end

    :ok
  end

  @doc false
  def retire_wake_holder_activity_v1(db) do
    case DB.transaction(db, fn txn ->
           :ok = verify_wake_holder_activity_in_txn(txn)
           :ok = Txn.exec(txn, "DROP INDEX IF EXISTS wakes_holder_activity")

           if Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
                @wake_holder_activity_retired
              ]) == [] do
             Txn.q(
               txn,
               """
               INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal)
               VALUES(?1,?2,0,'release_upgrade','process:tightbeam')
               """,
               [@wake_holder_activity_retired, System.system_time(:millisecond)]
             )
           end

           :ok
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @unused_holder_prod_indexes [
    {"holder_prod_own_wake",
     """
     CREATE INDEX holder_prod_own_wake ON wakes(assignmentId, creatorSessionKey, createdAt DESC, wakeId) WHERE assignmentId IS NOT NULL AND creatorSessionKey IS NOT NULL
     """},
    {"holder_prod_quiet_wake",
     """
     CREATE INDEX holder_prod_quiet_wake ON wakes(sessionKey, assignmentId, MAX(createdAt, COALESCE(firedAt,0), COALESCE(canceledAt,0)) DESC) WHERE state IN ('fired','canceled') AND consumer='prompt' AND digest=0
     AND NOT (waitMode IS 'dependency' AND assignmentId IS NULL
     AND work_item_id IS NOT NULL AND obligationRef IS work_item_id)
     AND NOT (origin='process:tightbeam'
     AND COALESCE(substr(obligationRef,1,26)='assignment-holder-prod-v1:',0))
     AND (creatorSessionKey=sessionKey OR (assignmentId IS NOT NULL AND (
     deliveredTurnSeq IS NOT NULL OR firedAt IS NOT NULL OR
     (canceledAt>=dueAt AND waitMode IS NULL AND conditionKind IS NULL)
     )))
     """},
    {"holder_prod_pending_wake",
     """
     CREATE INDEX holder_prod_pending_wake ON wakes(sessionKey, assignmentId) WHERE state='pending' AND consumer='prompt' AND digest=0
     """}
  ]

  @doc false
  def unused_holder_prod_indexes, do: @unused_holder_prod_indexes

  @doc false
  def retire_holder_prod_indexes_v1(db) do
    case DB.transaction(db, fn txn ->
           for {name, expected} <- @unused_holder_prod_indexes do
             case Txn.q(txn, "SELECT sql FROM sqlite_schema WHERE name=?1", [name]) do
               [] ->
                 :ok

               [[actual]] ->
                 unless normalize_wake_storage_sql(actual) == normalize_wake_storage_sql(expected),
                   do: incompatible_wake_storage_object!(name)
             end

             Txn.exec(txn, "DROP INDEX IF EXISTS " <> name)
           end

           marker = "holder-prod-unused-indexes-retired/v1"

           if Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
                marker
              ]) == [] do
             Txn.q(
               txn,
               """
               INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal)
               VALUES(?1,?2,0,'release_upgrade','process:tightbeam')
               """,
               [marker, System.system_time(:millisecond)]
             )
           end

           :ok
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp install_wake_storage_objects(db, objects) do
    case DB.transaction(db, fn txn ->
           ddl = Enum.map_join(objects, fn {_type, _name, sql} -> sql end)
           :ok = Txn.exec(txn, ddl)

           Enum.each(objects, fn {type, name, expected} ->
             case Txn.q(txn, "SELECT sql FROM sqlite_schema WHERE type=?1 AND name=?2", [
                    type,
                    name
                  ]) do
               [[actual]] when is_binary(actual) ->
                 unless normalize_wake_storage_sql(actual) == normalize_wake_storage_sql(expected),
                   do: incompatible_wake_storage_object!(name)

               _ ->
                 incompatible_wake_storage_object!(name)
             end
           end)
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp normalize_wake_storage_sql(sql) do
    # Keep token boundaries and quoted bytes, skipping only SQLite's ASCII
    # whitespace. Stored CREATE statements omit IF NOT EXISTS and the final ;.
    tokens =
      ~r/'(?:[^']|'')*'|"(?:[^"]|"")*"|`(?:[^`]|``)*`|\[[^\]]*\]|[A-Za-z0-9_$\x80-\xFF]+|<=|>=|<>|!=|==|[^ \t\n\f\r]/
      |> Regex.scan(sql, capture: :first)
      |> Enum.map(fn [token] ->
        if String.starts_with?(token, ["'", "\"", "`", "["]),
          do: token,
          else: String.downcase(token, :ascii)
      end)

    tokens = if List.last(tokens) == ";", do: List.delete_at(tokens, -1), else: tokens

    case tokens do
      ["create", object, "if", "not", "exists" | rest] -> ["create", object | rest]
      _ -> tokens
    end
  end

  defp incompatible_wake_storage_object!(name) do
    raise ShapeError, message: "incompatible_wake_storage: unexpected definition of #{name}"
  end

  defp run_storage_steps(db, phase, owner) do
    @upgrade_registry.phases
    |> Map.fetch!(phase)
    |> Enum.reduce_while(:ok, fn step, :ok ->
      case apply(owner, step.transformation, [db]) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @doc false
  def qualify_guard_stamp!(admission, rows) do
    case rows do
      [[stamp]] ->
        case Tightbeam.LiveBaseGuard.qualify_schema(admission, stamp, guard_compatible_stamps()) do
          :ok -> :ok
          {:error, refusal} -> raise ShapeError, message: inspect(refusal)
        end

      _ ->
        raise ShapeError, message: "invalid guard schema stamp rows: #{inspect(rows)}"
    end
  end

  @doc false
  def migration_foreign_keys_in_txn(txn, tables) do
    Enum.flat_map(tables, fn table ->
      key =
        case table do
          name when name in ~w(wakes wake_retry_attempts wake_cancellations) ->
            "wakeId"

          "notice_batch_members" ->
            "memberId"

          "sessions" ->
            "sessionKey"

          "turns" ->
            "seq"

          "session_reparent_events" ->
            "eventSeq"

          name when name in ~w(artifacts artifact_contents artifact_version_floors) ->
            "artifactId"

          "supervision_liveness_receipts" ->
            "receiptId"

          "assignment_revocation_generations" ->
            "assignmentId,reopeningId"

          "harness_health_members" ->
            "incidentId,sessionKey"

          "harness_health_assignments" ->
            "incidentId,assignmentId"

          _ ->
            "id"
        end

      Txn.q(txn, "PRAGMA foreign_key_check(#{table})")
      |> Enum.map(fn [^table, rowid, parent, fk] ->
        [id] = Txn.q(txn, "SELECT #{key} FROM #{table} WHERE rowid=?1", [rowid])

        Logger.warning(
          "migration unresolved foreign key table=#{table} id=#{inspect(id)} parent=#{parent}"
        )

        [table, id, parent, fk]
      end)
    end)
  end

  defp ensure_account_selection_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS account_turn_limit_attempts (
      failedTurnSeq INTEGER PRIMARY KEY REFERENCES turns(seq),
      standingId TEXT NOT NULL,
      redeliveryTurnSeq INTEGER UNIQUE REFERENCES turns(seq)
    );
    CREATE TABLE IF NOT EXISTS account_recovery_due (
      accountId TEXT PRIMARY KEY REFERENCES provider_accounts(id),
      requestedAt INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS account_fence_probe_runs (
      accountId TEXT PRIMARY KEY REFERENCES provider_accounts(id),
      token TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS account_login_failures (
      failureId TEXT PRIMARY KEY,
      accountId TEXT NOT NULL REFERENCES provider_accounts(id),
      signedInAt INTEGER,
      observedAt INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS account_reset_trials (
      accountId TEXT PRIMARY KEY REFERENCES provider_accounts(id),
      firstTurnSeq INTEGER UNIQUE REFERENCES turns(seq)
    );
    """)
  end

  @spec ensure_all(DB.server(), keyword()) :: :ok
  def ensure_all(db, opts \\ []) do
    # All delegates receive this boot-only context, including queries, module
    # DDL, later migrations and final marker publication. Runtime handles and
    # SQLite busy_timeout are unaffected.
    db = DB.migration_context(db)

    provider_accounts_enabled =
      Keyword.get_lazy(opts, :provider_accounts_enabled, &Tightbeam.ProviderAccounts.enabled?/0)

    unless provider_accounts_enabled do
      :ok = Tightbeam.AccountWriter.assert_opt_out_safe!(db)
      :ok = Tightbeam.ProviderAccounts.assert_home_opt_out_safe!(db)
    end

    :ok = ensure_stamp_table(db)
    :ok = ensure_fresh_owner_link_origin(db)
    :ok = check_shape(db)
    :ok = preflight_artifact_durability(db)
    :ok = upgrade_o2(db)
    {:ok, [[predecessor]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    Enum.each(@schema_modules, fn module ->
      :ok =
        bootstrap_module(
          db,
          module,
          predecessor in [
            @firehose_shape,
            @reparent_shape,
            @durability_shape,
            @pi_shape,
            @addressed_po_shape,
            @legacy_cursor_provider_shape,
            @cursor_provider_shape,
            @cannot_proceed_shape,
            @settlement_shape,
            @terminal_credential_shape,
            @agent_reparent_shape,
            @artifact_origin_shape,
            @identity_publication_denial_diagnostic_shape,
            @notice_source_payload_shape,
            @launch_preparation_boot_shape,
            @session_identity_shape,
            @closed_assignment_reconciliation_shape,
            @session_custody_shape,
            @artifact_process_attribution_shape,
            @session_custody_artifact_process_shape,
            @attest_lifecycle_actor_shape,
            @holder_role_shape,
            @evidence_release_shape,
            @decision_request_row_schema_shape,
            @assignment_source_replacement_shape,
            @work_item_owner_link_shape
          ]
        )
    end)

    activated_at = System.system_time(:millisecond)

    case DB.transaction(db, fn txn ->
           :ok = Tightbeam.Escalation.ensure_terminal_parity_in_txn(txn, activated_at)
           :ok = ensure_supervision_liveness_v1_in_txn(txn, activated_at)

           # Activation and its stamp commit together. A restart before this
           # transaction retains the explicit pre-liveness migration state.
           Txn.q(txn, "UPDATE schema_stamp SET shape=?1, stampedAt=?2 WHERE shape=?3", [
             @o2_shape,
             activated_at,
             @o2_pre_liveness_shape
           ])

           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "incompatible_supervision_liveness_v1: additive activation failed: #{Exception.message(error)}"
    end

    :ok = upgrade_r1(db)
    :ok = upgrade_firehose_r1(db)
    :ok = upgrade_session_reparent(db)
    :ok = upgrade_artifact_durability(db)
    :ok = upgrade_pi_providers(db)
    :ok = upgrade_addressed_po_consultation(db)

    Enum.each(@schema_modules, fn
      Tightbeam.Ledger -> :ok
      Tightbeam.Toplines -> :ok = Tightbeam.Toplines.ensure_historical_schema(db)
      Tightbeam.NoticeBatcher -> :ok
      Tightbeam.HarnessProcess -> :ok = Tightbeam.HarnessProcess.ensure_historical_schema(db)
      module -> :ok = module.ensure_schema(db)
    end)

    :ok = ensure_work_item_body_schema(db)
    :ok = upgrade_cursor_provider_v1_020(db)
    :ok = upgrade_cannot_proceed(db)

    Enum.each(@schema_modules, fn
      Tightbeam.Ledger -> :ok
      Tightbeam.Toplines -> :ok = Tightbeam.Toplines.ensure_historical_schema(db)
      Tightbeam.NoticeBatcher -> :ok
      Tightbeam.HarnessProcess -> :ok
      module -> :ok = module.ensure_schema(db)
    end)

    :ok = upgrade_stale_turn_settlement(db)
    :ok = upgrade_terminal_credential_failure(db)
    :ok = Tightbeam.ReadMarkers.ensure_schema(db)
    :ok = Tightbeam.Sentinels.ensure_schema(db)
    :ok = Tightbeam.SentinelSubscriptions.ensure_schema(db)
    :ok = Tightbeam.SubtreeGuidance.ensure_schema(db)
    :ok = upgrade_agent_reparent(db)
    :ok = upgrade_artifact_origins(db)
    :ok = Tightbeam.ArtifactCustody.ensure_schema(db)
    :ok = Tightbeam.Ledger.ensure_schema(db)
    :ok = upgrade_identity_publication_denial_diagnostic(db)
    :ok = upgrade_work_item_delivery_owner_link(db)
    :ok = upgrade_supervision_receipt_cancellation_v1(db)
    :ok = upgrade_assignment_source_replacement_v1(db)
    :ok = ensure_assignment_parent(db)
    :ok = ensure_turn_chat_provenance(db)
    :ok = ensure_neutral_turn_trigger_source(db)
    :ok = Tightbeam.Ledger.ensure_schema(db)
    :ok = Tightbeam.QueuedMessageSuppression.ensure_schema(db)
    :ok = Tightbeam.NoticeBatcher.ensure_schema(db)
    :ok = ensure_notice_batch_chat_message_format(db)
    :ok = Tightbeam.RowReactions.Store.ensure_schema(db)
    :ok = Tightbeam.SavedRules.ensure_schema(db)
    # FYI lines are additive current-build storage beside accepted records.
    :ok = Tightbeam.RecordFyis.ensure_schema(db)
    # Model-scoped rate-limit records are additive storage beside harness health.
    :ok = Tightbeam.HarnessHealth.ModelRateLimit.ensure_schema(db)
    :ok = Tightbeam.HarnessHealth.RecoverySchedule.ensure_schema(db)
    :ok = Tightbeam.HarnessHealth.RecoveryCheck.ensure_schema(db)
    :ok = Tightbeam.HarnessRecoveryNotice.ensure_schema(db)

    # Preserve exact historical Toplines DDL and its stamp if a preceding
    # migration refuses. Bootstrap already qualified it; now activate V6.
    :ok = Tightbeam.Toplines.ensure_schema(db)

    # Refused predecessors must retain their exact schema, including indexes.
    # Build these additive access paths only after the existing migrations and
    # qualifications succeed, but before publishing a successful boot marker.
    :ok = Tightbeam.ConditionFacts.ensure_filing_index(db)
    :ok = Tightbeam.ConditionFacts.ensure_landing_indexes(db)
    :ok = ensure_lifecycle_runtime_indexes(db)
    :ok = ensure_idle_cleanup_runtime_indexes(db)
    :ok = ensure_rest_collection_indexes(db)
    :ok = ensure_decision_request_collection_indexes(db)
    :ok = ensure_rest_wake_collection_indexes(db)
    :ok = ensure_denied_principal_index(db)
    :ok = ensure_claim_resume_receipt_index(db)

    # Batch-aware supervision guards reference notice_batches, so install them
    # only after all predecessor migrations and refusal checks have completed
    # and the complete batch schema exists.
    :ok = migrate_supervision_batch_delivery_guards(db)
    :ok = migrate_wake_retry_source_scope(db)
    :ok = upgrade_notice_source_payload(db)
    :ok = ensure_wake_assignment_index(db)
    :ok = migrate_wake_delivery(db)
    :ok = migrate_continuation_retry_guard(db)
    :ok = upgrade_decision_request_row_schema_revision(db)
    :ok = upgrade_launch_preparation_boot(db)
    :ok = ensure_hot_query_indexes(db)
    :ok = migrate_retired_workspace_cleanup(db)
    :ok = Tightbeam.Ephemeral.migrate(db)

    case Tightbeam.CronWake.ensure_schema(db) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("cron unavailable: schema migration failed: #{inspect(error)}")
    end

    :ok = Tightbeam.Recognition.ensure_schema(db)

    :ok =
      run_storage_steps(db, @harklight_briefing_upgrade_phase, __MODULE__)

    # Built last: the notice source payload migration above rebuilds
    # notice_batch_members, which drops any index created on the old table.
    # Building it here keeps a refused migration's schema untouched and makes
    # the first and every later boot leave the same objects.
    :ok = ensure_notice_delivery_runtime_indexes(db)
    :ok = upgrade_effort_holder_activity_cancellation_v1(db)
    :ok = upgrade_row_reaction_cancellation_v1(db)
    :ok = upgrade_evidence_release(db)
    if Tightbeam.PeopleMessages.enabled?(), do: :ok = Tightbeam.PeopleMessages.ensure_schema(db)

    sender_repair_counts = Tightbeam.Projection.repair_missing_human_senders(db)

    if Enum.any?(Map.values(sender_repair_counts), &(&1 > 0)) do
      Logger.info(
        "stored human message sender repair turn=#{sender_repair_counts.turn} " <>
          "wake=#{sender_repair_counts.wake} owner=#{sender_repair_counts.owner} " <>
          "left_null=#{sender_repair_counts.left_null}"
      )
    end

    :ok = Tightbeam.ToolCalls.ensure_schema(db)
    :ok = Tightbeam.TurnEvents.ensure_schema(db)
    :ok = upgrade_session_identity(db)
    :ok = upgrade_closed_assignment_reconciliation(db)
    :ok = upgrade_artifact_process_attribution(db)
    :ok = upgrade_retirement_parent_moves(db)
    :ok = Tightbeam.Retirements.ensure_schema(db)
    :ok = upgrade_retirement_cancellation(db)
    :ok = upgrade_session_custody_v1(db)
    :ok = ensure_wait_links_indexes(db)
    :ok = upgrade_attest_lifecycle_actor(db)
    :ok = upgrade_holder_role_v1(db)
    :ok = Tightbeam.Projection.ensure_submitter_column(db)
    :ok = Tightbeam.Org.ensure_running_model_columns(db)
    :ok = Tightbeam.Schema.RouteIdentifiers.upgrade(db)
    :ok = Tightbeam.RecordEvents.ensure_schema(db)
    :ok = Tightbeam.HolderProd.ensure_schema(db)
    :ok = run_storage_steps(db, @holder_prod_upgrade_phase, Tightbeam.HolderProd)
    # This table rebuild follows all predecessor migrations so a refusal above
    # leaves the older database and its indexes untouched.
    :ok = upgrade_compactor_model_rate_limit_source(db)
    :ok = Tightbeam.Escalation.ensure_coordinator_operator_schema(db)
    :ok = Tightbeam.CoordinatorHoldDecisions.ensure_schema(db)
    :ok = ensure_harness_process_storage(db)
    :ok = ensure_command_execution_storage(db)
    :ok = Tightbeam.RateLimitReset.ensure_schema(db)
    :ok = Tightbeam.Wakes.ensure_terminal_retry_schema(db)
    :ok = run_storage_steps(db, @wake_storage_upgrade_phase, __MODULE__)

    if provider_accounts_enabled do
      :ok = Tightbeam.ProviderAccounts.ensure_schema(db)
      :ok = Tightbeam.AccountWriter.ensure_schema(db)
      :ok = Tightbeam.ProviderAccounts.ensure_home_schema(db)
      :ok = Tightbeam.ProviderAccounts.ensure_pointer_schema(db)
      :ok = Tightbeam.HarnessHealth.ModelRateLimit.ensure_account_schema(db)
      :ok = ensure_account_selection_schema(db)
      :ok = Tightbeam.CoordinatorHoldDecisions.ensure_account_schema(db)
      :ok = Tightbeam.HarnessProcess.ensure_route_park_schema(db)
    end

    # Keep the historical work-item shape until predecessor migrations succeed.
    :ok = Tightbeam.WorkItems.ensure_close_reason_schema(db)

    case DB.finish_schema(db) do
      :ok -> :ok
      {:error, error} -> raise error
    end
  end

  defp upgrade_compactor_model_rate_limit_source(db) do
    case DB.transaction(db, fn txn ->
           columns =
             Txn.q(txn, "PRAGMA table_info(harness_model_rate_limits)")
             |> Enum.map(&Enum.at(&1, 1))

           if "compactionAttemptKey" in columns do
             :ok
           else
             :ok =
               Txn.exec(
                 txn,
                 "ALTER TABLE harness_model_rate_limits RENAME TO harness_model_rate_limits_legacy"
               )

             :ok = Txn.exec(txn, "DROP INDEX IF EXISTS harness_model_rate_limits_held")

             :ok =
               Txn.exec(txn, """
               CREATE TABLE harness_model_rate_limits (
                 id TEXT PRIMARY KEY,
                 harness TEXT NOT NULL CHECK(length(trim(harness)) > 0),
                 host TEXT NOT NULL CHECK(length(trim(host)) > 0),
                 model TEXT NOT NULL CHECK(length(trim(model)) > 0),
                 modelContext TEXT,
                 sessionKey TEXT,
                 assignmentId TEXT,
                 turnSeq INTEGER,
                 compactionAttemptKey TEXT,
                 observedAt INTEGER NOT NULL,
                 cause TEXT NOT NULL,
                 principal TEXT NOT NULL,
                 releasedAt INTEGER,
                 releaseCause TEXT CHECK(releaseCause IN ('normal-turn','escalated')),
                 releaseTurnSeq INTEGER,
                 CHECK((compactionAttemptKey IS NULL AND sessionKey IS NOT NULL AND turnSeq IS NOT NULL) OR
                       (compactionAttemptKey IS NOT NULL AND sessionKey IS NULL AND turnSeq IS NULL
                        AND assignmentId IS NULL)),
                 CHECK((releasedAt IS NULL AND releaseCause IS NULL) OR
                       (releasedAt IS NOT NULL AND releaseCause IS NOT NULL))
               )
               """)

             :ok =
               Txn.exec(txn, """
               INSERT INTO harness_model_rate_limits
                 (id,harness,host,model,sessionKey,assignmentId,turnSeq,compactionAttemptKey,
                  observedAt,cause,principal,releasedAt,releaseCause,releaseTurnSeq)
               SELECT id,harness,host,model,sessionKey,assignmentId,turnSeq,NULL,
                      observedAt,cause,principal,releasedAt,releaseCause,releaseTurnSeq
               FROM harness_model_rate_limits_legacy
               """)

             :ok = Txn.exec(txn, "DROP TABLE harness_model_rate_limits_legacy")

             :ok =
               Txn.exec(
                 txn,
                 "CREATE UNIQUE INDEX harness_model_rate_limits_turn ON harness_model_rate_limits(turnSeq) WHERE turnSeq IS NOT NULL"
               )

             :ok =
               Txn.exec(
                 txn,
                 "CREATE UNIQUE INDEX harness_model_rate_limits_attempt ON harness_model_rate_limits(compactionAttemptKey) WHERE compactionAttemptKey IS NOT NULL"
               )

             :ok =
               Txn.exec(
                 txn,
                 "CREATE INDEX harness_model_rate_limits_held ON harness_model_rate_limits(harness,host,model,releasedAt)"
               )

             :ok
           end
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message:
            "compactor_model_rate_limit_source_migration_failed: #{Exception.message(error)}"
    end
  end

  defp upgrade_session_custody_v1(db) do
    case DB.migration_transaction(
           db,
           :session_custody_v1,
           [],
           [],
           fn txn ->
             case Txn.q(txn, "SELECT shape FROM schema_stamp") do
               # Artifact process attribution runs earlier in this boot, so a
               # database from either release line arrives here as either the
               # 0.1.16 stamp (custody still to add) or the combined stamp.
               [[@artifact_process_attribution_shape]] ->
                 previous_fk_violations =
                   migration_foreign_keys_in_txn(
                     txn,
                     ~w(assignments decision_requests session_reparent_events)
                   )

                 :ok = Tightbeam.SessionReparent.upgrade_multi_in_txn(txn)
                 :ok = Tightbeam.Idempotency.upgrade_custody_in_txn(txn)

                 :ok =
                   Txn.exec(
                     txn,
                     "ALTER TABLE assignments ADD COLUMN currentOpenerSessionKey TEXT REFERENCES sessions(sessionKey)"
                   )

                 :ok =
                   Txn.exec(
                     txn,
                     "ALTER TABLE decision_requests ADD COLUMN currentRaiserSessionKey TEXT REFERENCES sessions(sessionKey)"
                   )

                 :ok =
                   Txn.exec(
                     txn,
                     "ALTER TABLE decision_requests ADD COLUMN currentExpecterSessionKey TEXT REFERENCES sessions(sessionKey)"
                   )

                 :ok =
                   Txn.exec(
                     txn,
                     "ALTER TABLE harklight_wake_deliveries ADD COLUMN currentRecipientSessionKey TEXT REFERENCES sessions(sessionKey)"
                   )

                 :ok =
                   Txn.exec(
                     txn,
                     "ALTER TABLE harklight_wake_handles ADD COLUMN currentReceiverSessionKey TEXT REFERENCES sessions(sessionKey)"
                   )

                 :ok =
                   Txn.exec(
                     txn,
                     "ALTER TABLE harklight_send_operations ADD COLUMN currentReceiverSessionKey TEXT REFERENCES sessions(sessionKey)"
                   )

                 Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                   @session_custody_artifact_process_shape,
                   System.system_time(:millisecond),
                   @artifact_process_attribution_shape
                 ])

                 if Txn.changes(txn) != 1,
                   do: raise(ShapeError, message: "session custody stamp transition lost")

                 [] =
                   migration_foreign_keys_in_txn(
                     txn,
                     ~w(assignments decision_requests session_reparent_events)
                   ) -- previous_fk_violations

                 :ok

               [[@session_custody_artifact_process_shape]] ->
                 :ok

               [[@attest_lifecycle_actor_shape]] ->
                 :ok

               [[@holder_role_shape]] ->
                 :ok

               rows ->
                 raise ShapeError,
                   message: "incompatible session custody predecessor: #{inspect(rows)}"
             end
           end
         ) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  # Users and automation file progress, completion and cannot-proceed attests
  # as well as sessions. The stored CHECK required a session actor on those
  # rows; it now allows at most one typed actor, the rule verdicts already
  # follow, and an automation attest keeps both typed actors empty like every
  # other process act. Relaxing a CHECK leaves every stored row valid, so the
  # stored definition is rewritten in place rather than the table rebuilt.
  defp upgrade_attest_lifecycle_actor(db) do
    case DB.migration_transaction(
           db,
           :attest_lifecycle_actor,
           [],
           [],
           fn txn ->
             case Txn.q(txn, "SELECT shape FROM schema_stamp") do
               [[@session_custody_artifact_process_shape]] ->
                 [[previous]] =
                   Txn.q(
                     txn,
                     "SELECT sql FROM sqlite_master WHERE type='table' AND name='attests'"
                   )

                 current = attest_lifecycle_actor_sql(previous)

                 if current == previous,
                   do:
                     raise(ShapeError,
                       message:
                         "incompatible attests table: no session-only lifecycle actor clause"
                     )

                 [[version]] = Txn.q(txn, "PRAGMA schema_version")
                 :ok = Txn.exec(txn, "PRAGMA writable_schema = ON")

                 Txn.q(
                   txn,
                   "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='attests'",
                   [current]
                 )

                 :ok = Txn.exec(txn, "PRAGMA schema_version = #{version + 1}")
                 :ok = Txn.exec(txn, "PRAGMA writable_schema = RESET")

                 Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                   @attest_lifecycle_actor_shape,
                   System.system_time(:millisecond),
                   @session_custody_artifact_process_shape
                 ])

                 if Txn.changes(txn) != 1,
                   do: raise(ShapeError, message: "attest lifecycle actor stamp transition lost")

                 :ok

               [[@attest_lifecycle_actor_shape]] ->
                 :ok

               [[@holder_role_shape]] ->
                 :ok

               rows ->
                 raise ShapeError,
                   message: "incompatible attest lifecycle actor predecessor: #{inspect(rows)}"
             end
           end
         ) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  @doc false
  def attest_lifecycle_actor_sql(sql),
    do:
      String.replace(
        sql,
        ~r/bySession IS NOT NULL AND\s+byUser IS NULL AND verdictKind IS NULL/,
        "verdictKind IS NULL AND (bySession IS NULL OR byUser IS NULL)"
      )

  # An assignment opened for a session keeps the role bound to that session at
  # open time. Older rows carry none, so the migration snapshots the unique role
  # each holder session had. It changes data only; the stamp records that the
  # backfill ran.
  @doc false
  def upgrade_holder_role_v1(db, opts \\ []) when is_list(opts) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[@holder_role_shape]] ->
               :current

             [[@attest_lifecycle_actor_shape]] ->
               affected = Tightbeam.Assignments.backfill_holder_roles_in_txn(txn)

               if Keyword.get(opts, :fail_after_backfill),
                 do: raise("forced holder-role migration interruption")

               Txn.q(txn, "UPDATE schema_stamp SET shape=?1, stampedAt=?2 WHERE shape=?3", [
                 @holder_role_shape,
                 System.system_time(:millisecond),
                 @attest_lifecycle_actor_shape
               ])

               if Txn.changes(txn) != 1,
                 do: raise(ShapeError, message: "incompatible_holder_role_v1: stamp race")

               {:migrated, affected}

             rows ->
               raise ShapeError,
                 message: "incompatible_holder_role_v1: predecessor stamp #{inspect(rows)}"
           end
         end) do
      {:ok, :current} ->
        :ok

      {:ok, {:migrated, _affected}} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message: "incompatible_holder_role_v1: upgrade failed: #{Exception.message(error)}"
    end
  end

  defp ensure_wake_assignment_index(db) do
    case DB.migration_transaction(db, :wake_assignment_index, [], [], fn txn ->
           Txn.exec(txn, "CREATE INDEX IF NOT EXISTS wakes_assignment ON wakes(assignmentId)")
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  defp ensure_assignment_parent(db) do
    case DB.migration_transaction(db, :assignment_parent, [], [], fn txn ->
           columns = Txn.q(txn, "PRAGMA table_info(assignments)")

           case Enum.find(columns, fn [_, name | _] -> name == "parentAssignmentId" end) do
             nil ->
               Txn.exec(
                 txn,
                 "ALTER TABLE assignments ADD COLUMN parentAssignmentId TEXT NULL REFERENCES assignments(id)"
               )

             [_, "parentAssignmentId", "TEXT", 0, nil, 0] ->
               :ok

             _ ->
               raise ShapeError, message: "incompatible assignment parent column"
           end

           Txn.exec(
             txn,
             "CREATE INDEX IF NOT EXISTS assignments_parent ON assignments(parentAssignmentId,state,closedAt)"
           )
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  @doc false
  def ensure_turn_chat_provenance(db) do
    case DB.migration_transaction(db, :turn_chat_provenance, [], [], fn txn ->
           turn_columns =
             Txn.q(txn, "PRAGMA table_info(turns)")
             |> Enum.map(fn [_cid, name | _rest] -> name end)

           required_turn_columns =
             ~w(seq sessionKey messageId wakeId origin prompt roleRef roleFallback assignmentId jobRef model thinkingLevel modelContext harness replyAttention status owner adapterGen requestRef error createdAt startedAt endedAt publishedAt)

           unless Enum.all?(required_turn_columns, &(&1 in turn_columns)) do
             raise ShapeError, message: "turn_chat_provenance_incompatible_shape"
           end

           if "triggerSource" not in turn_columns do
             :ok = Txn.exec(txn, "ALTER TABLE turns ADD COLUMN triggerSource TEXT")
           end

           if "batchMemberCount" not in turn_columns do
             :ok = Txn.exec(txn, "ALTER TABLE turns ADD COLUMN batchMemberCount INTEGER")
           end

           if "isBatchCarrier" not in turn_columns do
             :ok = Txn.exec(txn, "ALTER TABLE turns ADD COLUMN isBatchCarrier INTEGER")
           end

           turn_columns = Txn.q(txn, "PRAGMA table_info(turns)")

           trigger_source_column =
             Enum.find(turn_columns, fn [_cid, name | _rest] -> name == "triggerSource" end)

           batch_member_count_column =
             Enum.find(turn_columns, fn [_cid, name | _rest] -> name == "batchMemberCount" end)

           is_batch_carrier_column =
             Enum.find(turn_columns, fn [_cid, name | _rest] -> name == "isBatchCarrier" end)

           unless match?([_, "triggerSource", "TEXT", 0, nil, 0], trigger_source_column) do
             raise ShapeError, message: "turn_chat_provenance_trigger_source_incompatible_column"
           end

           unless match?([_, "batchMemberCount", "INTEGER", 0, nil, 0], batch_member_count_column) do
             raise ShapeError, message: "turn_chat_provenance_member_count_incompatible_column"
           end

           unless match?([_, "isBatchCarrier", "INTEGER", 0, nil, 0], is_batch_carrier_column) do
             raise ShapeError, message: "turn_chat_provenance_carrier_incompatible_column"
           end

           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message: "turn_chat_provenance_migration_failed: #{Exception.message(error)}"
    end
  end

  @doc false
  def ensure_neutral_turn_trigger_source(db) do
    case DB.migration_transaction(
           db,
           :neutral_turn_trigger_source,
           ["PRAGMA foreign_keys=OFF", "PRAGMA legacy_alter_table=ON"],
           ["PRAGMA legacy_alter_table=OFF", "PRAGMA foreign_keys=ON"],
           fn txn ->
             [[table_sql]] =
               Txn.q(
                 txn,
                 "SELECT sql FROM sqlite_master WHERE type='table' AND name='turns'"
               )

             case turn_trigger_source_schema!(table_sql) do
               :current ->
                 :ok

               {:legacy, legacy_source} ->
                 validate_legacy_trigger_source!(txn, legacy_source)
                 rebuild_turns_trigger_source!(txn, table_sql, legacy_source)

               :unconstrained ->
                 migrate_unconstrained_trigger_source!(txn)
             end
           end
         ) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message: "neutral_turn_trigger_source_migration_failed: #{Exception.message(error)}"
    end
  end

  defp turn_trigger_source_schema!(table_sql) do
    case Regex.run(@trigger_source_constraint_regex, table_sql, capture: :all_but_first) do
      [encoded_values] ->
        values = parse_trigger_source_values!(encoded_values)
        legacy_values = values -- @generic_trigger_sources
        generic_values = Enum.filter(values, &(&1 in @generic_trigger_sources))

        cond do
          Enum.sort(values) == Enum.sort(@neutral_trigger_sources) and
              length(values) == length(@neutral_trigger_sources) ->
            :current

          length(values) == length(@generic_trigger_sources) + 1 and
            length(Enum.uniq(values)) == length(values) and
            "human" not in values and
            Enum.sort(generic_values) == Enum.sort(@generic_trigger_sources) and
              length(legacy_values) == 1 ->
            {:legacy, hd(legacy_values)}

          true ->
            raise ShapeError,
              message: "neutral_turn_trigger_source_incompatible_constraint"
        end

      nil ->
        if Regex.match?(@trigger_source_check_marker, table_sql) do
          raise ShapeError, message: "neutral_turn_trigger_source_unknown_constraint"
        else
          :unconstrained
        end
    end
  end

  defp parse_trigger_source_values!(encoded_values) do
    values =
      Regex.scan(~r/'((?:''|[^'])*)'/, encoded_values, capture: :all_but_first)
      |> Enum.map(&hd/1)

    remainder =
      Regex.replace(~r/'(?:''|[^'])*'/, encoded_values, "")
      |> String.replace(",", "")
      |> String.trim()

    if values == [] or remainder != "" do
      raise ShapeError, message: "neutral_turn_trigger_source_malformed_constraint"
    end

    values
  end

  defp validate_legacy_trigger_source!(txn, legacy_source) do
    unrecognized =
      Txn.q(
        txn,
        """
        SELECT DISTINCT triggerSource FROM turns
        WHERE triggerSource IS NOT NULL
          AND triggerSource NOT IN ('batch','human','agent','process','other')
        ORDER BY triggerSource
        """
      )
      |> Enum.map(&hd/1)

    unless unrecognized in [[], [legacy_source]] do
      raise ShapeError, message: "neutral_turn_trigger_source_unrecognized_rows"
    end

    ensure_legacy_trigger_source_is_human!(txn, legacy_source)
  end

  defp migrate_unconstrained_trigger_source!(txn) do
    case unconstrained_turn_trigger_source!(txn) do
      :neutral_rows ->
        :ok

      {:legacy_rows, legacy_source} ->
        Txn.q(
          txn,
          "UPDATE turns SET triggerSource='human' WHERE triggerSource=?1 AND origin LIKE 'user:%'",
          [legacy_source]
        )

        :ok
    end
  end

  defp unconstrained_turn_trigger_source!(txn) do
    unrecognized =
      Txn.q(
        txn,
        """
        SELECT DISTINCT triggerSource FROM turns
        WHERE triggerSource IS NOT NULL
          AND triggerSource NOT IN ('batch','human','agent','process','other')
        ORDER BY triggerSource
        """
      )
      |> Enum.map(&hd/1)

    case unrecognized do
      [] ->
        :neutral_rows

      [legacy_source] ->
        ensure_legacy_trigger_source_is_human!(txn, legacy_source)
        {:legacy_rows, legacy_source}

      _ ->
        raise ShapeError, message: "neutral_turn_trigger_source_unrecognized_rows"
    end
  end

  defp ensure_legacy_trigger_source_is_human!(txn, legacy_source) do
    [[non_human_rows]] =
      Txn.q(
        txn,
        "SELECT COUNT(*) FROM turns WHERE triggerSource=?1 AND origin NOT LIKE 'user:%'",
        [legacy_source]
      )

    if non_human_rows != 0 do
      raise ShapeError, message: "neutral_turn_trigger_source_legacy_origin_mismatch"
    end
  end

  defp rebuild_turns_trigger_source!(txn, table_sql, legacy_source) do
    unless Regex.match?(@turns_table_name_regex, table_sql) do
      raise ShapeError, message: "neutral_turn_trigger_source_incompatible_table_name"
    end

    if Txn.q(
         txn,
         "SELECT 1 FROM sqlite_master WHERE name='turns_neutral_source_migration'"
       ) != [] do
      raise ShapeError, message: "neutral_turn_trigger_source_temporary_table_exists"
    end

    objects =
      Txn.q(
        txn,
        """
        SELECT sql FROM sqlite_master
        WHERE tbl_name='turns' AND sql IS NOT NULL AND type IN ('index','trigger')
        ORDER BY type,name
        """
      )
      |> Enum.map(&hd/1)

    columns =
      Txn.q(txn, "PRAGMA table_info(turns)")
      |> Enum.map(fn [_cid, name | _rest] -> name end)

    unless Enum.all?(~w(seq origin triggerSource), &(&1 in columns)) do
      raise ShapeError, message: "neutral_turn_trigger_source_incompatible_columns"
    end

    [[row_count]] = Txn.q(txn, "SELECT COUNT(*) FROM turns")

    high_water =
      case Txn.q(txn, "SELECT seq FROM sqlite_sequence WHERE name='turns'") do
        [[seq]] -> seq
        [] -> 0
      end

    previous_foreign_key_violations = Txn.q(txn, "PRAGMA foreign_key_check")

    migration_sql =
      Regex.replace(
        @turns_table_name_regex,
        table_sql,
        "CREATE TABLE turns_neutral_source_migration",
        global: false
      )
      |> then(fn renamed_table_sql ->
        Regex.replace(
          @trigger_source_constraint_regex,
          renamed_table_sql,
          @neutral_trigger_source_constraint,
          global: false
        )
      end)

    :ok = Txn.exec(txn, migration_sql)

    quoted_columns = Enum.map(columns, &quote_sql_identifier/1)
    column_list = Enum.join(quoted_columns, ",")

    selected_columns =
      Enum.map(columns, fn
        "triggerSource" ->
          "CASE WHEN triggerSource=?1 AND origin LIKE 'user:%' THEN 'human' ELSE triggerSource END"

        column ->
          quote_sql_identifier(column)
      end)
      |> Enum.join(",")

    Txn.q(
      txn,
      "INSERT INTO turns_neutral_source_migration (#{column_list}) SELECT #{selected_columns} FROM turns",
      [legacy_source]
    )

    :ok = Txn.exec(txn, "DROP TABLE turns")
    :ok = Txn.exec(txn, "ALTER TABLE turns_neutral_source_migration RENAME TO turns")
    Enum.each(objects, &Txn.exec(txn, &1))

    restore_turns_sequence!(txn, high_water)

    [[migrated_count]] = Txn.q(txn, "SELECT COUNT(*) FROM turns")

    [[remaining_legacy_rows]] =
      Txn.q(txn, "SELECT COUNT(*) FROM turns WHERE triggerSource=?1", [legacy_source])

    current_foreign_key_violations = Txn.q(txn, "PRAGMA foreign_key_check")

    unless migrated_count == row_count and remaining_legacy_rows == 0 and
             current_foreign_key_violations -- previous_foreign_key_violations == [] do
      raise ShapeError, message: "neutral_turn_trigger_source_migration_integrity_failed"
    end

    :ok
  end

  defp restore_turns_sequence!(txn, high_water) when high_water <= 0, do: :ok

  defp restore_turns_sequence!(txn, high_water) do
    case Txn.q(txn, "SELECT seq FROM sqlite_sequence WHERE name='turns'") do
      [[current]] when current >= high_water ->
        :ok

      [[_current]] ->
        Txn.q(txn, "UPDATE sqlite_sequence SET seq=?1 WHERE name='turns'", [high_water])
        :ok

      [] ->
        Txn.q(txn, "INSERT INTO sqlite_sequence(name,seq) VALUES ('turns',?1)", [high_water])
        :ok
    end
  end

  defp quote_sql_identifier(identifier),
    do: "\"" <> String.replace(identifier, "\"", "\"\"") <> "\""

  defp ensure_notice_batch_chat_message_format(db) do
    case DB.migration_transaction(db, :notice_batch_chat_message_format, [], [], fn txn ->
           batch_columns =
             Txn.q(txn, "PRAGMA table_info(notice_batches)")
             |> Enum.map(fn [_cid, name | _rest] -> name end)

           unless "chatMessageFormat" in batch_columns do
             :ok =
               Txn.exec(
                 txn,
                 "ALTER TABLE notice_batches ADD COLUMN chatMessageFormat TEXT " <>
                   "CHECK(chatMessageFormat IS NULL OR chatMessageFormat='member-rows-v1')"
               )
           end

           batch_columns = Txn.q(txn, "PRAGMA table_info(notice_batches)")

           format_column =
             Enum.find(batch_columns, fn [_cid, name | _rest] -> name == "chatMessageFormat" end)

           unless match?([_, "chatMessageFormat", "TEXT", 0, nil, 0], format_column) do
             raise ShapeError, message: "notice_batch_chat_message_format_incompatible_column"
           end

           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "notice_batch_chat_message_format_migration_failed: #{Exception.message(error)}"
    end
  end

  # The marker and row cursor belong only to this additive backfill. New
  # deliveries write the column in their own delivery transaction.
  def migrate_wake_delivery(db) do
    case DB.transaction(db, fn txn ->
           :ok =
             Txn.exec(txn, """
             CREATE TABLE IF NOT EXISTS wake_delivery_backfill (
               id INTEGER PRIMARY KEY CHECK(id=0),
               afterRowid INTEGER NOT NULL,
               throughRowid INTEGER NOT NULL,
               startedAt INTEGER NOT NULL,
               completedAt INTEGER
             )
             """)

           if Txn.q(txn, "SELECT 1 FROM wake_delivery_backfill WHERE id=0") == [] do
             :ok = Txn.exec(txn, "ALTER TABLE wakes ADD COLUMN deliveredTurnSeq INTEGER")

             :ok =
               Txn.exec(
                 txn,
                 "CREATE INDEX wakes_delivered_turn ON wakes(deliveredTurnSeq,firedAt)"
               )

             at = System.system_time(:millisecond)
             [[last]] = Txn.q(txn, "SELECT COALESCE(MAX(rowid),0) FROM wakes")
             Txn.q(txn, "INSERT INTO wake_delivery_backfill VALUES(0,0,?1,?2,NULL)", [last, at])

             rows =
               Txn.q(
                 txn,
                 """
                 SELECT rowid FROM wakes WHERE state='pending'
                 UNION
                 SELECT rowid FROM wakes INDEXED BY wakes_delivered_turn
                 WHERE deliveredTurnSeq IS NULL AND firedAt>=?1
                 """,
                 [at - 7 * 24 * 60 * 60 * 1_000]
               )

             stamp_wake_delivery_rows_in_txn(txn, rows)
           end

           :ok
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  @doc false
  def backfill_wake_delivery(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(
                  txn,
                  "SELECT afterRowid,throughRowid FROM wake_delivery_backfill WHERE id=0 AND completedAt IS NULL"
                ) do
             [[after_row, through_row]] ->
               rows =
                 Txn.q(
                   txn,
                   "SELECT rowid FROM wakes WHERE rowid>?1 AND rowid<=?2 ORDER BY rowid LIMIT 2000",
                   [after_row, through_row]
                 )

               stamp_wake_delivery_rows_in_txn(txn, rows)

               if length(rows) < 2000 do
                 Txn.q(
                   txn,
                   "UPDATE wake_delivery_backfill SET afterRowid=?1,completedAt=?2 WHERE id=0",
                   [through_row, System.system_time(:millisecond)]
                 )

                 :done
               else
                 Txn.q(txn, "UPDATE wake_delivery_backfill SET afterRowid=?1 WHERE id=0", [
                   rows |> List.last() |> hd()
                 ])

                 :more
               end

             [] ->
               :done
           end
         end) do
      {:ok, result} ->
        result

      {:error, %DB.Overloaded{}} = overloaded ->
        overloaded

      {:error, error} ->
        Logger.error("wake delivery backfill deferred for 5 seconds: #{inspect(error)}")
        {:error, error}
    end
  end

  defp stamp_wake_delivery_rows_in_txn(txn, rows) do
    Enum.each(rows, fn [rowid] ->
      NoticeTransition.apply_in_txn(txn, :backfill_delivery, [rowid])
    end)
  end

  # Retired sessions enter the queue in the same transaction as the marker.
  defp migrate_retired_workspace_cleanup(db) do
    case DB.transaction(db, fn txn ->
           Txn.exec(
             txn,
             "CREATE TABLE IF NOT EXISTS retired_workspace_cleanup_migration (id INTEGER PRIMARY KEY CHECK(id=0))"
           )

           if Txn.q(txn, "SELECT id FROM retired_workspace_cleanup_migration") == [] do
             Txn.exec(txn, """
             CREATE TABLE retired_workspace_cleanup (
               sessionKey TEXT PRIMARY KEY, completed INTEGER NOT NULL DEFAULT 0,
               nextAt INTEGER NOT NULL DEFAULT 0, archivePath TEXT, report TEXT,
               reason TEXT, attempts INTEGER NOT NULL DEFAULT 0
             );
             CREATE INDEX retired_workspace_cleanup_due ON retired_workspace_cleanup(completed,nextAt);
             CREATE TRIGGER retired_workspace_cleanup_enqueue AFTER UPDATE OF state ON sessions
             WHEN NEW.state='retired' AND OLD.state<>'retired'
             BEGIN
               INSERT OR IGNORE INTO retired_workspace_cleanup(sessionKey) VALUES(NEW.sessionKey);
             END;
             INSERT INTO retired_workspace_cleanup(sessionKey) SELECT sessionKey FROM sessions WHERE state='retired';
             INSERT INTO retired_workspace_cleanup_migration(id) VALUES(0);
             """)
           end

           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        Logger.error("retired workspace cleanup migration deferred: #{inspect(error)}")
        :ok
    end
  end

  @source_client_column """
  sourceClientIdentity TEXT CHECK (
    sourceClientIdentity IS NULL OR (
      json_valid(sourceClientIdentity) AND json_type(sourceClientIdentity)='object'
      AND json_type(sourceClientIdentity,'$.targetSessionKey')='text'
      AND json_type(sourceClientIdentity,'$.deviceId')='text'
      AND json_type(sourceClientIdentity,'$.clientMessageId')='text'
      AND json_type(sourceClientIdentity,'$.sourceWakeId')='text'
      AND json_type(sourceClientIdentity,'$.payloadSha256')='text'
      AND length(json_extract(sourceClientIdentity,'$.payloadSha256'))=64
      AND json_type(sourceClientIdentity,'$.createdAt')='integer'
      AND json_extract(sourceClientIdentity,'$.createdAt')>=0
      AND json_extract(sourceClientIdentity,'$.sourceWakeId')=wakeId
    )
  )
  """
  @source_address_column "sourceAddress TEXT CHECK (sourceAddress IS NULL OR length(trim(sourceAddress))>0)"
  @source_visibility_column "sourceVisibilityScope TEXT CHECK (sourceVisibilityScope IS NULL OR length(trim(sourceVisibilityScope))>0)"
  @source_attachments_column "sourceAttachments TEXT CHECK (sourceAttachments IS NULL OR json_valid(sourceAttachments))"
  @source_client_index """
  CREATE UNIQUE INDEX notice_source_client_identity ON wakes (
    json_extract(sourceClientIdentity,'$.targetSessionKey'),
    json_extract(sourceClientIdentity,'$.deviceId'),
    json_extract(sourceClientIdentity,'$.clientMessageId')
  ) WHERE sourceClientIdentity IS NOT NULL
  """

  # Move payload authority onto the editable source itself. Each historical row
  # is copied before its table is dropped; the successor stamp commits with it.
  # Retired selections remain exact historical evidence, never delivery authority.
  defp upgrade_notice_source_payload(db) do
    case DB.migration_transaction(
           db,
           :notice_source_payload,
           ["PRAGMA foreign_keys=OFF", "PRAGMA legacy_alter_table=ON"],
           ["PRAGMA legacy_alter_table=OFF", "PRAGMA foreign_keys=ON"],
           fn txn ->
             case Txn.q(txn, "SELECT shape FROM schema_stamp") do
               [[@notice_source_payload_shape]] ->
                 validate_notice_source_payload_in_txn!(txn)

               [[shape]]
               when shape in [
                      @decision_request_row_schema_shape,
                      @launch_preparation_boot_shape,
                      @session_identity_shape,
                      @closed_assignment_reconciliation_shape,
                      @session_custody_shape,
                      @artifact_process_attribution_shape,
                      @session_custody_artifact_process_shape,
                      @attest_lifecycle_actor_shape,
                      @holder_role_shape,
                      @evidence_release_shape
                    ] ->
                 validate_notice_source_payload_in_txn!(txn)

               [[@assignment_source_replacement_shape]] ->
                 previous_fk_violations =
                   Tightbeam.Schema.migration_foreign_keys_in_txn(
                     txn,
                     ~w(wakes notice_batch_members)
                   )

                 unless Txn.q(
                          txn,
                          "SELECT name FROM pragma_table_info('wakes') WHERE name IN ('sourceAttachments','sourceClientIdentity','sourceVisibilityScope','sourceAddress')"
                        ) == [] do
                   raise ShapeError,
                     message: "incompatible_notice_source_payload: unstamped source columns"
                 end

                 present =
                   for {name, expected} <-
                         Tightbeam.NoticeBatcher.previous_source_payload_objects(),
                       reduce: [] do
                     names ->
                       case Txn.q(
                              txn,
                              "SELECT sql FROM sqlite_master WHERE type='table' AND name=?1",
                              [name]
                            ) do
                         [] ->
                           names

                         [[sql]] ->
                           unless normalize_schema_sql(sql) == normalize_schema_sql(expected),
                             do:
                               raise(ShapeError,
                                 message: "incompatible_notice_source_payload: malformed #{name}"
                               )

                           unless Txn.q(
                                    txn,
                                    "SELECT name FROM sqlite_master WHERE tbl_name=?1 AND type IN ('index','trigger') AND sql IS NOT NULL",
                                    [name]
                                  ) == [],
                                  do:
                                    raise(ShapeError,
                                      message:
                                        "incompatible_notice_source_payload: unknown objects on #{name}"
                                    )

                           unless Txn.q(
                                    txn,
                                    "SELECT name FROM sqlite_master WHERE sql LIKE ?1 AND name<>?2 AND sql IS NOT NULL
                                    AND NOT (?2='notice_delivery_policies' AND name='notice_batch_members')",
                                    ["%#{name}%", name]
                                  ) == [],
                                  do:
                                    raise(ShapeError,
                                      message:
                                        "incompatible_notice_source_payload: external dependency on #{name}"
                                    )

                           [name | names]
                       end
                   end

                 if Txn.q(
                      txn,
                      "SELECT name FROM sqlite_master WHERE name='notice_source_client_identity'"
                    ) != [],
                    do:
                      raise(ShapeError,
                        message: "incompatible_notice_source_payload: unstamped client index"
                      )

                 validate_notice_source_recognition_in_txn!(txn)

                 :ok = Txn.exec(txn, "ALTER TABLE wakes ADD COLUMN " <> @source_client_column)

                 :ok =
                   Txn.exec(txn, "ALTER TABLE wakes ADD COLUMN " <> @source_attachments_column)

                 :ok = Txn.exec(txn, @source_client_index)
                 :ok = Txn.exec(txn, "ALTER TABLE wakes ADD COLUMN " <> @source_visibility_column)
                 :ok = Txn.exec(txn, "ALTER TABLE wakes ADD COLUMN " <> @source_address_column)
                 retire_notice_policy_storage_in_txn!(txn, present)

                 if "staged_message_dedupes" in present do
                   rows =
                     Txn.q(
                       txn,
                       "SELECT targetSessionKey,deviceId,clientMessageId,sourceWakeId,payloadSha256,createdAt FROM staged_message_dedupes"
                     )

                   for [target, device, client, wake, hash, created] <- rows do
                     identity = %{
                       "targetSessionKey" => target,
                       "deviceId" => device,
                       "clientMessageId" => client,
                       "sourceWakeId" => wake,
                       "payloadSha256" => hash,
                       "createdAt" => created
                     }

                     Txn.exec(txn, "SAVEPOINT source_client")

                     try do
                       :ok =
                         Tightbeam.NoticeBatcher.persist_source_client_in_txn(txn, wake, identity)

                       Txn.exec(txn, "RELEASE source_client")

                       Txn.q(txn, "DELETE FROM staged_message_dedupes WHERE sourceWakeId=?1", [
                         wake
                       ])
                     rescue
                       error ->
                         Txn.exec(txn, "ROLLBACK TO source_client")
                         Txn.exec(txn, "RELEASE source_client")

                         Logger.warning(
                           "notice source #{wake} client migration unresolved: #{inspect(error.__struct__)}: #{notice_source_failure(:client, error)}"
                         )
                     end
                   end
                 end

                 if "notice_batch_source_attachments" in present do
                   rows =
                     Txn.q(
                       txn,
                       "SELECT sourceWakeId,attachments FROM notice_batch_source_attachments"
                     )

                   for [wake, encoded] <- rows do
                     Txn.exec(txn, "SAVEPOINT source_attachment")

                     try do
                       Txn.q(
                         txn,
                         "UPDATE wakes SET sourceAttachments=?2 WHERE wakeId=?1 AND sourceAttachments IS NULL",
                         [wake, encoded]
                       )

                       if Txn.changes(txn) != 1, do: raise("attachment source missing")
                       Txn.exec(txn, "RELEASE source_attachment")

                       Txn.q(
                         txn,
                         "DELETE FROM notice_batch_source_attachments WHERE sourceWakeId=?1",
                         [wake]
                       )
                     rescue
                       error ->
                         Txn.exec(txn, "ROLLBACK TO source_attachment")
                         Txn.exec(txn, "RELEASE source_attachment")

                         Logger.warning(
                           "notice source #{wake} attachment migration unresolved: #{inspect(error.__struct__)}: #{notice_source_failure(:attachment, error)}"
                         )
                     end
                   end
                 end

                 for name <- present do
                   [[remaining]] = Txn.q(txn, "SELECT COUNT(*) FROM #{name}")

                   if remaining > 0 and name != "notice_batching_lane_policies" do
                     Txn.exec(txn, "ALTER TABLE #{name} RENAME TO #{name}_unresolved")
                   else
                     Txn.exec(txn, "DROP TABLE #{name}")
                   end
                 end

                 unless Tightbeam.Schema.migration_foreign_keys_in_txn(
                          txn,
                          ~w(wakes notice_batch_members)
                        ) -- previous_fk_violations == [],
                        do:
                          raise(ShapeError,
                            message: "incompatible_notice_source_payload: invalid foreign keys"
                          )

                 Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                   @notice_source_payload_shape,
                   System.system_time(:millisecond),
                   @assignment_source_replacement_shape
                 ])

                 unless Txn.changes(txn) == 1,
                   do:
                     raise(ShapeError, message: "incompatible_notice_source_payload: stamp race")

                 validate_notice_source_payload_in_txn!(txn)

               rows ->
                 raise ShapeError,
                   message: "incompatible_notice_source_payload: predecessor #{inspect(rows)}"
             end
           end
         ) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message: "notice source payload migration rolled back: #{Exception.message(error)}"
    end
  end

  defp validate_notice_source_payload_in_txn!(txn) do
    [[sql]] = Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='table' AND name='wakes'")

    for definition <- [
          @source_client_column,
          @source_attachments_column,
          @source_visibility_column,
          @source_address_column
        ] do
      unless String.contains?(normalize_schema_sql(sql), normalize_schema_sql(definition)),
        do:
          raise(ShapeError,
            message: "incompatible_notice_source_payload: malformed source columns"
          )
    end

    case Txn.q(
           txn,
           "SELECT sql FROM sqlite_master WHERE type='index' AND name='notice_source_client_identity'"
         ) do
      [[sql]] ->
        unless normalize_schema_sql(sql) == normalize_schema_sql(@source_client_index),
          do:
            raise(ShapeError,
              message: "incompatible_notice_source_payload: malformed client index"
            )

      _ ->
        raise ShapeError, message: "incompatible_notice_source_payload: missing client index"
    end

    unless Txn.q(
             txn,
             "SELECT name FROM sqlite_master WHERE name IN ('staged_message_dedupes','notice_batch_source_attachments','notice_delivery_policies','notice_batching_lane_policies')"
           ) == [],
           do:
             raise(ShapeError,
               message: "incompatible_notice_source_payload: retired payload tables remain"
             )

    [[members]] =
      Txn.q(
        txn,
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='notice_batch_members'"
      )

    unless normalize_schema_sql(
             String.replace(members, ~s("notice_batch_members"), "notice_batch_members")
           ) ==
             normalize_schema_sql(Tightbeam.NoticeBatcher.source_member_ddl()),
           do:
             raise(ShapeError,
               message: "incompatible_notice_source_payload: malformed source members"
             )

    validate_notice_source_recognition_in_txn!(txn)
  end

  defp validate_notice_source_recognition_in_txn!(txn) do
    Txn.q(
      txn,
      "SELECT wakeId FROM wakes WHERE state='pending' AND consumer='prompt' AND conditionKind IS NOT NULL AND firedBy='condition' AND recognitionEvidence IS NULL"
    )
    |> Enum.each(fn [id] ->
      Logger.warning(
        "wake #{id} unavailable: unsupported_pending_condition_recognition; missing recognition evidence"
      )
    end)

    :ok
  end

  defp notice_source_failure(:client, %DB.Error{
         message: "source_client_identity_already_bound_or_missing"
       }),
       do: "source_client_identity_already_bound_or_missing"

  defp notice_source_failure(:attachment, %RuntimeError{message: "attachment source missing"}),
    do: "attachment source missing"

  defp notice_source_failure(:policy, %RuntimeError{message: "policy source missing"}),
    do: "policy source missing"

  defp notice_source_failure(:client, _error), do: "client identity copy failed"
  defp notice_source_failure(:attachment, _error), do: "attachment copy failed"
  defp notice_source_failure(:policy, _error), do: "policy copy failed"

  defp retire_notice_policy_storage_in_txn!(txn, present) do
    if "notice_delivery_policies" in present do
      rows =
        Txn.q(
          txn,
          "SELECT policyRef,sourceWakeId,recipientAddress,sessionKey,targetRole,visibilityScope,policyRevision,deadlineAt,enabled,createdAt FROM notice_delivery_policies ORDER BY policyRef"
        )

      keys =
        ~w(policyRef sourceWakeId recipientAddress sessionKey targetRole visibilityScope policyRevision deadlineAt enabled createdAt)

      for [ref, wake, address, _session, _role, scope | _] = row <- rows do
        Txn.exec(txn, "SAVEPOINT source_policy")

        try do
          Txn.q(
            txn,
            "UPDATE wakes SET sourceVisibilityScope=?2,sourceAddress=?3 WHERE wakeId=?1 AND sourceVisibilityScope IS NULL",
            [wake, scope, address]
          )

          if Txn.changes(txn) != 1, do: raise("policy source missing")

          Tightbeam.EventLog.lifecycle_in_txn(
            txn,
            "notice_source_policy_retired",
            ref,
            JSON.encode!(Map.new(Enum.zip(keys, row)))
          )

          Txn.exec(txn, "RELEASE source_policy")
          Txn.q(txn, "DELETE FROM notice_delivery_policies WHERE policyRef=?1", [ref])
        rescue
          error ->
            Txn.exec(txn, "ROLLBACK TO source_policy")
            Txn.exec(txn, "RELEASE source_policy")

            Logger.warning(
              "notice policy #{ref} source #{wake} migration unresolved: #{inspect(error.__struct__)}: #{notice_source_failure(:policy, error)}"
            )
        end
      end
    end

    if "notice_batching_lane_policies" in present do
      keys =
        ~w(recipientAddress visibilityScope enabled policyRevision policyRef selectedBy cause selectedAt)

      for row <-
            Txn.q(
              txn,
              "SELECT recipientAddress,visibilityScope,enabled,policyRevision,policyRef,selectedBy,cause,selectedAt FROM notice_batching_lane_policies ORDER BY recipientAddress,visibilityScope"
            ) do
        Tightbeam.EventLog.lifecycle_in_txn(
          txn,
          "notice_lane_policy_retired",
          Enum.at(row, 4),
          JSON.encode!(Map.new(Enum.zip(keys, row)))
        )
      end
    end

    [[actual]] =
      Txn.q(
        txn,
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='notice_batch_members'"
      )

    actual =
      normalize_schema_sql(
        String.replace(actual, ~s("notice_batch_members"), "notice_batch_members")
      )

    current = Tightbeam.NoticeBatcher.source_member_ddl()
    predecessor = Tightbeam.NoticeBatcher.previous_source_member_ddl()

    cond do
      actual == normalize_schema_sql(current) ->
        :ok

      actual == normalize_schema_sql(predecessor) ->
        objects =
          Txn.q(
            txn,
            "SELECT type,name,sql FROM sqlite_master WHERE tbl_name='notice_batch_members' AND sql IS NOT NULL AND type IN ('index','trigger') ORDER BY type,name"
          )
          # The additive runtime lookup index is rebuilt after every migration;
          # the table rebuild below drops it with the old table.
          |> Enum.reject(&match?(["index", "notice_batch_members_source", _], &1))

        expected_index =
          "CREATE INDEX IF NOT EXISTS notice_batch_members_batch ON notice_batch_members(batchId, publicationSeq)"

        unless match?([["index", "notice_batch_members_batch", _]], objects) and
                 normalize_schema_sql(objects |> hd() |> List.last()) ==
                   normalize_schema_sql(expected_index),
               do:
                 raise(ShapeError,
                   message: "incompatible_notice_source_payload: unknown member objects"
                 )

        unless Txn.q(
                 txn,
                 "SELECT name FROM sqlite_master WHERE name='notice_source_members_migration'"
               ) == [],
               do:
                 raise(ShapeError,
                   message: "incompatible_notice_source_payload: member migration object exists"
                 )

        before = Txn.q(txn, "SELECT rowid,* FROM notice_batch_members ORDER BY rowid")

        :ok =
          Txn.exec(
            txn,
            String.replace(current, "notice_batch_members", "notice_source_members_migration")
          )

        :ok =
          Txn.exec(
            txn,
            "INSERT INTO notice_source_members_migration (rowid,memberId,batchId,sourceWakeId,policyRef,recipientAddress,visibilityScope,publicationSeq,policyRevision,senderPrincipal,cause,class,payload,renderedBytes,state,addedAt,canceledAt,cancellationRef) SELECT rowid,* FROM notice_batch_members"
          )

        # Explicit rowid is preserved as well as every member payload and history slot.
        after_rows =
          Txn.q(txn, "SELECT rowid,* FROM notice_source_members_migration ORDER BY rowid")

        unless before == after_rows,
          do:
            raise(ShapeError, message: "incompatible_notice_source_payload: member bytes changed")

        :ok =
          Txn.exec(
            txn,
            "DROP TABLE notice_batch_members; ALTER TABLE notice_source_members_migration RENAME TO notice_batch_members"
          )

        :ok = Txn.exec(txn, objects |> hd() |> List.last())

      true ->
        raise ShapeError,
          message: "incompatible_notice_source_payload: malformed predecessor members"
    end
  end

  @wake_retry_previous_ddl """
  CREATE TABLE wake_retry_attempts (
    wakeId TEXT PRIMARY KEY REFERENCES wakes(wakeId),
    rootWakeId TEXT NOT NULL REFERENCES wakes(wakeId),
    predecessorWakeId TEXT UNIQUE REFERENCES wakes(wakeId),
    attempt INTEGER NOT NULL CHECK (attempt >= 0),
    sourceTurnSeq INTEGER UNIQUE REFERENCES turns(seq),
    outcome TEXT NOT NULL CHECK (outcome IN ('pending','failed','acted','canceled')),
    retryWakeId TEXT UNIQUE REFERENCES wakes(wakeId),
    observedAt INTEGER NOT NULL,
    UNIQUE (rootWakeId, attempt)
  );
  """
  @wake_retry_source_scoped_ddl """
  CREATE TABLE wake_retry_attempts (
    wakeId TEXT PRIMARY KEY REFERENCES wakes(wakeId),
    rootWakeId TEXT NOT NULL REFERENCES wakes(wakeId),
    predecessorWakeId TEXT UNIQUE REFERENCES wakes(wakeId),
    attempt INTEGER NOT NULL CHECK (attempt >= 0),
    sourceTurnSeq INTEGER REFERENCES turns(seq),
    outcome TEXT NOT NULL CHECK (outcome IN ('pending','failed','acted','canceled')),
    retryWakeId TEXT UNIQUE REFERENCES wakes(wakeId),
    observedAt INTEGER NOT NULL,
    UNIQUE (rootWakeId, attempt), UNIQUE (rootWakeId, sourceTurnSeq)
  );
  """
  @wake_retry_root_index_ddl "CREATE INDEX wake_retry_root ON wake_retry_attempts (rootWakeId, attempt)"

  defp wake_retry_source_scope_shape(ddl) do
    actual =
      ddl
      |> String.replace(~s("wake_retry_attempts"), "wake_retry_attempts")
      |> normalize_schema_sql()

    cond do
      actual == normalize_schema_sql(@wake_retry_source_scoped_ddl) -> :source_scoped
      actual == normalize_schema_sql(@wake_retry_previous_ddl) -> :predecessor
      true -> :incompatible
    end
  end

  # A failed carrier is one invocation of several independent semantic sources.
  # Each source retains its own retry root and may bind to that same invocation.
  # Qualify the exact historical/current table; preserve rows and all other guards.
  # This final pass runs only after predecessor qualifications have succeeded.
  defp migrate_wake_retry_source_scope(db) do
    case DB.migration_transaction(
           db,
           :wake_retry_source_scope,
           ["PRAGMA foreign_keys=OFF", "PRAGMA legacy_alter_table=ON"],
           ["PRAGMA legacy_alter_table=OFF", "PRAGMA foreign_keys=ON"],
           fn txn ->
             [[actual]] =
               Txn.q(
                 txn,
                 "SELECT sql FROM sqlite_master WHERE type='table' AND name='wake_retry_attempts'"
               )

             objects =
               Txn.q(txn, """
               SELECT type,name,sql FROM sqlite_master
               WHERE tbl_name='wake_retry_attempts' AND sql IS NOT NULL AND type IN ('index','trigger')
               ORDER BY type,name
               """)

             unless match?([["index", "wake_retry_root", _]], objects) and
                      normalize_schema_sql(objects |> hd() |> List.last()) ==
                        normalize_schema_sql(@wake_retry_root_index_ddl) do
               raise ShapeError,
                 message: "incompatible_wake_retry_source_scope: unknown table-bound objects"
             end

             root_index_sql = objects |> hd() |> List.last()

             case wake_retry_source_scope_shape(actual) do
               :source_scoped ->
                 :ok

               :predecessor ->
                 previous_fk_violations =
                   Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wake_retry_attempts))

                 unless Txn.q(
                          txn,
                          "SELECT name FROM sqlite_master WHERE name='wake_retry_attempts_source_scope'"
                        ) == [] do
                   raise ShapeError,
                     message:
                       "incompatible_wake_retry_source_scope: temporary object already exists"
                 end

                 target =
                   String.replace(
                     @wake_retry_source_scoped_ddl,
                     "wake_retry_attempts",
                     "wake_retry_attempts_source_scope"
                   )

                 :ok = Txn.exec(txn, target)

                 :ok =
                   Txn.exec(txn, """
                   INSERT INTO wake_retry_attempts_source_scope
                     (rowid,wakeId,rootWakeId,predecessorWakeId,attempt,sourceTurnSeq,outcome,retryWakeId,observedAt)
                   SELECT rowid,wakeId,rootWakeId,predecessorWakeId,attempt,sourceTurnSeq,outcome,retryWakeId,observedAt
                   FROM wake_retry_attempts;
                   DROP TABLE wake_retry_attempts;
                   ALTER TABLE wake_retry_attempts_source_scope RENAME TO wake_retry_attempts;
                   """)

                 # Preserve the qualified predecessor index's exact stored SQL.
                 :ok = Txn.exec(txn, root_index_sql)

                 unless Tightbeam.Schema.migration_foreign_keys_in_txn(
                          txn,
                          ~w(wake_retry_attempts)
                        ) -- previous_fk_violations == [] do
                   raise ShapeError,
                     message:
                       "incompatible_wake_retry_source_scope: invalid retry lineage references"
                 end

                 :ok

               :incompatible ->
                 raise ShapeError,
                   message: "incompatible_wake_retry_source_scope: malformed retry table"
             end
           end
         ) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "wake retry source migration failed and rolled back: #{Exception.message(error)}"
    end
  end

  # Build the exact receipt access path in migration context before runtime.
  defp ensure_claim_resume_receipt_index(db) do
    case DB.migration_transaction(db, :claim_resume_receipt_index, [], [], fn txn ->
           Txn.exec(txn, """
           CREATE INDEX IF NOT EXISTS events_resume_claim_turn
           ON events(sessionKey, json_extract(payload,'$.turnSeq'), id)
           WHERE verb='resume-claim-committed'
           """)
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message: "claim recovery receipt index migration failed: #{Exception.message(error)}"
    end
  end

  # Additive access paths, built before runtime consumers start. A copied
  # predecessor can contain tens of millions of lifecycle rows; index creation
  # belongs to the unbounded migration context, never an ordinary DB call.
  # Both indexes commit together, and IF NOT EXISTS makes restart inexpensive.
  defp ensure_lifecycle_runtime_indexes(db) do
    indexes = [
      {"lifecycle_events_subject_kind",
       """
       CREATE INDEX IF NOT EXISTS lifecycle_events_subject_kind
       ON lifecycle_events(subject, kind)
       """},
      {"lifecycle_events_custody_kind_id",
       """
       CREATE INDEX IF NOT EXISTS lifecycle_events_custody_kind_id
       ON lifecycle_events(kind, id)
       WHERE kind='session_custody_transferred'
       """},
      {"lifecycle_events_idle_cleanup_kind_id",
       """
       CREATE INDEX IF NOT EXISTS lifecycle_events_idle_cleanup_kind_id
       ON lifecycle_events(kind, id)
       WHERE kind='idle_cleanup_pending_observed'
       """}
    ]

    # The idle-cleanup occurrence read filters JSON after selecting its kind.
    # Keep that evaluation in the read: an expression index would impose a new
    # JSON-validity constraint on this otherwise free-form lifecycle relation.
    # This small partial index excludes unrelated history and preserves latest
    # id ordering without indexing every event a second time.
    case DB.migration_transaction(db, :lifecycle_runtime_indexes, [], [], fn txn ->
           Enum.each(indexes, fn {name, sql} ->
             started = System.monotonic_time(:millisecond)
             Logger.info("database migration lifecycle index #{name}: begin")
             :ok = Txn.exec(txn, sql)
             elapsed = System.monotonic_time(:millisecond) - started

             Logger.info(
               "database migration lifecycle index #{name}: finished elapsed_ms=#{elapsed}"
             )
           end)

           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message: "lifecycle runtime index migration failed: #{Exception.message(error)}"
    end
  end

  # Idle cleanup examines per-session activity inside each sweep transaction.
  # These paths make each activity source a keyed lookup instead of a table scan;
  # the assignment work-item path also bounds the cleanup custody check.
  defp ensure_idle_cleanup_runtime_indexes(db) do
    indexes = [
      {"supervision_entitlements_due",
       "CREATE INDEX IF NOT EXISTS supervision_entitlements_due " <>
         "ON supervision_entitlements(state, dueAt, assignmentId)"},
      {"idle_cleanup_assignments_activity",
       "CREATE INDEX IF NOT EXISTS idle_cleanup_assignments_activity " <>
         "ON assignments(holderKey, state, openedAt DESC, id DESC)"},
      {"idle_cleanup_assignments_closed_activity",
       "CREATE INDEX IF NOT EXISTS idle_cleanup_assignments_closed_activity " <>
         "ON assignments(holderKey, state, closedAt DESC, id DESC)"},
      {"idle_cleanup_assignments_work_item",
       "CREATE INDEX IF NOT EXISTS idle_cleanup_assignments_work_item " <>
         "ON assignments(workItemId, state, holderKey)"},
      {"idle_cleanup_attests_activity",
       "CREATE INDEX IF NOT EXISTS idle_cleanup_attests_activity " <>
         "ON attests(bySession, ts DESC, id DESC)"},
      {"idle_cleanup_wakes_created_activity",
       "CREATE INDEX IF NOT EXISTS idle_cleanup_wakes_created_activity " <>
         "ON wakes(creatorSessionKey, createdAt DESC, wakeId DESC)"},
      {"idle_cleanup_wakes_fired_activity",
       "CREATE INDEX IF NOT EXISTS idle_cleanup_wakes_fired_activity " <>
         "ON wakes(sessionKey, firedAt DESC, wakeId DESC) WHERE firedAt IS NOT NULL"},
      {"idle_cleanup_wakes_pending_session",
       "CREATE INDEX IF NOT EXISTS idle_cleanup_wakes_pending_session " <>
         "ON wakes(sessionKey, wakeId) WHERE state='pending' AND consumer='prompt'"}
    ]

    case DB.migration_transaction(db, :idle_cleanup_runtime_indexes, [], [], fn txn ->
           Enum.each(indexes, fn {name, sql} ->
             started = System.monotonic_time(:millisecond)
             Logger.info("database migration idle-cleanup index #{name}: begin")
             :ok = Txn.exec(txn, sql)
             elapsed = System.monotonic_time(:millisecond) - started

             Logger.info(
               "database migration idle-cleanup index #{name}: finished elapsed_ms=#{elapsed}"
             )
           end)

           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message: "idle-cleanup runtime index migration failed: #{Exception.message(error)}"
    end
  end

  # Delivery-history lookups by source wake (NoticeBatcher.source_delivered_sql/1
  # and source_deliveries_sql/1). An explicit index, so these lookups do not
  # depend on the table carrying a composite UNIQUE that leads with it. It is
  # an access path only: if building it fails, the gateway logs that and still
  # runs (the lookups then use the table's composite UNIQUE index). Only a
  # migration transaction that cannot run at all refuses the boot.
  defp ensure_notice_delivery_runtime_indexes(db) do
    sql =
      "CREATE INDEX IF NOT EXISTS notice_batch_members_source " <>
        "ON notice_batch_members(sourceWakeId)"

    case DB.migration_transaction(db, :notice_delivery_runtime_indexes, [], [], fn txn ->
           started = System.monotonic_time(:millisecond)

           Logger.info(
             "database migration notice delivery index notice_batch_members_source: begin"
           )

           try do
             :ok = Txn.exec(txn, sql)
             elapsed = System.monotonic_time(:millisecond) - started

             Logger.info(
               "database migration notice delivery index notice_batch_members_source: " <>
                 "finished elapsed_ms=#{elapsed}"
             )

             :ok
           rescue
             error ->
               Logger.warning(
                 "notice delivery index notice_batch_members_source was not built; " <>
                   "continuing without it: #{inspect(error.__struct__)}: index creation failed"
               )

               :skipped
           end
         end) do
      {:ok, _outcome} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message: "notice delivery runtime index migration failed: #{Exception.message(error)}"
    end
  end

  # Public REST collections use stable keyset predicates. Build their order
  # paths through the same post-qualification migration lane as other additive
  # runtime indexes so ordinary reads never fall back to materializing history.
  defp ensure_rest_collection_indexes(db) do
    indexes = [
      {"sessions_rest_created_order",
       "CREATE INDEX IF NOT EXISTS sessions_rest_created_order " <>
         "ON sessions(createdAt, sessionKey)"},
      {"sessions_rest_owner_created_order",
       "CREATE INDEX IF NOT EXISTS sessions_rest_owner_created_order " <>
         "ON sessions(ownerUserId, createdAt, sessionKey)"},
      {"sessions_rest_stream_owner_order",
       "CREATE INDEX IF NOT EXISTS sessions_rest_stream_owner_order " <>
         "ON sessions(ownerUserId, state, orderIndex, createdAt, sessionKey)"},
      {"wakes_rest_session_created_order",
       "CREATE INDEX IF NOT EXISTS wakes_rest_session_created_order " <>
         "ON wakes(sessionKey, createdAt, wakeId)"},
      {"wakes_rest_created_order",
       "CREATE INDEX IF NOT EXISTS wakes_rest_created_order " <>
         "ON wakes(createdAt, wakeId)"},
      {"assignments_rest_opened_order",
       "CREATE INDEX IF NOT EXISTS assignments_rest_opened_order " <>
         "ON assignments(openedAt DESC, id DESC)"},
      {"attests_rest_assignment_status",
       "CREATE INDEX IF NOT EXISTS attests_rest_assignment_status " <>
         "ON attests(assignmentId, kind, verdictKind)"},
      {"work_items_rest_created_order",
       "CREATE INDEX IF NOT EXISTS work_items_rest_created_order " <>
         "ON work_items(createdAt, id)"},
      {"work_items_rest_owner_order",
       "CREATE INDEX IF NOT EXISTS work_items_rest_owner_order " <>
         "ON work_items(ownerUserId, createdAt, id)"},
      {"work_items_rest_state_order",
       "CREATE INDEX IF NOT EXISTS work_items_rest_state_order " <>
         "ON work_items(state, createdAt, id)"},
      {"work_items_rest_created_session_order",
       "CREATE INDEX IF NOT EXISTS work_items_rest_created_session_order " <>
         "ON work_items(createdBySession, createdAt, id)"},
      {"work_items_rest_created_user_order",
       "CREATE INDEX IF NOT EXISTS work_items_rest_created_user_order " <>
         "ON work_items(createdByUser, createdAt, id)"},
      {"work_items_rest_bug_order",
       "CREATE INDEX IF NOT EXISTS work_items_rest_bug_order " <>
         "ON work_items(isBug, createdAt, id)"},
      {"work_items_rest_spec_order",
       "CREATE INDEX IF NOT EXISTS work_items_rest_spec_order " <>
         "ON work_items(specRefName, createdAt, id)"}
    ]

    case DB.migration_transaction(db, :rest_collection_indexes, [], [], fn txn ->
           Enum.each(indexes, fn {_name, sql} -> :ok = Txn.exec(txn, sql) end)
           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message: "REST collection index migration failed: #{Exception.message(error)}"
    end
  end

  # This is a separate migration because existing databases may already have
  # recorded the original REST collection indexes. Bulk wake pages need the
  # global cursor order in addition to the per-session order above.
  defp ensure_rest_wake_collection_indexes(db) do
    indexes = [
      {"wakes_rest_created_order",
       "CREATE INDEX IF NOT EXISTS wakes_rest_created_order " <>
         "ON wakes(createdAt, wakeId)"},
      {"wakes_wait_links_item",
       "CREATE INDEX IF NOT EXISTS wakes_wait_links_item ON wakes(work_item_id,createdAt,wakeId)"}
    ]

    case DB.migration_transaction(db, :rest_wake_collection_indexes, [], [], fn txn ->
           Enum.each(indexes, fn {_name, sql} -> :ok = Txn.exec(txn, sql) end)
           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message: "REST wake collection index migration failed: #{Exception.message(error)}"
    end
  end

  defp ensure_wait_links_indexes(db) do
    indexes = [
      {"wakes_wait_pending_item",
       "CREATE INDEX IF NOT EXISTS wakes_wait_pending_item ON wakes(work_item_id,createdAt,wakeId) WHERE state='pending'"},
      {"wakes_wait_pending_assignment",
       "CREATE INDEX IF NOT EXISTS wakes_wait_pending_assignment ON wakes(assignmentId,createdAt,wakeId) WHERE state='pending'"},
      {"wakes_wait_pending_session",
       "CREATE INDEX IF NOT EXISTS wakes_wait_pending_session ON wakes(sessionKey,createdAt,wakeId) WHERE state='pending'"},
      {"cannot_proceed_wait_assignment",
       "CREATE INDEX IF NOT EXISTS cannot_proceed_wait_assignment ON assignment_cannot_proceed(assignmentId,createdAt,id)"},
      {"decision_requests_wait_item",
       "CREATE INDEX IF NOT EXISTS decision_requests_wait_item ON decision_requests(CASE WHEN json_valid(context) THEN json_extract(context,'$.workItemId') END)"},
      {"decision_requests_wait_raiser",
       "CREATE INDEX IF NOT EXISTS decision_requests_wait_raiser ON decision_requests(COALESCE(currentRaiserSessionKey,raiserSessionKey),raisedAt,id)"},
      {"turns_wait_item", "CREATE INDEX IF NOT EXISTS turns_wait_item ON turns(jobRef,status)"},
      {"turns_wait_assignment",
       "CREATE INDEX IF NOT EXISTS turns_wait_assignment ON turns(assignmentId,status)"}
    ]

    case DB.migration_transaction(db, :wait_links_indexes, [], [], fn txn ->
           Enum.each(indexes, fn {_name, sql} -> :ok = Txn.exec(txn, sql) end)
           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError, message: "Wait link index migration failed: #{Exception.message(error)}"
    end
  end

  # Keep decision-request keyset pages on indexed filter and order paths.
  # This is a separate migration so databases that already recorded
  # :rest_collection_indexes still receive these access paths.
  defp ensure_decision_request_collection_indexes(db) do
    indexes = [
      {"decision_requests_rest_raised_order",
       "CREATE INDEX IF NOT EXISTS decision_requests_rest_raised_order " <>
         "ON decision_requests(raisedAt, id)"},
      {"decision_requests_rest_status_order",
       "CREATE INDEX IF NOT EXISTS decision_requests_rest_status_order " <>
         "ON decision_requests(status, raisedAt, id)"},
      {"decision_requests_rest_kind_order",
       "CREATE INDEX IF NOT EXISTS decision_requests_rest_kind_order " <>
         "ON decision_requests(kind, raisedAt, id)"},
      {"decision_requests_rest_owner_order",
       "CREATE INDEX IF NOT EXISTS decision_requests_rest_owner_order " <>
         "ON decision_requests(ownerUserId, raisedAt, id)"},
      {"decision_requests_rest_assignment_order",
       "CREATE INDEX IF NOT EXISTS decision_requests_rest_assignment_order " <>
         "ON decision_requests(assignmentId, raisedAt, id)"},
      {"decision_requests_rest_raiser_order",
       "CREATE INDEX IF NOT EXISTS decision_requests_rest_raiser_order " <>
         "ON decision_requests(raiserId, raisedAt, id)"},
      {"decision_requests_rest_raiser_session_order",
       "CREATE INDEX IF NOT EXISTS decision_requests_rest_raiser_session_order " <>
         "ON decision_requests(raiserSessionKey, raisedAt, id)"},
      {"decision_requests_rest_expecter_session_order",
       "CREATE INDEX IF NOT EXISTS decision_requests_rest_expecter_session_order " <>
         "ON decision_requests(expecterSessionKey, raisedAt, id)"},
      {"decision_requests_rest_expecter_user_order",
       "CREATE INDEX IF NOT EXISTS decision_requests_rest_expecter_user_order " <>
         "ON decision_requests(expecterUserId, raisedAt, id)"}
    ]

    case DB.migration_transaction(db, :decision_request_collection_indexes, [], [], fn txn ->
           Enum.each(indexes, fn {_name, sql} -> :ok = Txn.exec(txn, sql) end)
           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message:
            "REST decision-request collection index migration failed: #{Exception.message(error)}"
    end
  end

  # Session history reads routed denials by sessionKey and actor denials by
  # principal, including rows whose sessionKey is NULL. Keep the actor path
  # selective across the denied event subset.
  defp ensure_denied_principal_index(db) do
    case DB.migration_transaction(db, :denied_principal_index, [], [], fn txn ->
           Txn.exec(
             txn,
             "CREATE INDEX IF NOT EXISTS events_denied_principal " <>
               "ON events(principal) WHERE kind='denied'"
           )
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message: "denied-principal history index migration failed: #{Exception.message(error)}"
    end
  end

  # These two access paths are one run-once migration. The existing partial
  # reopened-generation index cannot answer lookups where reopeningId is NULL.
  defp ensure_hot_query_indexes(db) do
    case DB.migration_transaction(db, :hot_query_indexes, [], [], fn txn ->
           :ok =
             Txn.exec(txn, """
             CREATE TABLE IF NOT EXISTS hot_query_indexes_migration (
               id INTEGER PRIMARY KEY CHECK(id=0),
               appliedAt INTEGER NOT NULL CHECK(appliedAt >= 0)
             )
             """)

           case Txn.q(txn, "SELECT id,appliedAt FROM hot_query_indexes_migration") do
             [] ->
               :ok =
                 Txn.exec(
                   txn,
                   "CREATE INDEX assignments_reviews_assignment ON assignments(reviewsAssignmentId)"
                 )

               :ok = Txn.exec(txn, "DROP INDEX assignment_revocation_generation_reopened")

               :ok =
                 Txn.exec(
                   txn,
                   "CREATE UNIQUE INDEX assignment_revocation_generation_reopened " <>
                     "ON assignment_revocation_generations(assignmentId,reopeningId)"
                 )

               Txn.q(
                 txn,
                 "INSERT INTO hot_query_indexes_migration(id,appliedAt) VALUES(0,?1)",
                 [System.system_time(:millisecond)]
               )

             [[0, applied_at]] when is_integer(applied_at) and applied_at >= 0 ->
               :ok

             rows ->
               raise ShapeError,
                 message: "incompatible_hot_query_indexes_migration: #{inspect(rows)}"
           end

           :ok
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "hot query indexes were not built; continuing without them: " <>
            "#{Tightbeam.Schema.Restoration.failure_class(:error, error)}: #{hot_query_index_failure(error)}"
        )

        :ok
    end
  end

  defp hot_query_index_failure(%ShapeError{}), do: "invalid migration marker"
  defp hot_query_index_failure(%MatchError{}), do: "index DDL failed"
  defp hot_query_index_failure(_error), do: "index migration failed"

  @doc false
  @spec ensure_work_item_body_schema(DB.server()) :: :ok
  def ensure_work_item_body_schema(db) do
    case DB.transaction(db, fn txn -> ensure_work_item_body_schema_in_txn(txn, []) end) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "incompatible_work_item_body_v1: additive activation failed: #{Exception.message(error)}"
    end
  end

  @doc false
  def ensure_work_item_body_schema_in_txn(%Txn{} = txn, opts \\ []) do
    present = Enum.filter(@work_item_body_objects, &owned_object_present?(txn, &1))

    Enum.each(present, fn object ->
      validate_work_item_body_object!(txn, object)
    end)

    case length(present) do
      0 ->
        Enum.with_index(@work_item_body_objects, 1)
        |> Enum.each(fn {object, index} ->
          sql =
            if Txn.q(txn, "SELECT shape FROM schema_stamp") in [
                 [[@session_identity_shape]],
                 [[@closed_assignment_reconciliation_shape]],
                 [[@session_custody_shape]],
                 [[@artifact_process_attribution_shape]],
                 [[@session_custody_artifact_process_shape]],
                 [[@attest_lifecycle_actor_shape]],
                 [[@holder_role_shape]]
               ],
               do: process_actor_table_sql(object.name, object.sql),
               else: object.sql

          :ok = Txn.exec(txn, sql)
          validate_work_item_body_object!(txn, object)
          maybe_interrupt_activation!(opts, index)
        end)

        Txn.q(
          txn,
          "INSERT INTO work_item_body_activation (id, activatedAt, cause, principal) VALUES (0, ?1, 'schema_activation', 'process:tightbeam')",
          [System.system_time(:millisecond)]
        )
        |> then(fn result ->
          maybe_interrupt_activation!(opts, 3)
          result
        end)

      2 ->
        case Txn.q(txn, "SELECT id, activatedAt, cause, principal FROM work_item_body_activation") do
          [[0, activated_at, "schema_activation", "process:tightbeam"]]
          when is_integer(activated_at) and activated_at >= 0 ->
            :ok

          _ ->
            incompatible_work_item_body!("malformed activation row")
        end

      _ ->
        incompatible_work_item_body!("incomplete additive shape")
    end

    :ok
  end

  defp validate_work_item_body_object!(txn, %{type: type, name: name, sql: expected}) do
    expected =
      if Txn.q(txn, "SELECT shape FROM schema_stamp") in [
           [[@session_identity_shape]],
           [[@closed_assignment_reconciliation_shape]],
           [[@session_custody_shape]],
           [[@artifact_process_attribution_shape]],
           [[@session_custody_artifact_process_shape]],
           [[@attest_lifecycle_actor_shape]],
           [[@holder_role_shape]]
         ],
         do: process_actor_table_sql(name, expected),
         else: expected

    case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type=?1 AND name=?2", [type, name]) do
      [[actual]] when is_binary(actual) ->
        if normalize_schema_sql(actual) != normalize_schema_sql(expected),
          do: incompatible_work_item_body!("malformed object #{name}")

      [] ->
        incompatible_work_item_body!("missing object #{name}")

      _ ->
        incompatible_work_item_body!("duplicate object #{name}")
    end
  end

  defp incompatible_work_item_body!(detail),
    do: raise(ShapeError, message: "incompatible_work_item_body_v1: #{detail}")

  @doc false
  @spec ensure_supervision_liveness_v1_in_txn(Txn.t()) :: :ok
  def ensure_supervision_liveness_v1_in_txn(%Txn{} = txn) do
    ensure_supervision_liveness_v1_in_txn(txn, System.system_time(:millisecond))
  end

  @doc false
  @spec ensure_supervision_liveness_v1_in_txn(Txn.t(), non_neg_integer()) :: :ok
  def ensure_supervision_liveness_v1_in_txn(%Txn{} = txn, activated_at) do
    ensure_supervision_liveness_v1_in_txn(txn, activated_at, [])
  end

  @doc false
  @spec ensure_supervision_liveness_v1_in_txn(Txn.t(), non_neg_integer(), keyword()) :: :ok
  def ensure_supervision_liveness_v1_in_txn(%Txn{} = txn, activated_at, opts)
      when is_integer(activated_at) and activated_at >= 0 and is_list(opts) do
    [[shape]] = Txn.q(txn, "SELECT shape FROM schema_stamp")

    liveness_objects =
      cond do
        supervision_receipt_cancellation_active?(txn, shape) ->
          liveness_objects =
            if shape in [
                 @assignment_source_replacement_shape,
                 @notice_source_payload_shape,
                 @launch_preparation_boot_shape,
                 @session_identity_shape,
                 @closed_assignment_reconciliation_shape,
                 @session_custody_shape,
                 @artifact_process_attribution_shape,
                 @session_custody_artifact_process_shape,
                 @attest_lifecycle_actor_shape,
                 @holder_role_shape,
                 @evidence_release_shape,
                 @decision_request_row_schema_shape
               ],
               do: assignment_source_replacement_liveness_objects(txn),
               else: @supervision_receipt_cancellation_liveness_objects

          Enum.reject(liveness_objects, &(&1.name == "supervision_receipt_cancellation_epoch"))

        shape in [
          @assignment_source_replacement_shape,
          @notice_source_payload_shape,
          @launch_preparation_boot_shape,
          @session_identity_shape,
          @closed_assignment_reconciliation_shape,
          @session_custody_shape,
          @artifact_process_attribution_shape,
          @session_custody_artifact_process_shape,
          @attest_lifecycle_actor_shape,
          @holder_role_shape,
          @evidence_release_shape,
          @decision_request_row_schema_shape
        ] ->
          Logger.warning(
            "supervision_receipt_cancellation_epoch row 0 unavailable; cancellation feature requires repair"
          )

          Enum.reject(
            assignment_source_replacement_liveness_objects(txn),
            &(&1.name == "supervision_receipt_cancellation_epoch")
          )

        shape in [
          @cannot_proceed_shape,
          @settlement_shape,
          @terminal_credential_shape,
          @agent_reparent_shape,
          @artifact_origin_shape,
          @identity_publication_denial_diagnostic_shape,
          @work_item_owner_link_shape
        ] ->
          @cannot_proceed_liveness_objects

        true ->
          @o2_liveness_objects
      end

    present = Enum.filter(liveness_objects, &owned_object_present?(txn, &1))
    Enum.each(present, &validate_owned_object!(txn, &1))

    case length(present) do
      0 ->
        liveness_objects
        |> Enum.with_index(1)
        |> Enum.each(fn {object, index} ->
          :ok = Txn.exec(txn, object.sql)
          validate_owned_object!(txn, object)
          maybe_interrupt_activation!(opts, index)
        end)

        Txn.q(
          txn,
          """
          INSERT INTO supervision_liveness_epoch
            (id, activatedAt, cause, principal)
          VALUES (0, ?1, 'schema_activation', 'process:tightbeam')
          """,
          [activated_at]
        )

        maybe_interrupt_activation!(opts, length(liveness_objects) + 1)

      count when count == length(liveness_objects) ->
        :ok

      _count ->
        missing =
          liveness_objects
          |> Kernel.--(present)
          |> Enum.map_join(", ", & &1.name)

        incompatible_supervision_liveness!("incomplete additive shape; missing #{missing}")
    end

    validate_activation_epoch!(txn)

    retirement_parent_moves_present? =
      owned_object_present?(txn, %{type: "table", name: "session_retirement_parent_moves"})

    enforcement_objects =
      cond do
        retirement_parent_moves_present? ->
          retirement_parent_move_liveness_enforcement_objects()

        shape in [
          @reparent_shape,
          @durability_shape,
          @pi_shape,
          @addressed_po_shape,
          @legacy_cursor_provider_shape,
          @cursor_provider_shape,
          @cannot_proceed_shape,
          @settlement_shape,
          @terminal_credential_shape,
          @agent_reparent_shape,
          @artifact_origin_shape,
          @identity_publication_denial_diagnostic_shape,
          @notice_source_payload_shape,
          @launch_preparation_boot_shape,
          @session_identity_shape,
          @closed_assignment_reconciliation_shape,
          @session_custody_shape,
          @artifact_process_attribution_shape,
          @session_custody_artifact_process_shape,
          @attest_lifecycle_actor_shape,
          @holder_role_shape,
          @evidence_release_shape,
          @decision_request_row_schema_shape,
          @assignment_source_replacement_shape,
          @work_item_owner_link_shape
        ] ->
          reparent_liveness_enforcement_objects()

        true ->
          @supervision_liveness_enforcement_objects
      end

    batch_delivery_guard_names =
      Enum.map(@supervision_batch_delivery_previous_triggers, &elem(&1, 0))

    enforcement_objects
    |> Enum.reject(&(&1.name in batch_delivery_guard_names))
    |> Enum.each(fn object ->
      if owned_object_present?(txn, object) do
        if shape in [
             @assignment_source_replacement_shape,
             @notice_source_payload_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape,
             @decision_request_row_schema_shape
           ] and
             object.name == "supervision_liveness_sidecar_insert_coherent" do
          validate_continuation_retry_guard_in_txn!(txn, object)
        else
          validate_owned_object!(txn, object)
        end
      else
        :ok = Txn.exec(txn, object.sql)
        validate_owned_object!(txn, object)
      end
    end)

    :ok
  end

  defp supervision_receipt_cancellation_active?(txn, _shape) do
    marker =
      Enum.find(@supervision_receipt_cancellation_liveness_objects, fn object ->
        object.name == "supervision_receipt_cancellation_epoch"
      end)

    if owned_object_present?(txn, marker) do
      validate_owned_object!(txn, marker)

      case Txn.q(
             txn,
             "SELECT shape FROM supervision_receipt_cancellation_epoch WHERE id=0"
           ) do
        [[@supervision_receipt_cancellation_shape]] ->
          true

        rows ->
          Logger.warning(
            "supervision_receipt_cancellation_epoch row 0 unavailable: #{inspect(rows)}"
          )

          false
      end
    else
      false
    end
  end

  defp assignment_source_replacement_liveness_objects(txn) do
    # The migration journal exists only after liveness activation. Its later
    # successor can be elected only after the stamped prerequisite is active.
    if effort_holder_activity_cancellation_active?(txn) do
      cond do
        retirement_cancellation_active?(txn) -> @retirement_cancellation_objects
        row_reaction_cancellation_active?(txn) -> @row_reaction_cancellation_objects
        true -> @effort_holder_activity_cancellation_objects
      end
    else
      @assignment_source_replacement_liveness_objects
    end
  end

  @doc false
  def effort_holder_activity_cancellation_active?(txn) do
    marker =
      Enum.find(@effort_holder_activity_cancellation_objects, fn object ->
        object.name == "effort_holder_activity_cancellation_epoch"
      end)

    if owned_object_present?(txn, marker) do
      validate_owned_object!(txn, marker)

      case Txn.q(
             txn,
             "SELECT shape FROM effort_holder_activity_cancellation_epoch WHERE id=0"
           ) do
        [[@effort_holder_activity_cancellation_shape]] ->
          true

        rows ->
          Logger.warning(
            "effort_holder_activity_cancellation_epoch row 0 unavailable: #{inspect(rows)}"
          )

          false
      end
    else
      false
    end
  end

  def ensure_supervision_liveness_v1_in_txn(%Txn{}, _activated_at, _opts) do
    incompatible_supervision_liveness!("activation epoch must be a nonnegative integer")
  end

  defp owned_object_present?(txn, %{type: type, name: name}) do
    case Txn.q(
           txn,
           "SELECT 1 FROM sqlite_master WHERE type = ?1 AND name = ?2",
           [type, name]
         ) do
      [] -> false
      [[1]] -> true
      _rows -> incompatible_supervision_liveness!("duplicate owned object #{name}")
    end
  end

  defp validate_owned_object!(txn, %{type: type, name: name, sql: expected_sql}) do
    case Txn.q(
           txn,
           "SELECT sql FROM sqlite_master WHERE type = ?1 AND name = ?2",
           [type, name]
         ) do
      [[actual_sql]] when is_binary(actual_sql) ->
        if normalize_schema_sql(actual_sql) == normalize_schema_sql(expected_sql) do
          :ok
        else
          incompatible_supervision_liveness!("malformed owned object #{name}")
        end

      [] ->
        incompatible_supervision_liveness!("missing owned object #{name}")

      _rows ->
        incompatible_supervision_liveness!("duplicate owned object #{name}")
    end
  end

  @doc false
  @spec rebuild_r1_decision_carrier_in_txn(Txn.t()) :: :ok
  def rebuild_r1_decision_carrier_in_txn(%Txn{} = txn) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(decision_requests))

    # Inactive extraction: the caller owns the surrounding migration transaction.
    # No bootstrap call, successor stamp, or later migration is selected here.
    unless Txn.q(txn, "PRAGMA foreign_keys") == [[0]] and
             Txn.q(txn, "PRAGMA legacy_alter_table") == [[1]] do
      raise ArgumentError,
            "decision carrier rebuild requires foreign_keys=OFF and legacy_alter_table=ON"
    end

    case Txn.q(txn, "SELECT shape FROM schema_stamp") do
      [[@r1_shape]] ->
        :ok

      rows ->
        raise ShapeError,
          message:
            "incompatible_decision_carrier_return_v1_019: predecessor stamp #{inspect(rows)}"
    end

    [[request_count]] = Txn.q(txn, "SELECT COUNT(*) FROM decision_requests")

    census =
      Txn.q(
        txn,
        "SELECT kind,status,COUNT(*) FROM decision_requests GROUP BY kind,status ORDER BY kind,status"
      )

    epoch =
      Txn.q(
        txn,
        "SELECT id,schemaVersion,legacyRulingFactMaxId,activatedAt,cause,principal FROM decision_request_terminal_epoch ORDER BY id"
      )

    evidence =
      Txn.q(
        txn,
        "SELECT requestId,shapeDigest,schemaVersion,causeCode,failingFields,firstSurface,firstObservedAt,observerPrincipal FROM decision_request_integrity_evidence ORDER BY requestId,shapeDigest"
      )

    trigger_sql =
      Txn.q(
        txn,
        "SELECT name,sql FROM sqlite_master WHERE type='trigger' AND name IN ('decision_requests_terminal_insert_guard','decision_requests_terminal_update_guard') ORDER BY name"
      )

    if length(trigger_sql) != 2 do
      raise ShapeError,
        message: "incompatible_decision_carrier_return_v1_019: terminal triggers missing"
    end

    :ok =
      Txn.exec(
        txn,
        """
        DROP TRIGGER decision_requests_terminal_insert_guard;
        DROP TRIGGER decision_requests_terminal_update_guard;
        DROP INDEX decision_requests_owner;
        DROP INDEX decision_requests_key;
        DROP INDEX decision_requests_one_open;
        DROP INDEX decision_requests_effort_generation;
        DROP INDEX decision_requests_operator_open;
        ALTER TABLE decision_requests RENAME TO decision_requests_liveness_progress_v1;
        #{@decision_carrier_requests_ddl}
        """
      )

    Txn.q(
      txn,
      """
      INSERT INTO decision_requests_agent_v1 (#{@decision_carrier_predecessor_columns})
      SELECT #{@decision_carrier_predecessor_columns}
      FROM decision_requests_liveness_progress_v1
      ORDER BY id
      """
    )

    if Txn.changes(txn) != request_count do
      raise ShapeError,
        message:
          "incompatible_decision_carrier_return_v1_019: copied #{Txn.changes(txn)} of #{request_count} decision requests"
    end

    for {left, right} <- [
          {"decision_requests_liveness_progress_v1", "decision_requests_agent_v1"},
          {"decision_requests_agent_v1", "decision_requests_liveness_progress_v1"}
        ] do
      unless Txn.q(txn, """
             SELECT #{@decision_carrier_predecessor_columns} FROM #{left}
             EXCEPT SELECT #{@decision_carrier_predecessor_columns} FROM #{right}
             """) == [] do
        raise ShapeError,
          message: "incompatible_decision_carrier_return_v1_019: row preservation failed"
      end
    end

    :ok =
      Txn.exec(
        txn,
        """
        DROP TABLE decision_requests_liveness_progress_v1;
        ALTER TABLE decision_requests_agent_v1 RENAME TO decision_requests;
        #{@decision_carrier_indexes_ddl}
        """
      )

    :ok =
      Tightbeam.Escalation.ensure_terminal_parity_in_txn(
        txn,
        System.system_time(:millisecond)
      )

    [[^request_count]] = Txn.q(txn, "SELECT COUNT(*) FROM decision_requests")

    if Txn.q(
         txn,
         "SELECT kind,status,COUNT(*) FROM decision_requests GROUP BY kind,status ORDER BY kind,status"
       ) != census do
      raise ShapeError,
        message: "incompatible_decision_carrier_return_v1_019: kind/status census changed"
    end

    if Txn.q(
         txn,
         "SELECT id,schemaVersion,legacyRulingFactMaxId,activatedAt,cause,principal FROM decision_request_terminal_epoch ORDER BY id"
       ) != epoch do
      raise ShapeError,
        message: "incompatible_decision_carrier_return_v1_019: terminal epoch changed"
    end

    if Txn.q(
         txn,
         "SELECT requestId,shapeDigest,schemaVersion,causeCode,failingFields,firstSurface,firstObservedAt,observerPrincipal FROM decision_request_integrity_evidence ORDER BY requestId,shapeDigest"
       ) != evidence do
      raise ShapeError,
        message: "incompatible_decision_carrier_return_v1_019: integrity evidence changed"
    end

    recreated_trigger_sql =
      Txn.q(
        txn,
        "SELECT name,sql FROM sqlite_master WHERE type='trigger' AND name IN ('decision_requests_terminal_insert_guard','decision_requests_terminal_update_guard') ORDER BY name"
      )

    normalize_triggers = fn rows ->
      Enum.map(rows, fn [name, sql] -> [name, normalize_schema_sql(sql)] end)
    end

    if normalize_triggers.(recreated_trigger_sql) != normalize_triggers.(trigger_sql) do
      raise ShapeError,
        message: "incompatible_decision_carrier_return_v1_019: terminal triggers changed"
    end

    expected_indexes =
      ~w(decision_requests_asked decision_requests_effort_generation decision_requests_key decision_requests_one_open decision_requests_operator_open decision_requests_owner)

    actual_indexes =
      txn
      |> Txn.q(
        "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='decision_requests' AND sql IS NOT NULL ORDER BY name"
      )
      |> List.flatten()

    if actual_indexes != expected_indexes do
      raise ShapeError,
        message: "incompatible_decision_carrier_return_v1_019: indexes #{inspect(actual_indexes)}"
    end

    case Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(decision_requests)) --
           previous_fk_violations do
      [] ->
        :ok

      rows ->
        raise ShapeError,
          message:
            "incompatible_decision_carrier_return_v1_019: foreign key check #{inspect(rows)}"
    end

    :ok
  end

  @doc false
  @spec add_r1_session_mechanical_status_in_txn(Txn.t(), integer()) :: :ok
  def add_r1_session_mechanical_status_in_txn(%Txn{} = txn, migration_time)
      when is_integer(migration_time) do
    unless Txn.q(txn, "SELECT shape FROM schema_stamp") == [[@r1_shape]] do
      raise ShapeError,
        message: "incompatible_session_mechanical_status_v1: expected exact R1 stamp"
    end

    # Validate a declared predecessor, never infer or repair an unknown shape.
    expected_table =
      String.replace(
        @decision_carrier_requests_ddl,
        "decision_requests_agent_v1",
        ~s("decision_requests")
      )

    expected_objects =
      [{"table", "decision_requests", expected_table}] ++
        (@decision_carrier_indexes_ddl
         |> String.trim()
         |> String.split(";", trim: true)
         |> Enum.map(fn sql ->
           [_, name] = Regex.run(~r/CREATE\s+(?:UNIQUE\s+)?INDEX\s+(\w+)/, sql)
           {"index", name, sql}
         end))

    Enum.each(expected_objects, fn {type, name, expected} ->
      case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type=?1 AND name=?2", [type, name]) do
        [[actual]] when is_binary(actual) ->
          unless normalize_schema_sql(actual) == normalize_schema_sql(expected) do
            raise ShapeError,
              message:
                "incompatible_session_mechanical_status_v1: malformed decision carrier #{name}"
          end

        _ ->
          raise ShapeError,
            message: "incompatible_session_mechanical_status_v1: missing decision carrier #{name}"
      end
    end)

    :ok =
      Txn.exec(txn, """
      ALTER TABLE sessions ADD COLUMN mechanicalStatus TEXT NOT NULL
        DEFAULT 'idle' CHECK (mechanicalStatus IN ('idle','running'));
      """)

    Txn.q(
      txn,
      """
      UPDATE sessions
      SET mechanicalStatus = CASE WHEN EXISTS (
        SELECT 1 FROM turns WHERE turns.sessionKey = sessions.sessionKey
          AND turns.status IN ('queued','running')
      ) THEN 'running' ELSE 'idle' END,
      updatedAt = MAX(updatedAt + 1, ?1)
      """,
      [migration_time]
    )

    :ok
  end

  @doc false
  @spec add_r1_decision_row_version_in_txn(Txn.t()) :: :ok
  def add_r1_decision_row_version_in_txn(%Txn{} = txn) do
    unless Txn.q(txn, "SELECT shape FROM schema_stamp") == [[@r1_shape]] do
      raise ShapeError, message: "incompatible_decision_row_version_v1: expected exact R1 stamp"
    end

    expected_table =
      String.replace(
        @decision_carrier_requests_ddl,
        "decision_requests_agent_v1",
        ~s("decision_requests")
      )

    indexes =
      @decision_carrier_indexes_ddl
      |> String.trim()
      |> String.split(";", trim: true)
      |> Enum.map(fn sql ->
        [_, name] = Regex.run(~r/CREATE\s+(?:UNIQUE\s+)?INDEX\s+(\w+)/, sql)
        {"index", name, sql}
      end)

    old_triggers =
      @decision_pre_version_triggers
      |> String.split("END;", trim: true)
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.map(fn sql ->
        [_, name] = Regex.run(~r/CREATE TRIGGER IF NOT EXISTS (\w+)/, sql)
        {"trigger", name, sql <> "END;"}
      end)

    Enum.each(
      [{"table", "decision_requests", expected_table}] ++ indexes ++ old_triggers,
      fn {type, name, expected} ->
        case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type=?1 AND name=?2", [type, name]) do
          [[actual]] when is_binary(actual) ->
            unless normalize_schema_sql(actual) == normalize_schema_sql(expected) do
              raise ShapeError,
                message: "incompatible_decision_row_version_v1: malformed predecessor #{name}"
            end

          _ ->
            raise ShapeError,
              message: "incompatible_decision_row_version_v1: missing predecessor #{name}"
        end
      end
    )

    mechanical =
      Enum.filter(
        Txn.q(txn, "PRAGMA table_info(sessions)"),
        &(Enum.at(&1, 1) == "mechanicalStatus")
      )

    [[session_sql]] =
      Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='table' AND name='sessions'")

    expected_suffix =
      "mechanicalStatus TEXT NOT NULL DEFAULT 'idle' CHECK (mechanicalStatus IN ('idle','running')))"

    unless match?([[_, "mechanicalStatus", "TEXT", 1, "'idle'", 0]], mechanical) and
             String.ends_with?(
               normalize_schema_sql(session_sql),
               normalize_schema_sql(expected_suffix)
             ) do
      raise ShapeError,
        message: "incompatible_decision_row_version_v1: missing or malformed mechanicalStatus"
    end

    :ok =
      Txn.exec(txn, """
      ALTER TABLE decision_requests ADD COLUMN rowVersion INTEGER NOT NULL DEFAULT 1;
      DROP TRIGGER decision_requests_terminal_insert_guard;
      DROP TRIGGER decision_requests_terminal_update_guard;
      #{@decision_row_version_triggers}
      """)

    :ok
  end

  defp normalize_schema_sql(sql) do
    sql
    |> String.downcase()
    |> String.replace(~r/\bif\s+not\s+exists\b/u, "")
    |> String.replace(~r/\s+/u, "")
    |> String.trim_trailing(";")
  end

  defp maybe_interrupt_activation!(opts, statement_index) do
    if Keyword.get(opts, :fail_after_statement) == statement_index do
      raise "forced activation interruption"
    end

    :ok
  end

  defp validate_activation_epoch!(txn) do
    case Txn.q(
           txn,
           "SELECT id, activatedAt, cause, principal FROM supervision_liveness_epoch ORDER BY id"
         ) do
      [[0, activated_at, "schema_activation", "process:tightbeam"]]
      when is_integer(activated_at) and activated_at >= 0 ->
        :ok

      rows ->
        Logger.warning(
          "supervision_liveness_epoch row 0 unavailable: #{inspect(rows)}; supervision requires repair"
        )

        :ok
    end
  end

  defp incompatible_supervision_liveness!(detail) do
    raise ShapeError, message: "incompatible_supervision_liveness_v1: #{detail}"
  end

  defp migrate_supervision_batch_delivery_guards_in_txn(%Txn{} = txn) do
    Enum.each(@supervision_batch_delivery_previous_triggers, fn {name, previous_sql} ->
      expected = Enum.find(@supervision_liveness_enforcement_objects, &(&1.name == name))
      migrate_owned_liveness_trigger_in_txn(txn, expected, previous_sql)
    end)

    :ok
  end

  # Registration still requires the creator's running turn. A restored leaf
  # retains that immutable originating turn after it ends, so only a proved
  # NOT-DISPATCHED retry may re-admit its existing continuation authority.
  defp continuation_retry_guard(previous, recorded \\ false) do
    delivery_proof =
      if recorded do
        "AND old.deliveredTurnSeq=failed.seq"
      else
        """
        AND EXISTS (SELECT 1 FROM (SELECT t.seq AS turnSeq,t.wakeId AS sourceWakeId,t.assignmentId AS assignmentId,
           0 AS carrier,NULL AS publicationSeq
        FROM turns t WHERE t.wakeId IS NOT NULL
        UNION ALL
        SELECT t.seq,m.sourceWakeId,w.assignmentId,1,m.publicationSeq
        FROM notice_batch_members m
        JOIN notice_batches b ON b.batchId=m.batchId
        JOIN wakes w ON w.wakeId=m.sourceWakeId
        JOIN turns t ON t.wakeId=b.deliveryWakeId
        WHERE m.state='included'
        ) delivery
          WHERE delivery.sourceWakeId=old.wakeId AND delivery.turnSeq=failed.seq
            AND delivery.assignmentId=w.assignmentId)
        """
      end

    proof = """
    EXISTS (
      SELECT 1 FROM wake_retry_attempts retry
      JOIN wake_retry_attempts prior ON prior.wakeId=retry.predecessorWakeId
      JOIN wakes old ON old.wakeId=prior.wakeId
      JOIN supervision_liveness_sidecar sidecar ON sidecar.wakeId=old.wakeId
      JOIN turns failed ON failed.seq=prior.sourceTurnSeq
      JOIN turn_lifecycle_events claim ON claim.turnSeq=failed.seq AND claim.kind='claimed'
      JOIN turn_lifecycle_events terminal ON terminal.turnSeq=failed.seq
        AND terminal.kind='terminal_committed' AND terminal.outcome='failed'
      JOIN turns originating ON originating.seq=w.originatingTurnSeq
      WHERE retry.wakeId=w.wakeId AND retry.attempt=prior.attempt+1
        AND retry.rootWakeId=prior.rootWakeId AND prior.retryWakeId=retry.wakeId
        AND retry.outcome='pending' AND prior.outcome='failed'
        AND old.state='fired' AND old.consumer=w.consumer AND old.digest=0 AND w.digest=0
        AND old.assignmentId=w.assignmentId AND old.obligationRef IS w.obligationRef
        AND old.sessionKey=w.sessionKey AND old.targetRole IS w.targetRole
        AND old.origin=w.origin AND old.creatorSessionKey IS w.creatorSessionKey
        AND old.ownerUserId=w.ownerUserId AND old.waitMode=w.waitMode
        AND old.originatingTurnSeq IS w.originatingTurnSeq
        AND old.recognitionAt IS w.recognitionAt AND w.recognitionAt IS NOT NULL
        AND old.recognitionPath IS w.recognitionPath
        AND old.recognitionEvidence IS w.recognitionEvidence
        AND old.recognitionTransition IS w.recognitionTransition
        AND s.state='active' AND originating.sessionKey=w.creatorSessionKey
        AND originating.status IN ('delivered','canceled','failed','failed_unknown')
        AND sidecar.assignmentId=w.assignmentId
        AND sidecar.controllerOrigin='holder_continuation' AND sidecar.controllerState='settled'
        AND sidecar.wakeKind IS NULL AND sidecar.chargedGeneration IS NULL
        AND sidecar.transferEvidenceId IS NULL
        AND failed.status='failed' AND failed.sessionKey=w.sessionKey
        AND claim.ownerLease IS NOT NULL AND length(claim.ownerLease)>0
        AND terminal.ownerLease=claim.ownerLease
        AND NOT EXISTS (SELECT 1 FROM turn_lifecycle_events dispatched
          WHERE dispatched.turnSeq=failed.seq AND dispatched.kind='prompt_dispatched')
        #{delivery_proof}
        AND json_extract(terminal.detail,'$.prewrite.disposition')='not_dispatched'
        AND (SELECT count(*) FROM json_each(terminal.detail,'$.prewrite'))=4
        AND (
          (json_extract(terminal.detail,'$.prewrite.reason')='transport_capacity_exceeded'
            AND json_type(terminal.detail,'$.prewrite.requestBytes')='integer'
            AND json_type(terminal.detail,'$.prewrite.limitBytes')='integer'
            AND json_extract(terminal.detail,'$.prewrite.limitBytes')>0
            AND json_extract(terminal.detail,'$.prewrite.requestBytes')>
              json_extract(terminal.detail,'$.prewrite.limitBytes'))
          OR
          (json_extract(terminal.detail,'$.prewrite.reason')='submission_text_limit_exceeded'
            AND json_type(terminal.detail,'$.prewrite.textChars')='integer'
            AND json_extract(terminal.detail,'$.prewrite.limitChars')=1048576
            AND json_extract(terminal.detail,'$.prewrite.textChars')>1048576)
        )
    )
    """

    anchor = "AND (w.originatingTurnSeq IS NULL OR EXISTS ("
    true = String.contains?(previous.sql, anchor)

    %{
      previous
      | sql:
          String.replace(
            previous.sql,
            anchor,
            "AND (w.originatingTurnSeq IS NULL OR #{proof} OR EXISTS (",
            global: false
          )
    }
  end

  defp validate_continuation_retry_guard_in_txn!(txn, previous) do
    current = continuation_retry_guard(previous)

    [[actual]] =
      Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?1", [previous.name])

    unless normalize_schema_sql(actual) in [
             normalize_schema_sql(previous.sql),
             normalize_schema_sql(current.sql),
             normalize_schema_sql(recorded_continuation_retry_guard(previous).sql),
             normalize_schema_sql(owner_scoped_continuation_guard(previous).sql),
             normalize_schema_sql(cross_owner_continuation_guard(previous).sql),
             normalize_schema_sql(dated_continuation_guard(previous).sql)
           ],
           do: incompatible_supervision_liveness!("malformed owned object #{previous.name}")

    :ok
  end

  defp recorded_continuation_retry_guard(previous) do
    continuation_retry_guard(previous, true)
  end

  defp owner_scoped_continuation_guard(previous) do
    recorded = recorded_continuation_retry_guard(previous)
    # Recognize the prior owner-scoped form so it can be replaced with the
    # cross-owner form below; preserve its remaining turn, retry and row checks.
    ancestry =
      ~r/AND EXISTS \(\s*WITH RECURSIVE lineage\(sessionKey,spawnedBy\) AS \(.*?SELECT 1 FROM lineage WHERE sessionKey=w.creatorSessionKey\s*\)/s

    true = Regex.match?(ancestry, recorded.sql)

    %{
      recorded
      | sql:
          Regex.replace(ancestry, recorded.sql, """
          AND EXISTS (
            SELECT 1 FROM sessions creator
            WHERE creator.sessionKey=w.creatorSessionKey AND creator.ownerUserId=w.ownerUserId
          )
          """)
    }
  end

  defp cross_owner_continuation_guard(previous) do
    recorded = recorded_continuation_retry_guard(previous)
    # The covered assignment owns the wake; the creator's owner and ancestry
    # do not scope a holder continuation. Keep the row and turn coherence checks.
    ancestry =
      ~r/AND EXISTS \(\s*WITH RECURSIVE lineage\(sessionKey,spawnedBy\) AS \(.*?SELECT 1 FROM lineage WHERE sessionKey=w.creatorSessionKey\s*\)/s

    true = Regex.match?(ancestry, recorded.sql)

    %{recorded | sql: Regex.replace(ancestry, recorded.sql, "")}
  end

  defp dated_continuation_guard(previous) do
    previous = cross_owner_continuation_guard(previous)
    wait_mode = "AND w.waitMode IN ('dependency','after-turn') AND w.prompt IS NOT NULL"
    true = String.contains?(previous.sql, wait_mode)

    %{
      previous
      | sql:
          String.replace(
            previous.sql,
            wait_mode,
            """
            AND w.prompt IS NOT NULL AND (
              w.waitMode IN ('dependency','after-turn') OR
              (w.waitMode IS NULL AND w.conditionKind IS NULL AND w.targetRole IS NULL
               AND w.creatorSessionKey=a.holderKey AND w.dueAt>w.createdAt)
            )
            """,
            global: false
          )
    }
  end

  defp continuation_parent_objects(db) do
    case DB.query(
           db,
           "SELECT 1 FROM sqlite_master WHERE type='table' AND name='session_retirement_parent_moves'"
         ) do
      {:ok, [[1]]} ->
        retirement_parent_move_liveness_enforcement_objects()

      {:ok, []} ->
        reparent_liveness_enforcement_objects()

      other ->
        raise ShapeError,
          message: "incompatible retirement parent move table probe: #{inspect(other)}"
    end
  end

  defp continuation_retry_guard_shapes(db) do
    parent_objects = continuation_parent_objects(db)

    previous =
      Enum.find(parent_objects, &(&1.name == "supervision_liveness_sidecar_insert_coherent"))

    current = dated_continuation_guard(previous)

    supported = [
      previous,
      continuation_retry_guard(previous),
      recorded_continuation_retry_guard(previous),
      owner_scoped_continuation_guard(previous),
      cross_owner_continuation_guard(previous),
      current
    ]

    {previous.name, current, supported}
  end

  defp continuation_retry_guard_predecessor(actual, supported) do
    Enum.find(supported, &same_schema_sql?(&1.sql, actual))
  end

  defp migrate_continuation_retry_guard(db) do
    {name, current, supported} = continuation_retry_guard_shapes(db)

    case DB.transaction(db, fn txn ->
           [[actual]] =
             Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?1", [
               name
             ])

           predecessor =
             continuation_retry_guard_predecessor(actual, supported)

           if is_nil(predecessor),
             do: incompatible_supervision_liveness!("malformed owned object #{name}")

           migrate_owned_liveness_trigger_in_txn(txn, current, predecessor.sql)
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  # Keep the new parent-move table and the trigger that reads it in one
  # transaction. Earlier historical migrations continue to use their exact
  # session-reparent-only resolver.
  defp upgrade_retirement_parent_moves(db) do
    case DB.transaction(db, &upgrade_retirement_parent_moves_in_txn/1) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message: "retirement parent move schema failed: #{Exception.message(error)}"
    end
  end

  defp upgrade_retirement_parent_moves_in_txn(%Txn{} = txn) do
    Enum.each(Tightbeam.Org.retirement_parent_moves_schema_objects(), fn object ->
      case Txn.q(
             txn,
             "SELECT sql FROM sqlite_master WHERE type=?1 AND name=?2",
             [object.type, object.name]
           ) do
        [] ->
          :ok = Txn.exec(txn, object.sql)

        [[actual]] when is_binary(actual) ->
          unless normalize_schema_sql(actual) == normalize_schema_sql(object.sql) do
            raise ShapeError,
              message: "incompatible retirement parent move schema: malformed #{object.name}"
          end

        rows ->
          raise ShapeError,
            message:
              "incompatible retirement parent move schema object #{object.name}: #{inspect(rows)}"
      end
    end)

    {previous, current} = retirement_parent_move_guard_shapes()

    [[actual]] =
      Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?1", [
        current.name
      ])

    case trigger_shape(actual, current.sql, previous.sql) do
      :current ->
        :ok

      :predecessor ->
        :ok = Txn.exec(txn, "DROP TRIGGER #{current.name}")
        :ok = Txn.exec(txn, current.sql)
        validate_owned_object!(txn, current)

      :incompatible ->
        raise ShapeError,
          message: "incompatible retirement parent move trigger: malformed #{current.name}"
    end

    :ok
  end

  defp retirement_parent_move_guard_shapes do
    previous =
      Enum.find(
        reparent_liveness_enforcement_objects(),
        &(&1.name == "supervision_liveness_sidecar_insert_coherent")
      )
      |> dated_continuation_guard()

    current =
      Enum.find(
        retirement_parent_move_liveness_enforcement_objects(),
        &(&1.name == "supervision_liveness_sidecar_insert_coherent")
      )
      |> dated_continuation_guard()

    {previous, current}
  end

  # Two additive columns, selected by the predecessor stamp: the launch row's
  # preparation boot identity and the park fence's creation generation.
  # Historical launch rows remain NULL; a missing value is never backfilled as
  # termination proof. Existing fences each receive a distinct generation so
  # settlement can tell a surviving fence instance from a replacement.
  defp upgrade_launch_preparation_boot(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[@decision_request_row_schema_shape]] ->
               case Txn.q(
                      txn,
                      "SELECT type, \"notnull\", dflt_value, pk FROM pragma_table_info('harness_processes') WHERE name='preparationBootIdentity'"
                    ) do
                 [] ->
                   :ok =
                     Txn.exec(
                       txn,
                       "ALTER TABLE harness_processes ADD COLUMN preparationBootIdentity TEXT"
                     )

                 [["TEXT", 0, nil, 0]] ->
                   # A rewound stamp re-runs this migration on a database that
                   # already carries the column. The exact column this ALTER
                   # would add is not corruption; any other shape is.
                   :ok

                 column ->
                   raise ShapeError,
                     message: "incompatible launch preparation column: #{inspect(column)}"
               end

               case Txn.q(
                      txn,
                      "SELECT type, \"notnull\", dflt_value, pk FROM pragma_table_info('harness_park_fences') WHERE name='generation'"
                    ) do
                 [] ->
                   :ok =
                     Txn.exec(
                       txn,
                       "ALTER TABLE harness_park_fences ADD COLUMN generation TEXT"
                     )

                 [["TEXT", 0, nil, 0]] ->
                   :ok

                 column ->
                   raise ShapeError,
                     message: "incompatible park fence generation column: #{inspect(column)}"
               end

               Txn.q(
                 txn,
                 "UPDATE harness_park_fences SET generation = lower(hex(randomblob(16))) WHERE generation IS NULL"
               )

               Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                 @launch_preparation_boot_shape,
                 System.system_time(:millisecond),
                 @decision_request_row_schema_shape
               ])

               1 = Txn.changes(txn)
               :ok

             [[shape]]
             when shape in [
                    @launch_preparation_boot_shape,
                    @evidence_release_shape,
                    @session_identity_shape,
                    @closed_assignment_reconciliation_shape,
                    @session_custody_shape,
                    @artifact_process_attribution_shape,
                    @session_custody_artifact_process_shape,
                    @attest_lifecycle_actor_shape,
                    @holder_role_shape
                  ] ->
               # A stamped successor missing its required columns is corruption, not a
               # second opportunity to migrate an inferred shape.
               Txn.q(txn, "SELECT preparationBootIdentity FROM harness_processes LIMIT 0")
               Txn.q(txn, "SELECT generation FROM harness_park_fences LIMIT 0")
               :ok

             rows ->
               raise ShapeError,
                 message: "incompatible launch preparation predecessor: #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError, message: "launch preparation migration rolled back: #{inspect(error)}"
    end
  end

  # This release line already owns producer attribution, captured content, and
  # attest binding columns. The successor adds only the evidence constraints,
  # history, and judgment index; it never impersonates another branch's stamp.
  defp upgrade_session_identity(db) do
    case DB.migration_transaction(
           db,
           :session_identity,
           [],
           ["PRAGMA writable_schema = OFF"],
           fn txn ->
             case Txn.q(txn, "SELECT shape FROM schema_stamp") do
               [[@evidence_release_shape]] ->
                 # The predecessor is declared by the carrier migration and its two
                 # subsequent column additions. Only the attribution restriction changes.
                 previous =
                   @decision_carrier_requests_ddl
                   |> String.replace("decision_requests_agent_v1", ~s("decision_requests"))
                   |> String.replace(
                     "returnedAt        INTEGER,",
                     "returnedAt        INTEGER, rowVersion INTEGER NOT NULL DEFAULT 1, " <>
                       "rowSchemaRevision INTEGER NOT NULL DEFAULT 1,"
                   )

                 validate_owned_object!(txn, %{
                   type: "table",
                   name: "decision_requests",
                   sql: previous
                 })

                 current = String.replace(previous, "AND ruledBy = 'user:' || ownerUserId", "")
                 [[version]] = Txn.q(txn, "PRAGMA schema_version")
                 :ok = Txn.exec(txn, "PRAGMA writable_schema = ON")

                 Txn.q(
                   txn,
                   "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='decision_requests'",
                   [current |> String.trim() |> String.trim_trailing(";")]
                 )

                 tables =
                   ~w(work_items work_item_bodies assignments attests assignment_reopenings assignment_revocations assignment_cannot_proceed assignment_commit_ref_corrections memento_history session_reparent_events) ++
                     for object <- Tightbeam.Toplines.Schema.manifest(),
                         object.type == "table",
                         do: object.name

                 for table <- tables do
                   [[sql]] =
                     Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='table' AND name=?1", [
                       table
                     ])

                   Txn.q(txn, "UPDATE sqlite_master SET sql=?2 WHERE type='table' AND name=?1", [
                     table,
                     process_actor_table_sql(table, sql)
                   ])
                 end

                 Txn.q(
                   txn,
                   "UPDATE topline_schema_stamp SET shape='standalone-toplines-v7',stampedAt=?1 WHERE singleton=1",
                   [System.system_time(:millisecond)]
                 )

                 :ok = Txn.exec(txn, "PRAGMA schema_version = #{version + 1}")
                 :ok = Txn.exec(txn, "PRAGMA writable_schema = RESET")

                 # Process assignment provenance remains in the event payload. Index
                 # only those events so later notices do not scan unrelated history.
                 :ok =
                   Txn.exec(txn, """
                   CREATE INDEX events_process_assignment
                   ON events (json_extract(payload,'$.id'), verb, id)
                   WHERE kind='verb' AND verb IN ('assign','dispatch','revoke-assignment')
                     AND substr(principal,1,8)='process:' AND principal!='process:tightbeam'
                   """)

                 Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                   @session_identity_shape,
                   System.system_time(:millisecond),
                   @evidence_release_shape
                 ])

                 :ok

               [[shape]]
               when shape in [
                      @session_identity_shape,
                      @closed_assignment_reconciliation_shape,
                      @session_custody_shape,
                      @artifact_process_attribution_shape,
                      @session_custody_artifact_process_shape,
                      @attest_lifecycle_actor_shape,
                      @holder_role_shape
                    ] ->
                 :ok

               rows ->
                 raise ShapeError,
                   message: "incompatible session identity predecessor: #{inspect(rows)}"
             end
           end
         ) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError, message: "session identity migration rolled back: #{inspect(error)}"
    end
  end

  defp upgrade_closed_assignment_reconciliation(db) do
    result =
      DB.migration_transaction(
        db,
        :closed_assignment_reconciliation,
        [],
        [],
        fn txn ->
          case Txn.q(txn, "SELECT shape FROM schema_stamp") do
            [[@session_identity_shape]] ->
              report = Tightbeam.Assignments.reconcile_closed_cannot_proceed_in_txn(txn)

              Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                @closed_assignment_reconciliation_shape,
                System.system_time(:millisecond),
                @session_identity_shape
              ])

              if Txn.changes(txn) != 1 do
                raise ShapeError,
                  message: "closed assignment reconciliation lost its exact stamp transition"
              end

              {:migrated, report}

            [[@closed_assignment_reconciliation_shape]] ->
              :current

            [[shape]]
            when shape in [
                   @session_custody_shape,
                   @artifact_process_attribution_shape,
                   @session_custody_artifact_process_shape,
                   @attest_lifecycle_actor_shape,
                   @holder_role_shape
                 ] ->
              :current

            rows ->
              raise ShapeError,
                message:
                  "incompatible closed assignment reconciliation predecessor: #{inspect(rows)}"
          end
        end
      )

    case result do
      {:ok, :current} ->
        :ok

      {:ok, {:migrated, %{settled: settled, skipped: skipped}}} ->
        Logger.info(
          "closed assignment cannot-proceed reconciliation settled=#{length(settled)} skipped=#{length(skipped)}"
        )

        Enum.each(skipped, fn row ->
          Logger.warning(
            "closed assignment cannot-proceed left standing assignment=#{row.assignment_id} " <>
              "condition=#{row.condition_id} reason=#{row.reason}"
          )
        end)

        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "closed assignment reconciliation migration rolled back: #{Exception.message(error)}"
    end
  end

  # These are the existing attribution clauses in the stamped predecessor.
  # Process actors are preserved by the existing event stream; typed user and
  # session fields remain empty. No record data is rewritten.
  def process_actor_table_sql("work_items", sql),
    do:
      String.replace(
        sql,
        ~r/,\s*CHECK\(\(createdByUser IS NOT NULL\) != \(createdBySession IS NOT NULL\)\)/,
        ""
      )

  def process_actor_table_sql("work_item_bodies", sql),
    do:
      String.replace(
        sql,
        ~r/,\s*CHECK\(\(updatedByUser IS NOT NULL\) != \(updatedBySession IS NOT NULL\)\)/,
        ""
      )

  def process_actor_table_sql("assignments", sql) do
    sql
    |> String.replace(
      ~r/CHECK\(\(openedByUser IS NOT NULL\) != \(openedBySession IS NOT NULL\)\),\s*/,
      ""
    )
    |> String.replace(
      ~r/ AND\s+\(\(closedByUser IS NOT NULL\) \+ \(closedBySession IS NOT NULL\) \+ \(closedByProcess IS NOT NULL\) = 1\)/,
      ""
    )
  end

  def process_actor_table_sql("attests", sql),
    do:
      String.replace(
        sql,
        ~r/ AND\s+\(\(bySession IS NOT NULL\) != \(byUser IS NOT NULL\)\)/,
        " AND (bySession IS NULL OR byUser IS NULL)"
      )

  def process_actor_table_sql("assignment_reopenings", sql),
    do:
      String.replace(
        sql,
        ~r/,\s*CHECK\(\(reopenedByUser IS NOT NULL\) != \(reopenedBySession IS NOT NULL\)\)/,
        ""
      )

  def process_actor_table_sql("assignment_revocations", sql),
    do:
      String.replace(
        sql,
        ~r/CHECK\(\(revokedByUser IS NOT NULL\) \+ \(revokedBySession IS NOT NULL\) \+ \(revokedByProcess IS NOT NULL\) = 1\),\s*/,
        ""
      )

  def process_actor_table_sql("assignment_cannot_proceed", sql) do
    sql
    |> String.replace("openerRef TEXT NOT NULL", "openerRef TEXT")
    |> String.replace("disposerRef TEXT NOT NULL", "disposerRef TEXT")
  end

  def process_actor_table_sql("assignment_commit_ref_corrections", sql),
    do: String.replace(sql, "CHECK (actorKind IN ('user','session'))", "")

  def process_actor_table_sql("memento_history", sql),
    do: String.replace(sql, "CHECK(byKind IN ('session','user'))", "")

  def process_actor_table_sql("session_reparent_events", sql) do
    sql
    |> String.replace("CHECK (principalKind IN ('user','session'))", "")
    |> String.replace("CHECK (originAssignmentOpenerKind IN ('user','session'))", "")
    |> String.replace(
      ~r/,\s*CHECK \(\s*\(principalKind='user'.*?length\(principalRef\)>8\)\s*\)/s,
      ""
    )
  end

  def process_actor_table_sql("topline" <> _rest, sql) do
    String.replace(sql, "IN ('user','session')", "IN ('user','session','process')")
  end

  def process_actor_table_sql(_name, sql), do: sql

  defp upgrade_evidence_release(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[@launch_preparation_boot_shape]] ->
               :ok = Tightbeam.EvidenceSchemaRelease.stage_in_txn!(txn)

               Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                 @evidence_release_shape,
                 System.system_time(:millisecond),
                 @launch_preparation_boot_shape
               ])

               if Txn.changes(txn) != 1,
                 do:
                   raise(ShapeError,
                     message: "evidence migration lost its exact stamp transition"
                   )

               :ok

             [[shape]]
             when shape in [
                    @evidence_release_shape,
                    @session_identity_shape,
                    @closed_assignment_reconciliation_shape,
                    @session_custody_shape,
                    @artifact_process_attribution_shape,
                    @session_custody_artifact_process_shape,
                    @attest_lifecycle_actor_shape,
                    @holder_role_shape
                  ] ->
               Tightbeam.EvidenceSchemaRelease.validate_in_txn!(txn)

             rows ->
               raise ShapeError,
                 message: "incompatible evidence predecessor: #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message: "evidence migration rolled back: #{Exception.message(error)}"
    end
  end

  defp upgrade_decision_request_row_schema_revision(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[@notice_source_payload_shape]] ->
               :ok = Tightbeam.Escalation.migrate_decision_row_schema_revision_in_txn(txn)

               Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                 @decision_request_row_schema_shape,
                 System.system_time(:millisecond),
                 @notice_source_payload_shape
               ])

               if Txn.changes(txn) != 1 do
                 raise ShapeError,
                   message:
                     "decision request row schema migration lost its exact stamp transition"
               end

               :ok

             [[shape]]
             when shape in [
                    @decision_request_row_schema_shape,
                    @launch_preparation_boot_shape,
                    @session_identity_shape,
                    @closed_assignment_reconciliation_shape,
                    @session_custody_shape,
                    @artifact_process_attribution_shape,
                    @session_custody_artifact_process_shape,
                    @attest_lifecycle_actor_shape,
                    @holder_role_shape,
                    @evidence_release_shape
                  ] ->
               :ok =
                 Tightbeam.Escalation.validate_decision_row_schema_revision_in_txn(
                   txn,
                   :current
                 )

             rows ->
               raise ShapeError,
                 message: "incompatible decision request row schema predecessor: #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "decision request row schema migration failed and was rolled back: #{Exception.message(error)}"
    end
  end

  defp migrate_supervision_batch_delivery_guards(db) do
    case DB.transaction(db, fn txn -> migrate_supervision_batch_delivery_guards_in_txn(txn) end) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "incompatible_supervision_liveness_v1: batch guard migration failed: #{Exception.message(error)}"
    end
  end

  defp migrate_owned_liveness_trigger_in_txn(txn, expected, previous_sql) do
    case Txn.q(
           txn,
           "SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?1",
           [expected.name]
         ) do
      [] ->
        :ok = Txn.exec(txn, expected.sql)
        validate_owned_object!(txn, expected)

      [[actual_sql]] when is_binary(actual_sql) ->
        case trigger_shape(actual_sql, expected.sql, previous_sql) do
          :current ->
            :ok

          :predecessor ->
            :ok = Txn.exec(txn, "DROP TRIGGER #{expected.name}")
            :ok = Txn.exec(txn, expected.sql)
            validate_owned_object!(txn, expected)

          :incompatible ->
            incompatible_supervision_liveness!(
              "malformed owned object #{expected.name} before batched delivery migration"
            )
        end

      rows ->
        incompatible_supervision_liveness!(
          "malformed owned object #{expected.name}: #{inspect(rows)}"
        )
    end
  end

  defp trigger_shape(actual, current, previous) do
    cond do
      same_schema_sql?(actual, current) -> :current
      same_schema_sql?(actual, previous) -> :predecessor
      true -> :incompatible
    end
  end

  defp same_schema_sql?(a, b), do: normalize_schema_sql(a) == normalize_schema_sql(b)

  @doc false
  @spec upgrade_supervision_receipt_cancellation_v1(DB.server()) :: :ok
  def upgrade_supervision_receipt_cancellation_v1(db) do
    {:ok, [[foreign_keys]]} = DB.query(db, "PRAGMA foreign_keys")
    {:ok, [[legacy_alter_table]]} = DB.query(db, "PRAGMA legacy_alter_table")
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")
    :ok = DB.execute(db, "PRAGMA legacy_alter_table = ON")

    Tightbeam.Schema.Restoration.with_diagnostics :upgrade_supervision_receipt_cancellation_v1 do
      case DB.transaction(db, &upgrade_supervision_receipt_cancellation_v1_in_txn/1) do
        {:ok, :ok} ->
          :ok

        {:error, %ShapeError{} = error} ->
          raise error

        {:error, error} ->
          raise ShapeError,
            message:
              "incompatible_supervision_receipt_cancellation_v1: migration failed: #{Exception.message(error)}"
      end
    after
      :ok = DB.execute(db, "PRAGMA legacy_alter_table = #{legacy_alter_table}")
      :ok = DB.execute(db, "PRAGMA foreign_keys = #{foreign_keys}")
    end
  end

  defp upgrade_supervision_receipt_cancellation_v1_in_txn(%Txn{} = txn) do
    [[shape]] = Txn.q(txn, "SELECT shape FROM schema_stamp")

    unless shape in [
             @work_item_owner_link_shape,
             @assignment_source_replacement_shape,
             @notice_source_payload_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape,
             @decision_request_row_schema_shape
           ] do
      incompatible_supervision_liveness!(
        "receipt cancellation predecessor stamp #{inspect(shape)}"
      )
    end

    marker =
      Enum.find(@supervision_receipt_cancellation_liveness_objects, fn object ->
        object.name == "supervision_receipt_cancellation_epoch"
      end)

    if owned_object_present?(txn, marker) do
      validate_owned_object!(txn, marker)

      case Txn.q(
             txn,
             "SELECT shape FROM supervision_receipt_cancellation_epoch WHERE id=0"
           ) do
        [[@supervision_receipt_cancellation_shape]] ->
          :ok

        rows ->
          Logger.warning(
            "supervision_receipt_cancellation_epoch row 0 unavailable: #{inspect(rows)}"
          )

          :ok
      end
    else
      migrate_supervision_receipt_cancellation_v1_in_txn(txn, marker)
    end
  end

  defp migrate_supervision_receipt_cancellation_v1_in_txn(txn, marker) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wake_cancellations))

    old_table = Enum.find(@cannot_proceed_liveness_objects, &(&1.name == "wake_cancellations"))

    new_table =
      Enum.find(
        @supervision_receipt_cancellation_liveness_objects,
        &(&1.name == "wake_cancellations")
      )

    validate_owned_object!(txn, old_table)

    triggers =
      Enum.filter(@supervision_receipt_cancellation_liveness_objects, fn object ->
        object.type == "trigger" and
          object.name in [
            "wake_cancellations_pending_insert",
            "wakes_typed_cancellation_required"
          ]
      end)

    Enum.each(triggers, &validate_owned_object!(txn, &1))

    Enum.each(triggers, fn trigger ->
      :ok = Txn.exec(txn, "DROP TRIGGER #{trigger.name}")
    end)

    [[cancellation_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wake_cancellations")

    :ok =
      Txn.exec(
        txn,
        "ALTER TABLE wake_cancellations RENAME TO wake_cancellations_receipt_source_previous_v1"
      )

    :ok = Txn.exec(txn, new_table.sql)

    columns =
      "wakeId,wakeState,canceledAt,requesterKind,requesterId,reasonKind," <>
        "causalSourceKind,causalSourceId,outcomeKind,replacementWakeId," <>
        "dispositionKind,dispositionId,primaryWorkKind,primaryWorkId,workImpactKind," <>
        "livenessTriggerKind,livenessTriggerId,actionNeeded"

    Txn.q(
      txn,
      "INSERT INTO wake_cancellations (#{columns}) SELECT #{columns} FROM wake_cancellations_receipt_source_previous_v1"
    )

    if Txn.changes(txn) != cancellation_count do
      raise ShapeError,
        message:
          "receipt cancellation migration copied #{Txn.changes(txn)} of #{cancellation_count} rows"
    end

    [[^cancellation_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wake_cancellations")

    :ok = Txn.exec(txn, "DROP TABLE wake_cancellations_receipt_source_previous_v1")

    Enum.each(triggers, fn trigger -> :ok = Txn.exec(txn, trigger.sql) end)
    validate_owned_object!(txn, new_table)

    :ok = Txn.exec(txn, marker.sql)

    Txn.q(
      txn,
      "INSERT INTO supervision_receipt_cancellation_epoch (id,shape,activatedAt,principal) VALUES (0,?1,?2,'process:tightbeam')",
      [@supervision_receipt_cancellation_shape, System.system_time(:millisecond)]
    )

    validate_owned_object!(txn, marker)

    case Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wake_cancellations)) --
           previous_fk_violations do
      [] ->
        :ok

      rows ->
        raise ShapeError,
          message: "receipt cancellation migration left invalid foreign keys: #{inspect(rows)}"
    end
  end

  @doc false
  @spec upgrade_assignment_source_replacement_v1(DB.server()) :: :ok
  def upgrade_assignment_source_replacement_v1(db) do
    {:ok, [[foreign_keys]]} = DB.query(db, "PRAGMA foreign_keys")
    {:ok, [[legacy_alter_table]]} = DB.query(db, "PRAGMA legacy_alter_table")
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")
    :ok = DB.execute(db, "PRAGMA legacy_alter_table = ON")

    Tightbeam.Schema.Restoration.with_diagnostics :upgrade_assignment_source_replacement_v1 do
      case DB.transaction(db, &upgrade_assignment_source_replacement_v1_in_txn/1) do
        {:ok, :ok} ->
          :ok

        {:error, %ShapeError{} = error} ->
          raise error

        {:error, error} ->
          raise ShapeError,
            message:
              "incompatible_assignment_source_replacement_v1: migration failed: #{Exception.message(error)}"
      end
    after
      :ok = DB.execute(db, "PRAGMA legacy_alter_table = #{legacy_alter_table}")
      :ok = DB.execute(db, "PRAGMA foreign_keys = #{foreign_keys}")
    end
  end

  defp upgrade_assignment_source_replacement_v1_in_txn(%Txn{} = txn) do
    marker =
      Enum.find(@supervision_receipt_cancellation_liveness_objects, fn object ->
        object.name == "supervision_receipt_cancellation_epoch"
      end)

    marker_shape = fn ->
      validate_owned_object!(txn, marker)

      case Txn.q(
             txn,
             "SELECT shape FROM supervision_receipt_cancellation_epoch WHERE id=0"
           ) do
        [[@supervision_receipt_cancellation_shape]] ->
          :ok

        rows ->
          Logger.warning(
            "supervision_receipt_cancellation_epoch row 0 unavailable: #{inspect(rows)}"
          )

          :ok
      end
    end

    case Txn.q(txn, "SELECT shape FROM schema_stamp") do
      [[shape]]
      when shape in [
             @assignment_source_replacement_shape,
             @notice_source_payload_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape,
             @decision_request_row_schema_shape
           ] ->
        :ok = marker_shape.()

        current_liveness_objects = assignment_source_replacement_liveness_objects(txn)

        Enum.each(
          Enum.filter(current_liveness_objects, fn object ->
            object.name in [
              "wake_cancellations",
              "wake_cancellations_pending_insert",
              "wakes_typed_cancellation_required"
            ]
          end),
          &validate_owned_object!(txn, &1)
        )

        :ok

      [[@work_item_owner_link_shape]] ->
        previous_fk_violations =
          Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wake_cancellations))

        :ok = marker_shape.()

        old_table =
          Enum.find(@supervision_receipt_cancellation_liveness_objects, fn object ->
            object.name == "wake_cancellations"
          end)

        new_table =
          Enum.find(@assignment_source_replacement_liveness_objects, fn object ->
            object.name == "wake_cancellations"
          end)

        old_triggers =
          Enum.filter(@supervision_receipt_cancellation_liveness_objects, fn object ->
            object.type == "trigger" and
              object.name in [
                "wake_cancellations_pending_insert",
                "wakes_typed_cancellation_required"
              ]
          end)

        new_triggers =
          Enum.filter(@assignment_source_replacement_liveness_objects, fn object ->
            object.type == "trigger" and
              object.name in [
                "wake_cancellations_pending_insert",
                "wakes_typed_cancellation_required"
              ]
          end)

        validate_owned_object!(txn, old_table)
        Enum.each(old_triggers, &validate_owned_object!(txn, &1))

        Enum.each(old_triggers, fn trigger ->
          :ok = Txn.exec(txn, "DROP TRIGGER #{trigger.name}")
        end)

        [[cancellation_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wake_cancellations")

        :ok =
          Txn.exec(
            txn,
            "ALTER TABLE wake_cancellations RENAME TO wake_cancellations_assignment_replacement_previous_v1"
          )

        :ok = Txn.exec(txn, new_table.sql)

        columns =
          "wakeId,wakeState,canceledAt,requesterKind,requesterId,reasonKind," <>
            "causalSourceKind,causalSourceId,outcomeKind,replacementWakeId," <>
            "dispositionKind,dispositionId,primaryWorkKind,primaryWorkId,workImpactKind," <>
            "livenessTriggerKind,livenessTriggerId,actionNeeded"

        Txn.q(
          txn,
          "INSERT INTO wake_cancellations (#{columns}) SELECT #{columns} FROM wake_cancellations_assignment_replacement_previous_v1"
        )

        if Txn.changes(txn) != cancellation_count do
          raise ShapeError,
            message:
              "assignment source replacement migration copied #{Txn.changes(txn)} of #{cancellation_count} wake cancellations"
        end

        [[^cancellation_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wake_cancellations")

        :ok = Txn.exec(txn, "DROP TABLE wake_cancellations_assignment_replacement_previous_v1")
        Enum.each(new_triggers, fn trigger -> :ok = Txn.exec(txn, trigger.sql) end)
        validate_owned_object!(txn, new_table)
        Enum.each(new_triggers, &validate_owned_object!(txn, &1))

        case Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wake_cancellations)) --
               previous_fk_violations do
          [] ->
            :ok

          rows ->
            raise ShapeError,
              message:
                "assignment source replacement migration left invalid foreign keys: #{inspect(rows)}"
        end

        Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
          @assignment_source_replacement_shape,
          System.system_time(:millisecond),
          @work_item_owner_link_shape
        ])

        if Txn.changes(txn) != 1 do
          raise ShapeError,
            message:
              "migration #{@work_item_owner_link_shape} -> #{@assignment_source_replacement_shape} lost its exact stamp transition"
        end

        :ok

      rows ->
        raise ShapeError,
          message: "incompatible assignment source replacement predecessor: #{inspect(rows)}"
    end
  end

  @doc false
  @spec upgrade_effort_holder_activity_cancellation_v1(DB.server()) :: :ok
  def upgrade_effort_holder_activity_cancellation_v1(db) do
    # Run once and recorded by its epoch row. The restore pragma also covers a
    # failed transaction, so schema editing is never left enabled.
    case DB.migration_transaction(
           db,
           :effort_holder_activity_cancellation_v1,
           [],
           ["PRAGMA writable_schema = OFF"],
           &upgrade_effort_holder_activity_cancellation_v1_in_txn/1
         ) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "incompatible_effort_holder_activity_cancellation_v1: migration failed: #{Exception.message(error)}"
    end
  end

  defp upgrade_effort_holder_activity_cancellation_v1_in_txn(%Txn{} = txn) do
    case Txn.q(txn, "SELECT shape FROM schema_stamp") do
      [[shape]]
      when shape in [
             @assignment_source_replacement_shape,
             @notice_source_payload_shape,
             @decision_request_row_schema_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape
           ] ->
        if effort_holder_activity_cancellation_active?(txn) do
          Enum.each(
            Enum.filter(assignment_source_replacement_liveness_objects(txn), fn object ->
              object.name in [
                "effort_holder_activity_cancellation_epoch",
                "wake_cancellations",
                "wake_cancellations_pending_insert",
                "wakes_typed_cancellation_required"
              ]
            end),
            &validate_owned_object!(txn, &1)
          )

          :ok
        else
          migrate_effort_holder_activity_cancellation_v1_in_txn(txn)
        end

      rows ->
        raise ShapeError,
          message:
            "incompatible_effort_holder_activity_cancellation_v1 predecessor: #{inspect(rows)}"
    end
  end

  # The new CHECK only adds alternatives, so every stored row already satisfies
  # it and the table's stored format is unchanged. SQLite's documented
  # procedure for such a change rewrites the stored definition in place, with
  # no table copy, so boot does no data work here:
  # https://sqlite.org/lang_altertable.html#otheralter
  defp migrate_effort_holder_activity_cancellation_v1_in_txn(txn) do
    old_table =
      Enum.find(
        @assignment_source_replacement_liveness_objects,
        &(&1.name == "wake_cancellations")
      )

    new_table =
      Enum.find(@effort_holder_activity_cancellation_objects, &(&1.name == "wake_cancellations"))

    marker =
      Enum.find(@effort_holder_activity_cancellation_objects, fn object ->
        object.name == "effort_holder_activity_cancellation_epoch"
      end)

    trigger_names = ~w(wake_cancellations_pending_insert wakes_typed_cancellation_required)

    triggers =
      Enum.filter(@effort_holder_activity_cancellation_objects, fn object ->
        object.type == "trigger" and object.name in trigger_names
      end)

    validate_owned_object!(txn, old_table)
    Enum.each(triggers, &validate_owned_object!(txn, &1))

    stored_sql =
      new_table.sql
      |> String.replace(~r/\bIF\s+NOT\s+EXISTS\s+/u, "", global: false)
      |> String.trim()
      |> String.trim_trailing(";")

    [[schema_version]] = Txn.q(txn, "PRAGMA schema_version")
    :ok = Txn.exec(txn, "PRAGMA writable_schema = ON")

    Txn.q(
      txn,
      "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='wake_cancellations'",
      [stored_sql]
    )

    1 = Txn.changes(txn)
    :ok = Txn.exec(txn, "PRAGMA schema_version = #{schema_version + 1}")
    # RESET also reloads this connection's schema, so the owner enforces the
    # new CHECK at once; the version bump makes other connections reload.
    :ok = Txn.exec(txn, "PRAGMA writable_schema = RESET")
    :ok = Txn.exec(txn, marker.sql)

    Txn.q(
      txn,
      "INSERT INTO effort_holder_activity_cancellation_epoch (id,shape,activatedAt,principal) VALUES (0,?1,?2,'process:tightbeam')",
      [@effort_holder_activity_cancellation_shape, System.system_time(:millisecond)]
    )

    validate_owned_object!(txn, new_table)
    Enum.each(triggers, &validate_owned_object!(txn, &1))
    validate_owned_object!(txn, marker)
  end

  defp row_reaction_cancellation_active?(txn) do
    Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
      @row_reaction_cancellation_migration
    ]) == [[1]]
  end

  defp retirement_cancellation_active?(txn) do
    Txn.q(txn, "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId=?1", [
      @retirement_cancellation_migration
    ]) == [[1]]
  end

  defp upgrade_retirement_cancellation(db) do
    case DB.migration_transaction(
           db,
           :retirement_cancellation,
           [],
           ["PRAGMA writable_schema = OFF"],
           fn txn ->
             current =
               Enum.find(@retirement_cancellation_objects, &(&1.name == "wake_cancellations"))

             if retirement_cancellation_active?(txn) do
               validate_owned_object!(txn, current)
             else
               unless row_reaction_cancellation_active?(txn),
                 do:
                   raise(ShapeError,
                     message: "retirement cancellation requires its stamped predecessor"
                   )

               previous =
                 Enum.find(@row_reaction_cancellation_objects, &(&1.name == "wake_cancellations"))

               validate_owned_object!(txn, previous)

               sql =
                 current.sql
                 |> String.replace(~r/\bIF\s+NOT\s+EXISTS\s+/u, "", global: false)
                 |> String.trim()
                 |> String.trim_trailing(";")

               [[version]] = Txn.q(txn, "PRAGMA schema_version")
               :ok = Txn.exec(txn, "PRAGMA writable_schema = ON")

               Txn.q(
                 txn,
                 "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='wake_cancellations'",
                 [sql]
               )

               1 = Txn.changes(txn)
               :ok = Txn.exec(txn, "PRAGMA schema_version = #{version + 1}")
               :ok = Txn.exec(txn, "PRAGMA writable_schema = RESET")

               Txn.q(
                 txn,
                 """
                 INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal)
                 VALUES(?1,?2,0,'release_upgrade','process:tightbeam')
                 """,
                 [@retirement_cancellation_migration, System.system_time(:millisecond)]
               )

               validate_owned_object!(txn, current)
             end

             :ok
           end
         ) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  @doc false
  def upgrade_row_reaction_cancellation_v1(db) do
    case DB.migration_transaction(
           db,
           :row_reaction_cancellation_v1,
           [],
           ["PRAGMA writable_schema = OFF"],
           fn txn ->
             current =
               Enum.find(@row_reaction_cancellation_objects, &(&1.name == "wake_cancellations"))

             if row_reaction_cancellation_active?(txn) do
               expected =
                 if retirement_cancellation_active?(txn),
                   do:
                     Enum.find(
                       @retirement_cancellation_objects,
                       &(&1.name == "wake_cancellations")
                     ),
                   else: current

               validate_owned_object!(txn, expected)
             else
               unless effort_holder_activity_cancellation_active?(txn),
                 do:
                   raise(ShapeError,
                     message: "row reaction cancellation requires its stamped predecessor"
                   )

               previous =
                 Enum.find(
                   @effort_holder_activity_cancellation_objects,
                   &(&1.name == "wake_cancellations")
                 )

               validate_owned_object!(txn, previous)
               # Widen only source-owned declared DDL, never infer a live shape.
               sql =
                 current.sql
                 |> String.replace(~r/\bIF\s+NOT\s+EXISTS\s+/u, "", global: false)
                 |> String.trim()
                 |> String.trim_trailing(";")

               [[version]] = Txn.q(txn, "PRAGMA schema_version")
               :ok = Txn.exec(txn, "PRAGMA writable_schema = ON")

               Txn.q(
                 txn,
                 "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='wake_cancellations'",
                 [sql]
               )

               1 = Txn.changes(txn)
               :ok = Txn.exec(txn, "PRAGMA schema_version = #{version + 1}")
               :ok = Txn.exec(txn, "PRAGMA writable_schema = RESET")

               Txn.q(
                 txn,
                 """
                 INSERT INTO supervision_liveness_migrations(migrationId,appliedAt,affectedRows,cause,principal)
                 VALUES(?1,?2,0,'release_upgrade','process:tightbeam')
                 """,
                 [@row_reaction_cancellation_migration, System.system_time(:millisecond)]
               )

               validate_owned_object!(txn, current)
             end

             :ok
           end
         ) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  @doc false
  @spec upgrade_effort_request_exit_v1(DB.server()) :: :ok
  def upgrade_effort_request_exit_v1(db) do
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

    Tightbeam.Schema.Restoration.with_diagnostics :upgrade_effort_request_exit_v1 do
      case DB.transaction(db, &upgrade_effort_request_exit_v1_in_txn/1) do
        {:ok, :ok} ->
          :ok

        {:error, %ShapeError{} = error} ->
          raise error

        {:error, error} ->
          raise ShapeError,
            message:
              "incompatible_effort_request_exit_v1: migration failed: #{Exception.message(error)}"
      end
    after
      :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
    end
  end

  defp upgrade_effort_request_exit_v1_in_txn(%Txn{} = txn) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(
        txn,
        ~w(wake_cancellations decision_requests)
      )

    case Txn.q(txn, "SELECT shape FROM schema_stamp") do
      [[@effort_request_exit_previous_shape]] ->
        :ok

      rows ->
        raise ShapeError,
          message: "incompatible_effort_request_exit_v1: predecessor stamp #{inspect(rows)}"
    end

    for name <- [
          "wakes_typed_cancellation_required",
          "wake_cancellations_pending_insert"
        ] do
      :ok = Txn.exec(txn, "DROP TRIGGER IF EXISTS #{name}")
    end

    :ok =
      Txn.exec(
        txn,
        "ALTER TABLE wake_cancellations RENAME TO wake_cancellations_effort_exit_v1"
      )

    table = Enum.find(@supervision_liveness_objects, &(&1.name == "wake_cancellations"))
    :ok = Txn.exec(txn, table.sql)

    columns =
      "wakeId,wakeState,canceledAt,requesterKind,requesterId,reasonKind," <>
        "causalSourceKind,causalSourceId,outcomeKind,replacementWakeId," <>
        "dispositionKind,dispositionId,primaryWorkKind,primaryWorkId,workImpactKind," <>
        "livenessTriggerKind,livenessTriggerId,actionNeeded"

    :ok =
      Txn.exec(
        txn,
        "INSERT INTO wake_cancellations (#{columns}) SELECT #{columns} FROM wake_cancellations_effort_exit_v1"
      )

    :ok = Txn.exec(txn, "DROP TABLE wake_cancellations_effort_exit_v1")

    for name <- [
          "wake_cancellations_pending_insert",
          "wakes_typed_cancellation_required"
        ] do
      object = Enum.find(@supervision_liveness_objects, &(&1.name == name))
      :ok = Txn.exec(txn, object.sql)
    end

    Txn.q(txn, "UPDATE schema_stamp SET shape=?2, stampedAt=?3 WHERE shape=?1", [
      @effort_request_exit_previous_shape,
      @effort_request_exit_shape,
      System.system_time(:millisecond)
    ])

    if Txn.changes(txn) != 1,
      do: raise(ShapeError, message: "incompatible_effort_request_exit_v1: stamp race")

    case Tightbeam.Schema.migration_foreign_keys_in_txn(
           txn,
           ~w(wake_cancellations decision_requests)
         ) -- previous_fk_violations do
      [] ->
        :ok

      rows ->
        raise ShapeError,
          message: "incompatible_effort_request_exit_v1: foreign key check #{inspect(rows)}"
    end
  end

  defp ensure_stamp_table(db) do
    # The actual DB owner holds admission; callers cannot supply a Boolean.
    # Revalidation and the first DDL share the owner's BEGIN IMMEDIATE.
    case DB.prepare_schema(db) do
      :ok -> :ok
      {:error, error} -> raise error
    end
  end

  @doc false
  def prepare_tour_birth(db, base_dir) do
    if File.lstat(Path.join(base_dir, "identity")) == {:error, :enoent} do
      case DB.prepare_schema(DB.migration_context(db), true) do
        :ok -> :ok
        {:error, error} -> raise error
      end
    end

    :ok
  end

  @doc false
  def record_fresh_tour_birth_in_txn(%Txn{} = txn) do
    at = System.system_time(:millisecond)
    Txn.exec(txn, @fresh_owner_link_origin_ddl)

    Txn.q(
      txn,
      "INSERT INTO #{@fresh_owner_link_origin_table}(id,origin,createdAt) VALUES(1,'fresh',?1)",
      [at]
    )

    Txn.q(txn, "INSERT INTO schema_stamp(shape,stampedAt) VALUES(?1,?2)", [
      @pre_liveness_shape,
      at
    ])

    Txn.exec(txn, Tightbeam.Org.settings_ddl())
    Tightbeam.FirstRunTour.mark_fresh_in_txn(txn)
  end

  defp ensure_fresh_owner_link_origin(db) do
    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, []} ->
        case DB.query(
               db,
               "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT IN ('schema_stamp', '#{@fresh_owner_link_origin_table}') LIMIT 1"
             ) do
          {:ok, []} ->
            :ok = DB.execute(db, @fresh_owner_link_origin_ddl)

            {:ok, []} =
              DB.query(
                db,
                "INSERT OR IGNORE INTO #{@fresh_owner_link_origin_table}(id,origin,createdAt) VALUES(1,'fresh',?1)",
                [System.system_time(:millisecond)]
              )

            :ok

          {:ok, [_ | _]} ->
            :ok

          other ->
            raise ShapeError,
              message: "incompatible fresh owner-link origin probe: #{inspect(other)}"
        end

      {:ok, [_ | _]} ->
        :ok

      other ->
        raise ShapeError,
          message:
            "incompatible schema stamp probe for fresh owner-link origin: #{inspect(other)}"
    end
  end

  defp check_shape(db) do
    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, [[@work_item_owner_link_shape]]} ->
        check_work_item_owner_link_shape(db)

      {:ok, [[shape]]}
      when shape in [@assignment_source_replacement_shape, @notice_source_payload_shape] ->
        check_work_item_owner_link_shape(db)

      {:ok, [[shape]]}
      when shape in [
             @decision_request_row_schema_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape
           ] ->
        :ok = check_work_item_owner_link_shape(db)
        :ok = check_decision_request_row_schema_shape(db)

        if shape in [
             @session_custody_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape
           ],
           do: check_session_custody_shape(db),
           else: :ok

      {:ok, [[shape]]}
      when shape in [
             @cursor_provider_shape,
             @cannot_proceed_shape,
             @settlement_shape,
             @terminal_credential_shape,
             @agent_reparent_shape,
             @identity_publication_denial_diagnostic_shape,
             @artifact_origin_shape
           ] ->
        :ok

      {:ok, [[@legacy_cursor_provider_shape]]} ->
        :ok

      {:ok, [[@addressed_po_shape]]} ->
        :ok

      {:ok, [[@pi_shape]]} ->
        :ok

      {:ok, [[stamp]]}
      when stamp in [
             @durability_shape,
             @reparent_shape,
             @firehose_shape,
             @r1_shape,
             @o2_shape,
             @o2_pre_liveness_shape
           ] ->
        :ok

      {:ok, [[@shape]]} ->
        :ok

      {:ok, [[@admission_previous_shape]]} ->
        upgrade_wait_admission_v1(db, @admission_previous_shape)

      {:ok, [[@admission_pre_liveness_previous_shape]]} ->
        upgrade_wait_admission_v1(db, @admission_pre_liveness_previous_shape)

      {:ok, [[@row_driven_coverage_previous_shape]]} ->
        upgrade_row_driven_coverage_v1(db, @row_driven_coverage_previous_shape)

      {:ok, [[@coverage_pre_liveness_previous_shape]]} ->
        upgrade_row_driven_coverage_v1(db, @coverage_pre_liveness_previous_shape)

      {:ok, [[@pre_liveness_shape]]} ->
        :ok

      {:ok, [[@pre_liveness_rules_shape]]} ->
        upgrade_row_driven_waits_v1(db, @pre_liveness_rules_shape)

      {:ok, [[@pre_liveness_identity_shape]]} ->
        upgrade_liveness_progress_receipts_v1(db, @pre_liveness_identity_shape)

      {:ok, [[@row_driven_waits_previous_shape]]} ->
        upgrade_row_driven_waits_v1(db)

      {:ok, [[@row_driven_rules_previous_shape]]} ->
        upgrade_row_driven_rules_v1(db)

      {:ok, [[@liveness_progress_receipts_previous_shape]]} ->
        upgrade_liveness_progress_receipts_v1(db)

      {:ok, [[@identity_render_stamp_previous_shape]]} ->
        :ok = upgrade_identity_render_stamp_v1(db)
        check_shape(db)

      {:ok, [[@effort_request_exit_previous_shape]]} ->
        :ok = upgrade_effort_request_exit_v1(db)
        :ok = upgrade_identity_render_stamp_v1(db)
        check_shape(db)

      {:ok, [[@notice_batching_pre_liveness_shape]]} ->
        :ok = upgrade_identity_render_stamp_v1(db, @notice_batching_pre_liveness_shape)
        check_shape(db)

      {:ok, [[@terminal_decision_shape]]} ->
        :ok = migrate_notice_batching_v1_019(db, @terminal_decision_shape, true)
        check_shape(db)

      {:ok, [[@terminal_decision_liveness_shape]]} ->
        :ok = migrate_notice_batching_v1_019(db, @terminal_decision_liveness_shape, true)
        check_shape(db)

      {:ok, [[@operator_decision_shape]]} ->
        :ok = migrate_operator_decision_v1(db)
        check_shape(db)

      {:ok, [[@model_identity_shape]]} ->
        :ok = migrate_model_identity_v1(db)
        check_shape(db)

      {:ok, []} ->
        # No stamp. Either a database this build is about to create, or one
        # written before stamping existed. Those are DIFFERENT, and telling
        # them apart is the whole point — an unstamped database with a
        # `sessions` table in it predates the structured model identity.
        unstamped(db)

      {:ok, [[found]]} ->
        raise ShapeError, """
        this Tightbeam database was written by a different build.

          stamped: #{found}
          this build: #{@holder_role_shape}
        This build can migrate #{@model_identity_shape} or #{@operator_decision_shape}
        to #{@terminal_decision_liveness_shape}, then #{@effort_request_exit_previous_shape}.
        It can migrate #{@terminal_decision_shape} through
        #{@effort_request_exit_previous_shape} to #{@row_driven_waits_previous_shape},
        then #{@shape}, #{@o2_shape}, #{@r1_shape}, #{@firehose_shape}, and
        #{@cursor_provider_shape}.
        It can also migrate
        #{@effort_request_exit_previous_shape} to #{@effort_request_exit_shape},
        then through the same row-driven chain to #{@cursor_provider_shape}.
        It then migrates to #{@cannot_proceed_shape}, followed atomically by
        #{@settlement_shape}, #{@terminal_credential_shape}, #{@agent_reparent_shape},
        #{@artifact_origin_shape}, #{@identity_publication_denial_diagnostic_shape},
        then #{@work_item_owner_link_shape}, #{@assignment_source_replacement_shape},
        and #{@notice_source_payload_shape}, #{@decision_request_row_schema_shape},
        then #{@launch_preparation_boot_shape}, followed by #{@evidence_release_shape} and
        #{@closed_assignment_reconciliation_shape}, followed by
        #{@artifact_process_attribution_shape} or #{@session_custody_shape},
        then #{@session_custody_artifact_process_shape}, then #{@attest_lifecycle_actor_shape},
        and #{@holder_role_shape}.
        No migration is defined for the stamped shape above. Keep the database
        in place and run a Tightbeam build that recognizes that exact stamp.
        """

      # More than one shape stamped. Nothing writes a second row, so this is a
      # database in a state this build has no reading for — which is a refusal
      # like any other, not an unhandled case falling out as a CaseClauseError.
      {:ok, [_ | _] = rows} ->
        raise ShapeError, """
        this Tightbeam database carries MORE THAN ONE shape stamp.

          stamped: #{rows |> List.flatten() |> Enum.join(", ")}
          this build: #{@holder_role_shape}
        Nothing in Tightbeam writes a second stamp, so this database was
        assembled by something else. Move it aside and let it be recreated.
        """
    end
  end

  defp check_decision_request_row_schema_shape(db) do
    case DB.transaction(db, fn txn ->
           Tightbeam.Escalation.validate_decision_row_schema_revision_in_txn(txn, :current)
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message: "incompatible decision request row schema stamp: #{Exception.message(error)}"
    end
  end

  defp check_session_custody_shape(db) do
    for {table, column} <- [
          {"assignments", "currentOpenerSessionKey"},
          {"decision_requests", "currentRaiserSessionKey"},
          {"decision_requests", "currentExpecterSessionKey"},
          {"harklight_wake_deliveries", "currentRecipientSessionKey"},
          {"harklight_wake_handles", "currentReceiverSessionKey"},
          {"harklight_send_operations", "currentReceiverSessionKey"}
        ] do
      {:ok, columns} = DB.query(db, "PRAGMA table_info(#{table})")

      unless Enum.any?(columns, fn
               [_, ^column, "TEXT", 0, nil, 0] -> true
               _ -> false
             end),
             do:
               raise(ShapeError,
                 message: "incompatible session custody column #{table}.#{column}"
               )

      {:ok, keys} = DB.query(db, "PRAGMA foreign_key_list(#{table})")

      unless Enum.any?(keys, fn
               [_, _, "sessions", ^column, "sessionKey", _, _, _] -> true
               _ -> false
             end),
             do:
               raise(ShapeError,
                 message: "incompatible session custody reference #{table}.#{column}"
               )
    end

    {:ok, [[reparent_sql]]} =
      DB.query(
        db,
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='session_reparent_events'"
      )

    unless reparent_sql == Tightbeam.SessionReparent.multi_table_sql(),
      do: raise(ShapeError, message: "incompatible multi-assignment reparent history")

    {:ok, [[idempotency_sql]]} =
      DB.query(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name='wire_idempotency'")

    unless String.contains?(idempotency_sql, "'session-custody-transfer'") and
             String.contains?(idempotency_sql, "canonicalResponse IS NOT NULL"),
           do: raise(ShapeError, message: "incompatible custody idempotency ledger")

    :ok
  end

  defp check_work_item_owner_link_shape(db) do
    {:ok, columns} = DB.query(db, "PRAGMA table_info(work_items)")

    unless Enum.any?(columns, fn
             [_cid, "deliveryOwnerSessionKey", "TEXT", 0, nil, 0] -> true
             _ -> false
           end) do
      raise ShapeError,
        message:
          "incompatible #{@work_item_owner_link_shape}: work_items.deliveryOwnerSessionKey must be nullable TEXT"
    end

    {:ok, foreign_keys} = DB.query(db, "PRAGMA foreign_key_list(work_items)")

    unless Enum.any?(foreign_keys, fn
             [
               _id,
               _seq,
               "sessions",
               "deliveryOwnerSessionKey",
               "sessionKey",
               _on_update,
               _on_delete,
               _match
             ] ->
               true

             _ ->
               false
           end) do
      raise ShapeError,
        message:
          "incompatible #{@work_item_owner_link_shape}: deliveryOwnerSessionKey must reference sessions(sessionKey)"
    end

    {:ok, bootstrap_origin} =
      DB.query(
        db,
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1",
        [@fresh_owner_link_origin_table]
      )

    if bootstrap_origin != [] do
      raise ShapeError,
        message:
          "incompatible #{@work_item_owner_link_shape}: fresh-bootstrap origin marker was not consumed"
    end

    :ok
  end

  # R1 follows completed O2 activation, for both fresh and upgraded databases.
  # The two nullable columns and exact successor stamp commit atomically.
  # Historical module DDL stays intact so interrupted older bootstraps cannot
  # acquire new columns before the exact O2 predecessor is established.
  defp upgrade_r1(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[shape]]
             when shape in [
                    @cursor_provider_shape,
                    @settlement_shape,
                    @terminal_credential_shape,
                    @agent_reparent_shape,
                    @artifact_origin_shape,
                    @identity_publication_denial_diagnostic_shape,
                    @notice_source_payload_shape,
                    @launch_preparation_boot_shape,
                    @session_identity_shape,
                    @closed_assignment_reconciliation_shape,
                    @session_custody_shape,
                    @artifact_process_attribution_shape,
                    @session_custody_artifact_process_shape,
                    @attest_lifecycle_actor_shape,
                    @holder_role_shape,
                    @evidence_release_shape,
                    @decision_request_row_schema_shape,
                    @assignment_source_replacement_shape,
                    @work_item_owner_link_shape
                  ] ->
               :ok

             [[@legacy_cursor_provider_shape]] ->
               :ok

             [[stamp]]
             when stamp in [
                    @cannot_proceed_shape,
                    @addressed_po_shape,
                    @pi_shape,
                    @durability_shape,
                    @reparent_shape,
                    @firehose_shape,
                    @r1_shape
                  ] ->
               :ok

             [[@o2_shape]] ->
               previous_fk_violations =
                 Tightbeam.Schema.migration_foreign_keys_in_txn(
                   txn,
                   ~w(assignments condition_facts)
                 )

               Txn.q(txn, "ALTER TABLE assignments ADD COLUMN reminderState TEXT NULL")
               Txn.q(txn, "ALTER TABLE condition_facts ADD COLUMN payload TEXT NULL")

               [] =
                 Tightbeam.Schema.migration_foreign_keys_in_txn(
                   txn,
                   ~w(assignments condition_facts)
                 ) -- previous_fk_violations

               Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                 @r1_shape,
                 System.system_time(:millisecond),
                 @o2_shape
               ])

               if Txn.changes(txn) != 1, do: raise(ShapeError, message: "R1 stamp race")
               :ok

             rows ->
               raise ShapeError, message: "incompatible R1 predecessor: #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  # Historical bootstrap creates the exact R1 predecessor even for a fresh DB.
  # It never infers a partial migration from column presence.
  defp bootstrap_module(db, module, false)
       when module in [Tightbeam.Org, Tightbeam.Escalation, Tightbeam.Artifacts],
       do: module.ensure_r1_schema(db)

  # Current-only clear-attempt storage must not precede a later migration
  # refusal. Keep Ledger's historical objects available to the bootstrap pass;
  # the final schema pass installs the clear-attempt table after migrations.
  defp bootstrap_module(db, Tightbeam.Ledger, _current?),
    do: Tightbeam.Ledger.ensure_historical_schema(db)

  # Health redelivery is installed only after all exact predecessor migrations
  # succeed. Existing wake storage still bootstraps before those migrations.
  defp bootstrap_module(db, Tightbeam.Wakes, _current?),
    do: Tightbeam.Wakes.ensure_historical_schema(db)

  # Harklight storage is additive and has no historical predecessor. A refused
  # migration must leave the predecessor schema untouched.
  defp bootstrap_module(_db, Tightbeam.HarklightWakes, _current?), do: :ok

  # Switch-context storage has no historical predecessor. Install it in the
  # later schema pass so a refused R1 stamp leaves the old schema untouched.
  defp bootstrap_module(_db, Tightbeam.HarnessSwitchContext, _current?), do: :ok

  defp bootstrap_module(_db, Tightbeam.HarnessHealth.CompactionObservation, _current?),
    do: :ok

  # Runtime-change storage (0.1.16) has no historical predecessor either; a
  # refused R1 stamp must leave the old schema untouched.
  defp bootstrap_module(_db, Tightbeam.RuntimeChanges, _current?), do: :ok

  defp bootstrap_module(_db, Tightbeam.NoticeBatcher, _current?), do: :ok

  defp bootstrap_module(db, Tightbeam.Toplines, _current?),
    do: Tightbeam.Toplines.ensure_historical_schema(db)

  # The correction table is additive current-build storage. Keep its DDL out
  # of the bootstrap pass so a refused migration preserves the exact
  # predecessor snapshot; the final schema pass installs it after migrations.
  defp bootstrap_module(_db, Tightbeam.AssignmentCommitRefCorrections, _current?), do: :ok

  # Delivery responsibility is additive current-build storage. Do not write it
  # until every exact predecessor migration has succeeded.
  defp bootstrap_module(_db, Tightbeam.DeliveryResponsibilities, _current?), do: :ok

  # Attachment delivery outcomes are additive current-build storage. Delay
  # their DDL until the exact predecessor migrations, including R1, succeed.
  defp bootstrap_module(_db, Tightbeam.AttachmentDelivery, _current?), do: :ok

  defp bootstrap_module(db, Tightbeam.AdminProjection, _current?),
    do: Tightbeam.AdminProjection.ensure_storage(db)

  defp bootstrap_module(db, Tightbeam.Assignments, _current?) do
    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, [[shape]]}
      when shape in [
             @cannot_proceed_shape,
             @settlement_shape,
             @terminal_credential_shape,
             @agent_reparent_shape,
             @artifact_origin_shape,
             @identity_publication_denial_diagnostic_shape,
             @notice_source_payload_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape,
             @decision_request_row_schema_shape,
             @assignment_source_replacement_shape,
             @work_item_owner_link_shape
           ] ->
        Tightbeam.Assignments.ensure_schema(db)

      {:ok, [[_predecessor]]} ->
        Tightbeam.Assignments.ensure_pre_cannot_proceed_schema(db)
    end
  end

  defp bootstrap_module(db, Tightbeam.HarnessProcess, _current?),
    do: Tightbeam.HarnessProcess.ensure_historical_schema(db)

  defp bootstrap_module(db, module, _current?), do: module.ensure_schema(db)

  @doc false
  def upgrade_firehose_r1(db, opts \\ []) do
    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, [[shape]]}
      when shape in [
             @cursor_provider_shape,
             @settlement_shape,
             @terminal_credential_shape,
             @agent_reparent_shape,
             @artifact_origin_shape,
             @identity_publication_denial_diagnostic_shape,
             @notice_source_payload_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape,
             @decision_request_row_schema_shape,
             @assignment_source_replacement_shape,
             @work_item_owner_link_shape
           ] ->
        :ok

      {:ok, [[@legacy_cursor_provider_shape]]} ->
        :ok

      {:ok, [[stamp]]}
      when stamp in [
             @cannot_proceed_shape,
             @addressed_po_shape,
             @pi_shape,
             @durability_shape,
             @reparent_shape,
             @firehose_shape
           ] ->
        :ok

      {:ok, [[@r1_shape]]} ->
        :ok = DB.execute(db, "PRAGMA foreign_keys=OFF")
        :ok = DB.execute(db, "PRAGMA legacy_alter_table=ON")
        :ok = DB.execute(db, "PRAGMA ignore_check_constraints=ON")

        Tightbeam.Schema.Restoration.with_diagnostics :upgrade_firehose_r1 do
          case DB.transaction(db, fn txn ->
                 previous_fk_violations =
                   Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(decision_requests))

                 [[@r1_shape]] = Txn.q(txn, "SELECT shape FROM schema_stamp")
                 :ok = rebuild_r1_decision_carrier_in_txn(txn)

                 :ok =
                   add_r1_session_mechanical_status_in_txn(txn, System.system_time(:millisecond))

                 :ok = add_r1_decision_row_version_in_txn(txn)
                 :ok = Tightbeam.Artifacts.migrate_version_floors_in_txn(txn)
                 :ok = Tightbeam.Assignments.migrate_revocation_generations_in_txn(txn)

                 [] =
                   Tightbeam.Schema.migration_foreign_keys_in_txn(
                     txn,
                     ~w(decision_requests artifact_version_floors assignment_revocation_generations)
                   ) -- previous_fk_violations

                 maybe_interrupt_activation!(opts, :before_firehose_stamp)

                 Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                   @firehose_shape,
                   System.system_time(:millisecond),
                   @r1_shape
                 ])

                 if Txn.changes(txn) != 1,
                   do: raise(ShapeError, message: "Firehose R1 stamp race")

                 :ok
               end) do
            {:ok, :ok} -> :ok
            {:error, error} -> raise error
          end
        after
          :ok = DB.execute(db, "PRAGMA ignore_check_constraints=OFF")
          :ok = DB.execute(db, "PRAGMA legacy_alter_table=OFF")
          :ok = DB.execute(db, "PRAGMA foreign_keys=ON")
        end

      rows ->
        raise ShapeError, message: "incompatible Firehose R1 predecessor: #{inspect(rows)}"
    end
  end

  @doc false
  # Historical migrations retain their exact DDL. Only the reparent successor
  # resolves current lineage in the holder-continuation admission trigger.
  defp reparent_liveness_enforcement_objects do
    parent_resolver = &Tightbeam.Org.current_parent_reparent_sql/1
    parent_liveness_enforcement_objects(parent_resolver)
  end

  defp retirement_parent_move_liveness_enforcement_objects do
    parent_resolver = &Tightbeam.Org.current_parent_sql/1
    parent_liveness_enforcement_objects(parent_resolver)
  end

  defp parent_liveness_enforcement_objects(parent_resolver) do
    Enum.map(@supervision_liveness_enforcement_objects, fn
      %{name: "supervision_liveness_sidecar_insert_coherent"} = object ->
        sessions_parent = parent_resolver.("sessions")
        ancestor_parent = parent_resolver.("ancestor")

        sql =
          object.sql
          |> String.replace(
            "SELECT sessionKey,spawnedBy FROM sessions",
            "SELECT sessionKey,#{sessions_parent} FROM sessions"
          )
          |> String.replace(
            "SELECT ancestor.sessionKey,ancestor.spawnedBy",
            "SELECT ancestor.sessionKey,#{ancestor_parent}"
          )

        %{object | sql: sql}

      object ->
        object
    end)
  end

  def upgrade_session_reparent(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[shape]]
             when shape in [
                    @cursor_provider_shape,
                    @settlement_shape,
                    @terminal_credential_shape,
                    @agent_reparent_shape,
                    @artifact_origin_shape,
                    @identity_publication_denial_diagnostic_shape,
                    @notice_source_payload_shape,
                    @launch_preparation_boot_shape,
                    @session_identity_shape,
                    @closed_assignment_reconciliation_shape,
                    @session_custody_shape,
                    @artifact_process_attribution_shape,
                    @session_custody_artifact_process_shape,
                    @attest_lifecycle_actor_shape,
                    @holder_role_shape,
                    @evidence_release_shape,
                    @decision_request_row_schema_shape,
                    @assignment_source_replacement_shape,
                    @work_item_owner_link_shape
                  ] ->
               :ok

             [[@legacy_cursor_provider_shape]] ->
               :ok

             [[@cannot_proceed_shape]] ->
               :ok

             [[@addressed_po_shape]] ->
               :ok

             [[@pi_shape]] ->
               :ok

             [[@durability_shape]] ->
               :ok

             [[@reparent_shape]] ->
               :ok

             [[@firehose_shape]] ->
               previous_fk_violations =
                 []

               :ok = Tightbeam.SessionReparent.migrate_in_txn(txn)
               :ok = Tightbeam.Idempotency.migrate_reparent_in_txn(txn)

               trigger =
                 Enum.find(reparent_liveness_enforcement_objects(), fn object ->
                   object.name == "supervision_liveness_sidecar_insert_coherent"
                 end)

               :ok = Txn.exec(txn, "DROP TRIGGER supervision_liveness_sidecar_insert_coherent")
               :ok = Txn.exec(txn, trigger.sql)

               Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                 @reparent_shape,
                 System.system_time(:millisecond),
                 @firehose_shape
               ])

               if Txn.changes(txn) != 1,
                 do: raise(ShapeError, message: "session reparent stamp race")

               [] =
                 Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(session_reparent_events)) --
                   previous_fk_violations

               :ok

             rows ->
               raise ShapeError,
                 message: "incompatible session reparent predecessor: #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  # Refuse an unexpected artifact-content schema before bootstrap modules can
  # write other objects to a predecessor database.
  defp preflight_artifact_durability(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[shape]] when shape in @artifact_durability_current_shapes ->
               validate_artifact_content_schema!(txn)

             _ ->
               ensure_artifact_content_schema_absent!(txn)
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  @doc false
  # Artifact durability successor over session-reparent-v1-019. Creates the
  # captured-content store only; every historical module DDL is left alone.
  def upgrade_artifact_durability(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[shape]] when shape in @artifact_durability_current_shapes ->
               validate_artifact_content_schema!(txn)

             [[@reparent_shape]] ->
               ensure_artifact_content_schema_absent!(txn)
               previous_fk_violations = []

               :ok = Tightbeam.ArtifactContent.schema_in_txn(txn)

               # Existing rows are left exactly as they are. A legacy `released`
               # row with no stored content is the EXTERNAL case: its bytes were
               # never taken into custody, so there is nothing for this store to
               # account for and nothing to revoke. Terminal state stays
               # `released`, origin stays intact, no custody is implied.
               Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                 @durability_shape,
                 System.system_time(:millisecond),
                 @reparent_shape
               ])

               if Txn.changes(txn) != 1,
                 do: raise(ShapeError, message: "artifact durability stamp race")

               # Scoped: the argument-less form walks the WHOLE database, a real stall
               # inside this transaction on a live 15G state.db for no added coverage.
               [] =
                 Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(artifact_contents)) --
                   previous_fk_violations

               :ok

             rows ->
               raise ShapeError,
                 message: "incompatible artifact durability predecessor: #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  defp ensure_artifact_content_schema_absent!(txn) do
    object_names = Enum.map_join(@artifact_durability_objects, ",", &"'#{&1}'")

    existing =
      Txn.q(
        txn,
        "SELECT name FROM sqlite_master WHERE name IN (#{object_names}) ORDER BY name"
      )

    if existing != [],
      do:
        raise(ShapeError,
          message: "incompatible artifact durability objects: #{inspect(existing)}"
        )

    :ok
  end

  defp validate_artifact_content_schema!(txn) do
    Enum.each(Tightbeam.ArtifactContent.schema_objects(), fn {type, name, expected} ->
      # SQLite removes IF NOT EXISTS and the statement terminator when storing
      # DDL. Preserve every other byte, including quoted trigger predicates and
      # error text: a stamped store must not silently repair a changed contract.
      expected =
        expected
        |> String.replace(
          "CREATE #{String.upcase(type)} IF NOT EXISTS ",
          "CREATE #{String.upcase(type)} ",
          global: false
        )
        |> String.trim()
        |> String.trim_trailing(";")

      case Txn.q(txn, "SELECT type, sql FROM sqlite_master WHERE name=?1", [name]) do
        [[^type, ^expected]] -> :ok
        _ -> raise ShapeError, message: "incompatible artifact durability object: #{name}"
      end
    end)

    :ok
  end

  defp upgrade_o2(db) do
    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, [[shape]]}
      when shape in [
             @cursor_provider_shape,
             @settlement_shape,
             @terminal_credential_shape,
             @agent_reparent_shape,
             @artifact_origin_shape,
             @identity_publication_denial_diagnostic_shape,
             @notice_source_payload_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape,
             @decision_request_row_schema_shape,
             @assignment_source_replacement_shape,
             @work_item_owner_link_shape
           ] ->
        :ok

      {:ok, [[@legacy_cursor_provider_shape]]} ->
        :ok

      {:ok, [[@cannot_proceed_shape]]} ->
        :ok

      {:ok, [[@addressed_po_shape]]} ->
        :ok

      {:ok, [[@pi_shape]]} ->
        :ok

      {:ok, [[stamp]]}
      when stamp in [
             @durability_shape,
             @reparent_shape,
             @firehose_shape,
             @r1_shape,
             @o2_shape,
             @o2_pre_liveness_shape
           ] ->
        :ok

      {:ok, [[predecessor]]} when predecessor in [@shape, @pre_liveness_shape] ->
        :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

        Tightbeam.Schema.Restoration.with_diagnostics :upgrade_o2 do
          case DB.transaction(db, fn txn ->
                 previous_fk_violations =
                   Tightbeam.Schema.migration_foreign_keys_in_txn(
                     txn,
                     if(predecessor == @shape, do: ~w(wake_cancellations), else: [])
                   )

                 [[^predecessor]] = Txn.q(txn, "SELECT shape FROM schema_stamp")
                 # Bootstrap the exact legacy episode shape before any O2 module DDL.
                 # Existing stamped databases keep their table; no column sniffing.
                 :ok =
                   Txn.exec(txn, """
                   CREATE TABLE IF NOT EXISTS rail_remedy_episodes (
                     statute TEXT NOT NULL,
                     subject TEXT NOT NULL,
                     status TEXT NOT NULL CHECK (status IN ('claimed','dispatched','live','closed')),
                     producerKey TEXT,
                     occurrence INTEGER NOT NULL,
                     rewakeCount INTEGER NOT NULL,
                     claimToken TEXT NOT NULL,
                     openedAt INTEGER NOT NULL,
                     closedAt INTEGER,
                     PRIMARY KEY (statute, subject)
                   )
                   """)

                 Txn.q(txn, "ALTER TABLE rail_remedy_episodes ADD COLUMN noticeState TEXT NULL")

                 if predecessor == @shape do
                   for name <-
                         ~w(wakes_typed_cancellation_required wake_cancellations_pending_insert) do
                     :ok = Txn.exec(txn, "DROP TRIGGER #{name}")
                   end

                   :ok =
                     Txn.exec(
                       txn,
                       "ALTER TABLE wake_cancellations RENAME TO wake_cancellations_o2_previous"
                     )

                   table = Enum.find(@o2_liveness_objects, &(&1.name == "wake_cancellations"))
                   :ok = Txn.exec(txn, table.sql)

                   columns =
                     "wakeId,wakeState,canceledAt,requesterKind,requesterId,reasonKind," <>
                       "causalSourceKind,causalSourceId,outcomeKind,replacementWakeId," <>
                       "dispositionKind,dispositionId,primaryWorkKind,primaryWorkId,workImpactKind," <>
                       "livenessTriggerKind,livenessTriggerId,actionNeeded"

                   :ok =
                     Txn.exec(
                       txn,
                       "INSERT INTO wake_cancellations (#{columns}) SELECT #{columns} FROM wake_cancellations_o2_previous"
                     )

                   :ok = Txn.exec(txn, "DROP TABLE wake_cancellations_o2_previous")

                   for name <-
                         ~w(wake_cancellations_pending_insert wakes_typed_cancellation_required) do
                     object = Enum.find(@supervision_liveness_objects, &(&1.name == name))
                     :ok = Txn.exec(txn, object.sql)
                   end
                 end

                 successor = if predecessor == @shape, do: @o2_shape, else: @o2_pre_liveness_shape

                 Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
                   successor,
                   System.system_time(:millisecond),
                   predecessor
                 ])

                 if Txn.changes(txn) != 1, do: raise(ShapeError, message: "O2 stamp race")

                 [] =
                   Tightbeam.Schema.migration_foreign_keys_in_txn(
                     txn,
                     if(predecessor == @shape, do: ~w(wake_cancellations), else: [])
                   ) -- previous_fk_violations

                 :ok
               end) do
            {:ok, :ok} -> :ok
            {:error, error} -> raise error
          end
        after
          :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
        end

      other ->
        raise ShapeError, message: "incompatible O2 predecessor: #{inspect(other)}"
    end
  end

  defp upgrade_wait_admission_v1(db, predecessor) do
    activated = predecessor == @admission_previous_shape
    successor = if activated, do: @shape, else: @pre_liveness_shape

    case DB.transaction(db, fn txn ->
           [[^predecessor]] = Txn.q(txn, "SELECT shape FROM schema_stamp")

           if activated do
             trigger =
               Enum.find(
                 @supervision_liveness_enforcement_objects,
                 &(&1.name == "supervision_liveness_sidecar_insert_coherent")
               )

             :ok = Txn.exec(txn, "DROP TRIGGER supervision_liveness_sidecar_insert_coherent")
             :ok = Txn.exec(txn, trigger.sql)
           end

           Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
             successor,
             System.system_time(:millisecond),
             predecessor
           ])

           if Txn.changes(txn) != 1, do: raise(ShapeError, message: "admission stamp race")
           :ok
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  defp upgrade_identity_render_stamp_v1(
         db,
         predecessor \\ @identity_render_stamp_previous_shape
       ) do
    successor =
      if predecessor == @notice_batching_pre_liveness_shape,
        do: @pre_liveness_identity_shape,
        else: @liveness_progress_receipts_previous_shape

    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[^predecessor]] ->
               :ok

             rows ->
               raise ShapeError,
                 message:
                   "incompatible_identity_render_stamp_v1: predecessor stamp #{inspect(rows)}"
           end

           Txn.q(txn, "ALTER TABLE sessions ADD COLUMN identityRenderContract TEXT")
           Txn.q(txn, "ALTER TABLE sessions ADD COLUMN identityGuidanceDigest TEXT")

           Txn.q(txn, "UPDATE schema_stamp SET shape = ?1, stampedAt = ?2 WHERE shape = ?3", [
             successor,
             System.system_time(:millisecond),
             predecessor
           ])

           if Txn.changes(txn) != 1,
             do: raise(ShapeError, message: "incompatible_identity_render_stamp_v1: stamp race")

           :ok
         end) do
      {:ok, :ok} -> check_shape(db)
      {:error, error} -> raise error
    end
  end

  defp upgrade_liveness_progress_receipts_v1(
         db,
         predecessor \\ @liveness_progress_receipts_previous_shape
       ) do
    migration_time = System.system_time(:millisecond)
    activated = predecessor == @liveness_progress_receipts_previous_shape

    successor =
      if activated, do: @row_driven_waits_previous_shape, else: @pre_liveness_rules_shape

    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

    Tightbeam.Schema.Restoration.with_diagnostics :upgrade_liveness_progress_receipts_v1 do
      case DB.transaction(db, fn txn ->
             previous_fk_violations =
               Tightbeam.Schema.migration_foreign_keys_in_txn(
                 txn,
                 if(activated, do: ~w(supervision_liveness_receipts), else: [])
               )

             case Txn.q(txn, "SELECT shape FROM schema_stamp") do
               [[^predecessor]] ->
                 :ok

               rows ->
                 raise ShapeError,
                   message:
                     "incompatible_liveness_progress_receipts_v1: predecessor stamp #{inspect(rows)}"
             end

             # The predecessor stamp carries activation state; physical tables
             # must never choose which constrained-table migration runs.
             if activated do
               :ok =
                 Txn.exec(txn, "DROP INDEX IF EXISTS supervision_liveness_receipts_assignment")

               :ok =
                 Txn.exec(
                   txn,
                   "ALTER TABLE supervision_liveness_receipts RENAME TO supervision_liveness_receipts_identity_root_v1"
                 )

               table =
                 Enum.find(
                   @supervision_liveness_enforcement_objects,
                   &(&1.name == "supervision_liveness_receipts")
                 )

               :ok = Txn.exec(txn, table.sql)

               :ok =
                 Txn.exec(
                   txn,
                   """
                   INSERT INTO supervision_liveness_receipts
                     (receiptId,assignmentId,sourceKind,sourceId,sourceAt,acceptedAt,generation,expiresAt)
                   SELECT receiptId,assignmentId,sourceKind,sourceId,sourceAt,acceptedAt,generation,expiresAt
                   FROM supervision_liveness_receipts_identity_root_v1
                   ORDER BY receiptId
                   """
                 )

               :ok = Txn.exec(txn, "DROP TABLE supervision_liveness_receipts_identity_root_v1")

               index =
                 Enum.find(
                   @supervision_liveness_enforcement_objects,
                   &(&1.name == "supervision_liveness_receipts_assignment")
                 )

               :ok = Txn.exec(txn, index.sql)
             end

             Txn.q(txn, "UPDATE schema_stamp SET shape=?2, stampedAt=?3 WHERE shape=?1", [
               predecessor,
               successor,
               migration_time
             ])

             if Txn.changes(txn) != 1,
               do:
                 raise(ShapeError,
                   message: "incompatible_liveness_progress_receipts_v1: stamp race"
                 )

             add_row_driven_rule_columns_in_txn(txn)

             case Tightbeam.Schema.migration_foreign_keys_in_txn(
                    txn,
                    if(activated, do: ~w(supervision_liveness_receipts), else: [])
                  ) -- previous_fk_violations do
               [] ->
                 :ok

               rows ->
                 raise ShapeError,
                   message:
                     "incompatible_liveness_progress_receipts_v1: foreign key check #{inspect(rows)}"
             end
           end) do
        {:ok, :ok} ->
          check_shape(db)

        {:error, %ShapeError{} = error} ->
          raise error

        {:error, error} ->
          raise ShapeError,
            message:
              "incompatible_liveness_progress_receipts_v1: upgrade failed: #{Exception.message(error)}"
      end
    after
      :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
    end
  end

  defp upgrade_row_driven_rules_v1(db) do
    case DB.transaction(db, fn txn ->
           previous_fk_violations =
             Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wakes))

           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[@row_driven_rules_previous_shape]] ->
               :ok

             rows ->
               raise ShapeError,
                 message: "incompatible_row_driven_rules_v1: predecessor stamp #{inspect(rows)}"
           end

           add_row_driven_rule_columns_in_txn(txn)

           Txn.q(txn, "UPDATE schema_stamp SET shape=?2, stampedAt=?3 WHERE shape=?1", [
             @row_driven_rules_previous_shape,
             @row_driven_waits_previous_shape,
             System.system_time(:millisecond)
           ])

           if Txn.changes(txn) != 1,
             do: raise(ShapeError, message: "incompatible_row_driven_rules_v1: stamp race")

           case Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wakes)) --
                  previous_fk_violations do
             [] ->
               :ok

             rows ->
               raise ShapeError,
                 message: "incompatible_row_driven_rules_v1: foreign key check #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} -> upgrade_row_driven_waits_v1(db)
      {:error, error} -> raise error
    end
  end

  defp upgrade_row_driven_waits_v1(db, predecessor \\ @row_driven_waits_previous_shape) do
    successor =
      if predecessor == @pre_liveness_rules_shape,
        do: @coverage_pre_liveness_previous_shape,
        else: @row_driven_coverage_previous_shape

    case DB.transaction(db, fn txn ->
           previous_fk_violations =
             Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wakes))

           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[^predecessor]] ->
               :ok

             rows ->
               raise ShapeError,
                 message: "incompatible_row_driven_waits_v1: predecessor stamp #{inspect(rows)}"
           end

           add_row_driven_wait_columns_in_txn(txn)
           migrate_condition_fact_owners_in_txn(txn)

           if predecessor == @row_driven_waits_previous_shape do
             trigger =
               Enum.find(
                 @supervision_liveness_enforcement_objects,
                 &(&1.name == "supervision_liveness_sidecar_insert_coherent")
               )

             :ok = Txn.exec(txn, trigger.sql)
           end

           Txn.q(txn, "UPDATE schema_stamp SET shape=?2, stampedAt=?3 WHERE shape=?1", [
             predecessor,
             successor,
             System.system_time(:millisecond)
           ])

           if Txn.changes(txn) != 1,
             do: raise(ShapeError, message: "incompatible_row_driven_waits_v1: stamp race")

           case Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wakes)) --
                  previous_fk_violations do
             [] ->
               :ok

             rows ->
               raise ShapeError,
                 message: "incompatible_row_driven_waits_v1: foreign key check #{inspect(rows)}"
           end
         end) do
      {:ok, :ok} -> check_shape(db)
      {:error, error} -> raise error
    end
  end

  defp upgrade_row_driven_coverage_v1(db, predecessor) do
    activated = predecessor == @row_driven_coverage_previous_shape
    successor = if activated, do: @shape, else: @pre_liveness_shape
    # The exact predecessor stamp selects this rebuild; no stored-DDL inference.
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

    Tightbeam.Schema.Restoration.with_diagnostics :upgrade_row_driven_coverage_v1 do
      case DB.transaction(db, fn txn ->
             previous_fk_violations =
               Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wakes))

             [[^predecessor]] = Txn.q(txn, "SELECT shape FROM schema_stamp")

             Txn.q(
               txn,
               "ALTER TABLE effort_checkin_generations ADD COLUMN reliefStartedAt INTEGER"
             )

             Txn.q(
               txn,
               "ALTER TABLE effort_checkin_generations ADD COLUMN reliefExcludedMs INTEGER NOT NULL DEFAULT 0"
             )

             :ok =
               Txn.exec(
                 txn,
                 "ALTER TABLE supervision_watermarks RENAME TO supervision_watermarks_gc_previous"
               )

             :ok = Txn.exec(txn, Tightbeam.Supervision.watermarks_ddl())

             Txn.q(txn, """
             INSERT INTO supervision_watermarks
               (sessionKey,assignmentId,lastEvaluatedTerminal,pendingBranch,pendingAssignment,pendingK,pendingN)
             SELECT sessionKey,COALESCE(pendingAssignment,''),lastEvaluatedTerminal,pendingBranch,pendingAssignment,pendingK,pendingN
             FROM supervision_watermarks_gc_previous
             """)

             :ok = Txn.exec(txn, "DROP TABLE supervision_watermarks_gc_previous")

             if activated do
               object =
                 Enum.find(
                   @supervision_liveness_objects,
                   &(&1.name == "supervision_liveness_sidecar")
                 )

               Enum.each(@supervision_liveness_enforcement_objects, fn trigger ->
                 :ok = Txn.exec(txn, "DROP TRIGGER IF EXISTS #{trigger.name}")
               end)

               :ok =
                 Txn.exec(
                   txn,
                   "ALTER TABLE supervision_liveness_sidecar RENAME TO supervision_liveness_sidecar_gc_previous"
                 )

               :ok = Txn.exec(txn, object.sql)

               Txn.q(
                 txn,
                 "INSERT INTO supervision_liveness_sidecar SELECT * FROM supervision_liveness_sidecar_gc_previous"
               )

               :ok = Txn.exec(txn, "DROP TABLE supervision_liveness_sidecar_gc_previous")

               for name <-
                     ~w(supervision_liveness_assignment supervision_liveness_pending_controller supervision_liveness_retirement_dedupe supervision_liveness_retirement_immutable_update supervision_liveness_retirement_immutable_delete) do
                 index = Enum.find(@supervision_liveness_objects, &(&1.name == name))
                 :ok = Txn.exec(txn, index.sql)
               end

               # O2 activation and the remaining bootstrap pass still follow
               # this predecessor migration. Keep batch-table references out
               # of its triggers until NoticeBatcher has created those tables;
               # the exact current guards are installed by the later guarded
               # trigger migration in ensure_all/1.
               previous_batch_delivery_triggers =
                 Map.new(@supervision_batch_delivery_previous_triggers)

               Enum.each(@supervision_liveness_enforcement_objects, fn trigger ->
                 sql = Map.get(previous_batch_delivery_triggers, trigger.name, trigger.sql)
                 :ok = Txn.exec(txn, sql)
               end)
             end

             Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
               successor,
               System.system_time(:millisecond),
               predecessor
             ])

             if Txn.changes(txn) != 1, do: raise(ShapeError, message: "coverage stamp race")

             [] =
               Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(wakes)) --
                 previous_fk_violations

             :ok
           end) do
        {:ok, :ok} -> :ok
        {:error, error} -> raise error
      end
    after
      :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
    end
  end

  defp add_row_driven_wait_columns_in_txn(txn) do
    for sql <- [
          "ALTER TABLE condition_facts ADD COLUMN ownerUserId TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN ownerUserId TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN obligationRef TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN waitMode TEXT NULL CHECK (waitMode IN ('dependency','after-turn'))",
          "ALTER TABLE wakes ADD COLUMN predicate TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN resolverKind TEXT NULL CHECK (resolverKind IN ('assignment','decision_request'))",
          "ALTER TABLE wakes ADD COLUMN resolverId TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN resolverHolder TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN resolverAddressee TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN necessity TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN verificationAssignmentId TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN verificationHolderKey TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN selectedPolicyName TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN verificationState TEXT NULL CHECK (verificationState IN ('provisional','confirmed','challenged'))",
          "ALTER TABLE wakes ADD COLUMN verificationAttestId TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN verificationNoticeWakeId TEXT NULL REFERENCES wakes(wakeId)",
          "ALTER TABLE wakes ADD COLUMN originatingTurnSeq INTEGER NULL",
          "ALTER TABLE wakes ADD COLUMN recognitionAt INTEGER NULL",
          "ALTER TABLE wakes ADD COLUMN recognitionPath TEXT NULL CHECK (recognitionPath IN ('success','reconsideration','fallback','after-turn'))",
          "ALTER TABLE wakes ADD COLUMN recognitionReason TEXT NULL CHECK (recognitionReason IN ('resolver-terminal','verification-challenged','verification-terminal'))",
          "ALTER TABLE wakes ADD COLUMN recognitionEvidence TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN recognitionDisposition TEXT NULL",
          "ALTER TABLE wakes ADD COLUMN recognitionTransition TEXT NULL",
          "ALTER TABLE attests ADD COLUMN waitId TEXT NULL REFERENCES wakes(wakeId)",
          "CREATE INDEX condition_facts_owner_match ON condition_facts(ownerUserId,kind,scope,id)",
          "CREATE INDEX wakes_wait_recognition ON wakes(state,waitMode,ownerUserId,recognitionAt,dueAt)"
        ] do
      Txn.q(txn, sql)
    end

    :ok
  end

  defp migrate_condition_fact_owners_in_txn(txn) do
    :ok =
      Txn.exec(txn, """
      CREATE TEMP TABLE condition_fact_owner_candidates (
        factId INTEGER NOT NULL,
        ownerUserId TEXT NOT NULL,
        source TEXT NOT NULL,
        UNIQUE(factId, ownerUserId, source)
      );
      """)

    for sql <- [
          """
          INSERT OR IGNORE INTO condition_fact_owner_candidates(factId,ownerUserId,source)
          SELECT f.id, u.userId, 'user-origin'
          FROM condition_facts f JOIN users u ON f.origin='user:' || u.userId
          """,
          """
          INSERT OR IGNORE INTO condition_fact_owner_candidates(factId,ownerUserId,source)
          SELECT f.id, s.ownerUserId, 'session-origin'
          FROM condition_facts f JOIN sessions s ON f.origin='session:' || s.sessionKey
          """,
          """
          INSERT OR IGNORE INTO condition_fact_owner_candidates(factId,ownerUserId,source)
          SELECT f.id, d.ownerUserId, 'decision-request'
          FROM condition_facts f
          JOIN decision_requests d ON d.rulingFactId=f.id
          JOIN users u ON u.userId=d.ownerUserId
          """,
          """
          INSERT OR IGNORE INTO condition_fact_owner_candidates(factId,ownerUserId,source)
          SELECT f.id, d.ownerUserId, 'late-ruling-marker'
          FROM condition_facts f
          JOIN decision_requests d ON d.id=f.scope
          JOIN users u ON u.userId=d.ownerUserId
          WHERE f.origin='process:tightbeam' AND f.kind='operator-ruling-late-routed'
            AND d.kind='operator' AND d.status='ruled'
          """,
          """
          INSERT OR IGNORE INTO condition_fact_owner_candidates(factId,ownerUserId,source)
          SELECT f.id, s.ownerUserId, 'successor-marker'
          FROM condition_facts f
          JOIN assignments a ON a.id=f.scope
          JOIN sessions s ON s.sessionKey=a.holderKey
          JOIN users u ON u.userId=s.ownerUserId
          WHERE f.origin='process:tightbeam' AND f.kind='assignment-successor-created'
          """
        ],
        do: Txn.q(txn, sql)

    Txn.q(
      txn,
      """
      UPDATE condition_facts
      SET ownerUserId=(
        SELECT MIN(c.ownerUserId) FROM condition_fact_owner_candidates c
        WHERE c.factId=condition_facts.id
      )
      WHERE 1=(
        SELECT COUNT(DISTINCT c.ownerUserId) FROM condition_fact_owner_candidates c
        WHERE c.factId=condition_facts.id
      )
      """
    )

    Txn.q(txn, "SELECT id FROM condition_facts WHERE ownerUserId IS NULL ORDER BY id")
    |> Enum.each(fn [fact_id] ->
      Tightbeam.EventLog.lifecycle_in_txn(
        txn,
        "condition_fact_owner_unattributed",
        to_string(fact_id),
        "migration refused owner attribution: no unique recorded session/user or owning-row provenance"
      )
    end)

    :ok = Txn.exec(txn, "DROP TABLE condition_fact_owner_candidates")
    :ok
  end

  defp add_row_driven_rule_columns_in_txn(txn) do
    Txn.q(
      txn,
      "ALTER TABLE artifacts ADD COLUMN producedByAssignmentId TEXT NULL REFERENCES assignments(id)"
    )

    Txn.q(
      txn,
      "ALTER TABLE attests ADD COLUMN artifactId TEXT NULL REFERENCES artifacts(artifactId)"
    )

    Txn.q(txn, "ALTER TABLE attests ADD COLUMN contentSha256 TEXT NULL")
    Txn.q(txn, "CREATE INDEX artifacts_producer ON artifacts(producedByAssignmentId)")
    :ok
  end

  defp migrate_operator_decision_v1(db) do
    # The reviewed predecessor census explicitly admits historically impossible
    # operator rows. SQLite revalidates table CHECK constraints while adding a
    # column, so suspend CHECK enforcement for this one exclusive activation
    # transaction. The owner-local migration call keeps the prelude, migration,
    # and restoration in one serialized operation; it has no ordinary client
    # deadline, while SQLite's busy_timeout still bounds lock waits.
    case DB.migration_transaction(
           db,
           :operator_decision_v1,
           ["PRAGMA ignore_check_constraints = ON"],
           ["PRAGMA ignore_check_constraints = OFF"],
           fn txn ->
             Logger.info("database migration operator_decision_v1: DDL begin")

             :ok =
               Txn.exec(
                 txn,
                 """
                 ALTER TABLE decision_requests ADD COLUMN ruledViaPrincipal TEXT;
                 ALTER TABLE decision_requests ADD COLUMN ruledViaSessionState TEXT
                   CHECK (ruledViaSessionState IS NULL OR ruledViaSessionState IN ('known','none'));
                 """
               )

             Logger.info("database migration operator_decision_v1: terminal census begin")

             :ok =
               Tightbeam.Escalation.ensure_terminal_parity_in_txn(
                 txn,
                 System.system_time(:millisecond)
               )

             Logger.info("database migration operator_decision_v1: stamp begin")

             Txn.q(
               txn,
               "UPDATE schema_stamp SET shape = ?1, stampedAt = ?2 WHERE shape = ?3",
               [
                 @terminal_decision_liveness_shape,
                 System.system_time(:millisecond),
                 @operator_decision_shape
               ]
             )

             if Txn.changes(txn) != 1 do
               raise ShapeError,
                 message:
                   "migration #{@operator_decision_shape} -> #{@terminal_decision_liveness_shape} lost its exact stamp transition"
             end

             :ok
           end
         ) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "migration #{@operator_decision_shape} -> #{@terminal_decision_liveness_shape} failed: #{Exception.message(error)}"
    end
  end

  defp migrate_model_identity_v1(db) do
    # SQLite checks child rows during DROP TABLE even when constraints are
    # deferred. The DB owner is the only connection and serializes this whole
    # call, so suspend enforcement around the transaction, verify every FK
    # before commit, and restore enforcement even when the transaction raises.
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

    Tightbeam.Schema.Restoration.with_diagnostics :migrate_model_identity_v1 do
      case DB.transaction(db, &migrate_model_identity_v1_in_txn/1) do
        {:ok, :ok} ->
          :ok

        {:error, %ShapeError{} = error} ->
          raise error

        {:error, error} ->
          raise ShapeError,
            message:
              "migration #{@model_identity_shape} -> #{@terminal_decision_liveness_shape} failed and was rolled back: #{Exception.message(error)}"
      end
    after
      :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
    end
  end

  defp migrate_model_identity_v1_in_txn(%Txn{} = txn) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(decision_requests wakes messages))

    # Read every commissioned population before any DDL. A missing table is an
    # incompatible instance of the stamped predecessor and fails the transaction;
    # the values are preservation checks, never inputs used to infer a shape.
    [[decision_request_count]] = Txn.q(txn, "SELECT COUNT(*) FROM decision_requests")
    [[wake_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wakes")
    [[message_count]] = Txn.q(txn, "SELECT COUNT(*) FROM messages")

    :ok =
      Txn.exec(txn, "ALTER TABLE decision_requests RENAME TO decision_requests_model_identity_v1")

    :ok =
      Txn.exec(
        txn,
        """
        DROP INDEX decision_requests_owner;
        DROP INDEX decision_requests_key;
        DROP INDEX decision_requests_one_open;
        DROP INDEX decision_requests_effort_generation;
        #{@operator_decision_requests_ddl}
        """
      )

    Txn.q(
      txn,
      """
      INSERT INTO decision_requests_new (
        id, kind, raiserId, raiserSessionKey, ownerUserId, assignmentId,
        expecterSessionKey, expecterUserId, lineageRung, effortGeneration,
        deadlineWakeId, raisedAt, deadlineAt, statuteName, actionKey, question,
        options, context, status, decision, rationale, ruledBy,
        ruledViaSessionKey, ruledAt, rulingFactId, consumedAt, parkWakeId,
        withdrawnBy, withdrawnReason, withdrawnAt
      )
      SELECT
        id, kind, raiserId, raiserSessionKey, ownerUserId, assignmentId,
        expecterSessionKey, expecterUserId, lineageRung, effortGeneration,
        deadlineWakeId, raisedAt, deadlineAt, statuteName, actionKey, question,
        options, context, status, decision, rationale, ruledBy,
        NULL, ruledAt, rulingFactId, consumedAt, parkWakeId,
        withdrawnBy, withdrawnReason, withdrawnAt
      FROM decision_requests_model_identity_v1
      """
    )

    if Txn.changes(txn) != decision_request_count do
      raise ShapeError,
        message:
          "migration #{@model_identity_shape} -> #{@terminal_decision_liveness_shape} copied #{Txn.changes(txn)} of #{decision_request_count} decision requests"
    end

    [[^decision_request_count]] = Txn.q(txn, "SELECT COUNT(*) FROM decision_requests_new")
    [[^wake_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wakes")

    :ok = Txn.exec(txn, @operator_messages_ddl)

    Txn.q(
      txn,
      """
      INSERT INTO messages_new (
        seq, id, sessionKey, role, content, timestamp, sender, deviceId,
        clientMessageId, replyToMessageId, replyToClientMessageId,
        llmVisibleMessageId, attachments, attentionTier,
        messageType, markerKind, markerFrom, markerTo
      )
      SELECT
        seq, id, sessionKey, role, content, timestamp, sender, deviceId,
        clientMessageId, replyToMessageId, replyToClientMessageId,
        llmVisibleMessageId, attachments, attentionTier,
        NULL, NULL, NULL, NULL
      FROM messages
      """
    )

    if Txn.changes(txn) != message_count do
      raise ShapeError,
        message:
          "migration #{@model_identity_shape} -> #{@terminal_decision_liveness_shape} copied #{Txn.changes(txn)} of #{message_count} messages"
    end

    [[^message_count]] = Txn.q(txn, "SELECT COUNT(*) FROM messages_new")

    :ok =
      Txn.exec(
        txn,
        """
        DROP TABLE decision_requests_model_identity_v1;
        ALTER TABLE decision_requests_new RENAME TO decision_requests;
        #{@operator_decision_requests_indexes_ddl}
        DROP INDEX messages_session;
        DROP INDEX messages_client_dedupe;
        DROP TABLE messages;
        ALTER TABLE messages_new RENAME TO messages;
        #{@operator_messages_indexes_ddl}
        """
      )

    case Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(decision_requests wakes messages)) --
           previous_fk_violations do
      [] ->
        :ok

      rows ->
        raise ShapeError,
          message:
            "migration #{@model_identity_shape} -> #{@terminal_decision_liveness_shape} left invalid foreign keys: #{inspect(rows)}"
    end

    Txn.q(
      txn,
      "UPDATE schema_stamp SET shape = ?1, stampedAt = ?2 WHERE shape = ?3",
      [
        @terminal_decision_liveness_shape,
        System.system_time(:millisecond),
        @model_identity_shape
      ]
    )

    if Txn.changes(txn) != 1 do
      raise ShapeError,
        message:
          "migration #{@model_identity_shape} -> #{@terminal_decision_liveness_shape} lost its exact stamp transition"
    end

    :ok
  end

  defp migrate_notice_batching_v1_019(db, predecessor, liveness?) do
    # The database owner serializes this call. Disable enforcement only around
    # the exact table replacement, then prove every foreign key before commit.
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

    Tightbeam.Schema.Restoration.with_diagnostics :migrate_notice_batching_v1_019 do
      case DB.transaction(db, &migrate_notice_batching_v1_019_in_txn(&1, predecessor, liveness?)) do
        {:ok, :ok} ->
          :ok

        {:error, %ShapeError{} = error} ->
          raise error

        {:error, error} ->
          raise ShapeError,
            message:
              "migration #{predecessor} failed and was rolled back: #{Exception.message(error)}"
      end
    after
      :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
    end
  end

  defp migrate_notice_batching_v1_019_in_txn(%Txn{} = txn, predecessor, liveness?) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(
        txn,
        if(liveness?, do: ~w(wakes wake_cancellations), else: ~w(wakes))
      )

    [[wake_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wakes")

    cancellation_object =
      Enum.find(@supervision_liveness_objects, &(&1.name == "wake_cancellations"))

    cancellation_count =
      if liveness? do
        [[count]] = Txn.q(txn, "SELECT COUNT(*) FROM wake_cancellations")
        count
      end

    next_shape =
      if liveness?,
        do: @effort_request_exit_previous_shape,
        else: @notice_batching_pre_liveness_shape

    :ok = Txn.exec(txn, @notice_batching_wakes_ddl)

    Txn.q(
      txn,
      """
      INSERT INTO wakes_notice_batching_v1 (
        wakeId, sessionKey, targetRole, origin, prompt, consumer, dueAt, state,
        createdAt, firedAt, reresolve, reresolveSeed, reresolveRung,
        conditionKind, conditionScope, conditionAfterId, firedBy,
        creatorSessionKey, rumination, work_item_id, assignmentId, canceledAt,
        targetGate, class, classElection, deliveryRule, digest, summon
      )
      SELECT
        wakeId, sessionKey, targetRole, origin, prompt, consumer, dueAt, state,
        createdAt, firedAt, reresolve, reresolveSeed, reresolveRung,
        conditionKind, conditionScope, conditionAfterId, firedBy,
        creatorSessionKey, rumination, work_item_id, assignmentId, canceledAt,
        targetGate, NULL, NULL, NULL, 0, 0
      FROM wakes
      """
    )

    if Txn.changes(txn) != wake_count do
      raise ShapeError,
        message:
          "migration #{@terminal_decision_shape} -> #{@notice_batching_pre_liveness_shape} copied #{Txn.changes(txn)} of #{wake_count} wakes"
    end

    [[^wake_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wakes_notice_batching_v1")

    case Txn.q(
           txn,
           """
           SELECT wakeId FROM wakes_notice_batching_v1
           WHERE class IS NOT NULL OR classElection IS NOT NULL OR deliveryRule IS NOT NULL
              OR digest != 0 OR summon != 0
           LIMIT 1
           """
         ) do
      [] ->
        :ok

      rows ->
        raise ShapeError,
          message:
            "migration #{@terminal_decision_shape} -> #{@notice_batching_pre_liveness_shape} classified legacy wakes: #{inspect(rows)}"
    end

    wake_bound_objects =
      (@supervision_liveness_objects ++ @supervision_liveness_enforcement_objects)
      |> Enum.filter(fn object ->
        object.type in ["index", "trigger"] and String.contains?(object.sql, "wakes")
      end)
      |> Enum.filter(&owned_object_present?(txn, &1))

    Enum.each(wake_bound_objects, fn object ->
      :ok = Txn.exec(txn, "DROP #{String.upcase(object.type)} IF EXISTS #{object.name}")
    end)

    :ok =
      Txn.exec(
        txn,
        """
        DROP INDEX wakes_due;
        DROP INDEX wakes_condition;
        DROP TABLE wakes;
        ALTER TABLE wakes_notice_batching_v1 RENAME TO wakes;
        CREATE INDEX wakes_due ON wakes (state, dueAt);
        CREATE INDEX wakes_delivery ON wakes (state, deliveryRule, sessionKey, class);
        CREATE INDEX wakes_condition ON wakes (state, conditionKind, conditionScope);
        """
      )

    if cancellation_count do
      target_ddl =
        String.replace(
          cancellation_object.sql,
          "CREATE TABLE IF NOT EXISTS wake_cancellations",
          "CREATE TABLE IF NOT EXISTS wake_cancellations_notice_batching_v1",
          global: false
        )

      :ok = Txn.exec(txn, target_ddl)

      Txn.q(
        txn,
        """
        INSERT INTO wake_cancellations_notice_batching_v1 (
          wakeId, wakeState, canceledAt, requesterKind, requesterId, reasonKind,
          causalSourceKind, causalSourceId, outcomeKind, replacementWakeId,
          dispositionKind, dispositionId, primaryWorkKind, primaryWorkId,
          workImpactKind, livenessTriggerKind, livenessTriggerId, actionNeeded
        )
        SELECT
          wakeId, wakeState, canceledAt, requesterKind, requesterId, reasonKind,
          causalSourceKind, causalSourceId, outcomeKind, replacementWakeId,
          dispositionKind, dispositionId, primaryWorkKind, primaryWorkId,
          workImpactKind, livenessTriggerKind, livenessTriggerId, actionNeeded
        FROM wake_cancellations
        """
      )

      if Txn.changes(txn) != cancellation_count do
        raise ShapeError,
          message:
            "migration #{@terminal_decision_shape} -> #{@notice_batching_pre_liveness_shape} copied #{Txn.changes(txn)} of #{cancellation_count} wake cancellations"
      end

      :ok =
        Txn.exec(
          txn,
          """
          DROP TABLE wake_cancellations;
          """
        )

      :ok = Txn.exec(txn, cancellation_object.sql)

      Txn.q(
        txn,
        """
        INSERT INTO wake_cancellations (
          wakeId, wakeState, canceledAt, requesterKind, requesterId, reasonKind,
          causalSourceKind, causalSourceId, outcomeKind, replacementWakeId,
          dispositionKind, dispositionId, primaryWorkKind, primaryWorkId,
          workImpactKind, livenessTriggerKind, livenessTriggerId, actionNeeded
        )
        SELECT
          wakeId, wakeState, canceledAt, requesterKind, requesterId, reasonKind,
          causalSourceKind, causalSourceId, outcomeKind, replacementWakeId,
          dispositionKind, dispositionId, primaryWorkKind, primaryWorkId,
          workImpactKind, livenessTriggerKind, livenessTriggerId, actionNeeded
        FROM wake_cancellations_notice_batching_v1
        """
      )

      if Txn.changes(txn) != cancellation_count do
        raise ShapeError,
          message:
            "migration #{@terminal_decision_shape} -> #{@notice_batching_pre_liveness_shape} restored #{Txn.changes(txn)} of #{cancellation_count} wake cancellations"
      end

      :ok = Txn.exec(txn, "DROP TABLE wake_cancellations_notice_batching_v1")
    end

    # The sidecar admission trigger belongs to the final wake shape. Recreate
    # it only after the row-driven wait columns exist, not on legacy wakes.
    # The three batch-aware supervision guards are installed later, after the
    # batch tables have been bootstrapped. Older predecessor migrations still
    # perform table renames after this transaction, and SQLite reparses every
    # trigger during those renames. Keep the exact prior guards in place until
    # `migrate_supervision_batch_delivery_guards_in_txn/1` can validate and
    # replace them against an existing notice_batches schema.
    previous_batch_delivery_triggers =
      Map.new(@supervision_batch_delivery_previous_triggers)

    wake_bound_objects
    |> Enum.reject(&(&1.name == "supervision_liveness_sidecar_insert_coherent"))
    |> Enum.each(fn object ->
      sql = Map.get(previous_batch_delivery_triggers, object.name, object.sql)
      :ok = Txn.exec(txn, sql)
    end)

    case Tightbeam.Schema.migration_foreign_keys_in_txn(
           txn,
           if(liveness?, do: ~w(wakes wake_cancellations), else: ~w(wakes))
         ) -- previous_fk_violations do
      [] ->
        :ok

      rows ->
        raise ShapeError,
          message:
            "migration #{@terminal_decision_shape} -> #{@notice_batching_pre_liveness_shape} left invalid foreign keys: #{inspect(rows)}"
    end

    Txn.q(
      txn,
      "UPDATE schema_stamp SET shape = ?1, stampedAt = ?2 WHERE shape = ?3",
      [
        next_shape,
        System.system_time(:millisecond),
        predecessor
      ]
    )

    if Txn.changes(txn) != 1 do
      raise ShapeError,
        message:
          "migration #{@terminal_decision_shape} -> #{next_shape} lost its exact stamp transition"
    end

    :ok
  end

  defp upgrade_pi_providers(db) do
    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, [[shape]]}
      when shape in [
             @cursor_provider_shape,
             @settlement_shape,
             @terminal_credential_shape,
             @agent_reparent_shape,
             @artifact_origin_shape,
             @identity_publication_denial_diagnostic_shape,
             @notice_source_payload_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape,
             @decision_request_row_schema_shape,
             @assignment_source_replacement_shape,
             @work_item_owner_link_shape
           ] ->
        :ok

      {:ok, [[@legacy_cursor_provider_shape]]} ->
        :ok

      {:ok, [[@cannot_proceed_shape]]} ->
        :ok

      {:ok, [[@addressed_po_shape]]} ->
        :ok

      {:ok, [[@pi_shape]]} ->
        :ok

      {:ok, [[@durability_shape]]} ->
        migrate_sessions_provider_shape(db, @durability_shape)

      rows ->
        raise ShapeError, message: "incompatible Pi provider predecessor: #{inspect(rows)}"
    end
  end

  defp upgrade_addressed_po_consultation(db) do
    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, [[shape]]}
      when shape in [
             @cursor_provider_shape,
             @settlement_shape,
             @terminal_credential_shape,
             @agent_reparent_shape,
             @artifact_origin_shape,
             @identity_publication_denial_diagnostic_shape,
             @notice_source_payload_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape,
             @decision_request_row_schema_shape,
             @assignment_source_replacement_shape,
             @work_item_owner_link_shape
           ] ->
        :ok

      {:ok, [[@cannot_proceed_shape]]} ->
        :ok

      {:ok, [[@addressed_po_shape]]} ->
        :ok

      {:ok, [[@legacy_cursor_provider_shape]]} ->
        migrate_addressed_po_consultation(
          db,
          @legacy_cursor_provider_shape,
          @cursor_provider_shape
        )

      {:ok, [[@pi_shape]]} ->
        migrate_addressed_po_consultation(db, @pi_shape, @addressed_po_shape)

      rows ->
        raise ShapeError,
          message: "incompatible addressed-PO predecessor: #{inspect(rows)}"
    end
  end

  defp migrate_addressed_po_consultation(db, source_shape, target_shape) do
    case DB.transaction(
           db,
           &migrate_addressed_po_consultation_in_txn(&1, source_shape, target_shape)
         ) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "migration #{source_shape} -> #{target_shape} failed and was rolled back: #{Exception.message(error)}"
    end
  end

  defp migrate_addressed_po_consultation_in_txn(
         %Txn{} = txn,
         source_shape,
         target_shape
       ) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(sessions wakes decision_requests))

    [[^source_shape]] = Txn.q(txn, "SELECT shape FROM schema_stamp")
    [[idempotency_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wire_idempotency")

    :ok =
      Txn.exec(
        txn,
        """
        CREATE TABLE wire_idempotency_addressed_po (
          ownerUserId TEXT NOT NULL,
          operation TEXT NOT NULL CHECK (operation IN
            ('spawn','retire','wake','assign','condition','work-item-create','session-reparent','session-po-set')),
          idempotencyKey TEXT NOT NULL,
          sessionKey TEXT NOT NULL,
          requestFingerprint TEXT,
          canonicalResponse TEXT,
          PRIMARY KEY(ownerUserId,operation,idempotencyKey),
          CHECK (operation NOT IN ('session-reparent','session-po-set') OR
            (requestFingerprint IS NOT NULL AND canonicalResponse IS NOT NULL))
        );
        INSERT INTO wire_idempotency_addressed_po
          (ownerUserId,operation,idempotencyKey,sessionKey,requestFingerprint,canonicalResponse)
          SELECT ownerUserId,operation,idempotencyKey,sessionKey,requestFingerprint,canonicalResponse
          FROM wire_idempotency;
        DROP TABLE wire_idempotency;
        ALTER TABLE wire_idempotency_addressed_po RENAME TO wire_idempotency;
        """
      )

    [[^idempotency_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wire_idempotency")
    :ok = Tightbeam.SessionPoAssociations.migrate_in_txn(txn)

    [] =
      Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(sessions wakes decision_requests)) --
        previous_fk_violations

    Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
      target_shape,
      System.system_time(:millisecond),
      source_shape
    ])

    if Txn.changes(txn) != 1,
      do:
        raise(ShapeError,
          message: "migration #{source_shape} -> #{target_shape} lost its exact stamp transition"
        )

    :ok
  end

  defp upgrade_cannot_proceed(db) do
    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, [[shape]]}
      when shape in [
             @cannot_proceed_shape,
             @settlement_shape,
             @terminal_credential_shape,
             @agent_reparent_shape,
             @artifact_origin_shape,
             @identity_publication_denial_diagnostic_shape,
             @notice_source_payload_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape,
             @decision_request_row_schema_shape,
             @assignment_source_replacement_shape,
             @work_item_owner_link_shape
           ] ->
        :ok

      {:ok, [[@cursor_provider_shape]]} ->
        {:ok, [[foreign_keys]]} = DB.query(db, "PRAGMA foreign_keys")
        {:ok, [[legacy_alter_table]]} = DB.query(db, "PRAGMA legacy_alter_table")
        :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")
        :ok = DB.execute(db, "PRAGMA legacy_alter_table = ON")

        Tightbeam.Schema.Restoration.with_diagnostics :upgrade_cannot_proceed do
          case DB.transaction(db, &migrate_cannot_proceed_in_txn/1) do
            {:ok, :ok} ->
              :ok

            {:error, %ShapeError{} = error} ->
              raise error

            {:error, error} ->
              raise ShapeError,
                message:
                  "migration #{@cursor_provider_shape} -> #{@cannot_proceed_shape} failed and was rolled back: #{Exception.message(error)}"
          end
        after
          :ok = DB.execute(db, "PRAGMA legacy_alter_table = #{legacy_alter_table}")
          :ok = DB.execute(db, "PRAGMA foreign_keys = #{foreign_keys}")
        end

      rows ->
        raise ShapeError,
          message: "incompatible cannot-proceed predecessor: #{inspect(rows)}"
    end
  end

  defp migrate_cannot_proceed_in_txn(%Txn{} = txn) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(decision_requests assignments))

    [[@cursor_provider_shape]] = Txn.q(txn, "SELECT shape FROM schema_stamp")
    [[cancellation_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wake_cancellations")

    for name <- ~w(wakes_typed_cancellation_required wake_cancellations_pending_insert) do
      :ok = Txn.exec(txn, "DROP TRIGGER #{name}")
    end

    :ok =
      Txn.exec(
        txn,
        "ALTER TABLE wake_cancellations RENAME TO wake_cancellations_before_cannot_proceed"
      )

    cancellation_table =
      Enum.find(@cannot_proceed_liveness_objects, &(&1.name == "wake_cancellations"))

    :ok = Txn.exec(txn, cancellation_table.sql)

    columns =
      "wakeId,wakeState,canceledAt,requesterKind,requesterId,reasonKind," <>
        "causalSourceKind,causalSourceId,outcomeKind,replacementWakeId," <>
        "dispositionKind,dispositionId,primaryWorkKind,primaryWorkId,workImpactKind," <>
        "livenessTriggerKind,livenessTriggerId,actionNeeded"

    :ok =
      Txn.exec(
        txn,
        "INSERT INTO wake_cancellations (#{columns}) SELECT #{columns} FROM wake_cancellations_before_cannot_proceed"
      )

    if Txn.changes(txn) != cancellation_count do
      raise ShapeError,
        message:
          "cannot-proceed migration copied #{Txn.changes(txn)} of #{cancellation_count} wake cancellations"
    end

    [[^cancellation_count]] = Txn.q(txn, "SELECT COUNT(*) FROM wake_cancellations")
    :ok = Txn.exec(txn, "DROP TABLE wake_cancellations_before_cannot_proceed")

    for name <- ~w(wake_cancellations_pending_insert wakes_typed_cancellation_required) do
      object = Enum.find(@o2_liveness_objects, &(&1.name == name))
      :ok = Txn.exec(txn, object.sql)
    end

    :ok = Tightbeam.Assignments.migrate_cannot_proceed_v1_in_txn(txn)

    case Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(decision_requests assignments)) --
           previous_fk_violations do
      [] ->
        :ok

      rows ->
        raise ShapeError,
          message: "cannot-proceed migration left invalid foreign keys: #{inspect(rows)}"
    end

    Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
      @cannot_proceed_shape,
      System.system_time(:millisecond),
      @cursor_provider_shape
    ])

    if Txn.changes(txn) != 1,
      do:
        raise(ShapeError,
          message:
            "migration #{@cursor_provider_shape} -> #{@cannot_proceed_shape} lost its exact stamp transition"
        )

    :ok
  end

  defp migrate_sessions_provider_shape(db, source_shape) do
    {:ok, [[legacy_alter_table]]} = DB.query(db, "PRAGMA legacy_alter_table")
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")
    # The current schema has triggers on other tables that reference sessions.
    # During the table swap their referenced name is briefly absent. Preserve
    # those references rather than validating the intermediate schema at rename.
    :ok = DB.execute(db, "PRAGMA legacy_alter_table = ON")

    Tightbeam.Schema.Restoration.with_diagnostics :migrate_sessions_provider_shape do
      case DB.transaction(db, &migrate_sessions_provider_shape_in_txn(&1, source_shape)) do
        {:ok, :ok} ->
          :ok

        {:error, %ShapeError{} = error} ->
          raise error

        {:error, error} ->
          raise ShapeError,
            message:
              "migration #{source_shape} -> #{@pi_shape} failed and was rolled back: #{Exception.message(error)}"
      end
    after
      :ok = DB.execute(db, "PRAGMA legacy_alter_table = #{legacy_alter_table}")
      :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
    end
  end

  defp migrate_sessions_provider_shape_in_txn(%Txn{} = txn, source_shape) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(sessions))

    [[session_count]] = Txn.q(txn, "SELECT COUNT(*) FROM sessions")

    :ok = Txn.exec(txn, pi_sessions_ddl())

    Txn.q(
      txn,
      """
      INSERT INTO sessions_new (
        sessionKey, displayName, kind, orderIndex, isBuiltIn, adopted,
        ownerUserId, origin, spawnedBy, handle, archetype, overrides,
        identityName, identityRevision, identityRenderContract, identityGuidanceDigest,
        cliToken, harness, provider, model,
        thinkingLevel, modelContext, host, clearedThroughSeq, state, mechanicalStatus, createdAt, updatedAt
      )
      SELECT
        sessionKey, displayName, kind, orderIndex, isBuiltIn, adopted,
        ownerUserId, origin, spawnedBy, handle, archetype, overrides,
        identityName, identityRevision, identityRenderContract, identityGuidanceDigest,
        cliToken, harness, provider, model,
        thinkingLevel, modelContext, host, clearedThroughSeq, state, mechanicalStatus, createdAt, updatedAt
      FROM sessions
      """
    )

    if Txn.changes(txn) != session_count do
      raise ShapeError,
        message:
          "migration #{source_shape} -> #{@pi_shape} copied #{Txn.changes(txn)} of #{session_count} sessions"
    end

    [[^session_count]] = Txn.q(txn, "SELECT COUNT(*) FROM sessions_new")

    :ok =
      Txn.exec(
        txn,
        """
        DROP INDEX sessions_owner;
        DROP INDEX sessions_cli_token;
        DROP TABLE sessions;
        ALTER TABLE sessions_new RENAME TO sessions;
        #{@sessions_indexes_ddl}
        """
      )

    case Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(sessions)) --
           previous_fk_violations do
      [] ->
        :ok

      rows ->
        raise ShapeError,
          message:
            "migration #{source_shape} -> #{@pi_shape} left invalid foreign keys: #{inspect(rows)}"
    end

    Txn.q(
      txn,
      "UPDATE schema_stamp SET shape = ?1, stampedAt = ?2 WHERE shape = ?3",
      [@pi_shape, System.system_time(:millisecond), source_shape]
    )

    if Txn.changes(txn) != 1 do
      raise ShapeError,
        message: "migration #{source_shape} -> #{@pi_shape} lost its exact stamp transition"
    end

    :ok
  end

  defp pi_sessions_ddl do
    """
    CREATE TABLE sessions_new (
      sessionKey    TEXT PRIMARY KEY,
      displayName   TEXT NOT NULL,
      kind          TEXT NOT NULL DEFAULT 'custom' CHECK (kind IN ('main','dm','custom')),
      orderIndex    INTEGER NOT NULL DEFAULT 0,
      isBuiltIn     INTEGER NOT NULL DEFAULT 0,
      adopted       INTEGER NOT NULL DEFAULT 0,
      ownerUserId   TEXT NOT NULL,
      origin        TEXT NOT NULL,
      spawnedBy     TEXT,
      handle        TEXT UNIQUE,
      archetype     TEXT NOT NULL,
      overrides     TEXT,
      identityName  TEXT,
      identityRevision TEXT,
      identityRenderContract TEXT,
      identityGuidanceDigest TEXT,
      cliToken      TEXT,
      harness       TEXT NOT NULL CHECK (typeof(harness) = 'text' AND trim(harness, char(9,10,11,12,13,32)) <> ''),
      provider      TEXT NOT NULL CHECK (typeof(provider) = 'text' AND trim(provider, char(9,10,11,12,13,32)) <> ''),
      model         TEXT NOT NULL,
      thinkingLevel TEXT,
      modelContext  TEXT,
      host          TEXT NOT NULL DEFAULT 'local',
      clearedThroughSeq INTEGER NOT NULL DEFAULT 0,
      state         TEXT NOT NULL DEFAULT 'active' CHECK (state IN ('active','retired')),
      mechanicalStatus TEXT NOT NULL DEFAULT 'idle' CHECK (mechanicalStatus IN ('idle','running')),
      createdAt     INTEGER NOT NULL,
      updatedAt     INTEGER NOT NULL
    );
    """
  end

  defp upgrade_cursor_provider_v1_020(db) do
    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, [[shape]]}
      when shape in [
             @cursor_provider_shape,
             @cannot_proceed_shape,
             @settlement_shape,
             @terminal_credential_shape,
             @agent_reparent_shape,
             @artifact_origin_shape,
             @identity_publication_denial_diagnostic_shape,
             @notice_source_payload_shape,
             @launch_preparation_boot_shape,
             @session_identity_shape,
             @closed_assignment_reconciliation_shape,
             @session_custody_shape,
             @artifact_process_attribution_shape,
             @session_custody_artifact_process_shape,
             @attest_lifecycle_actor_shape,
             @holder_role_shape,
             @evidence_release_shape,
             @decision_request_row_schema_shape,
             @assignment_source_replacement_shape,
             @work_item_owner_link_shape
           ] ->
        :ok

      {:ok, [[@cursor_provider_previous_shape]]} ->
        migrate_cursor_provider_v1_020(db)

      other ->
        raise ShapeError, message: "incompatible Cursor-provider predecessor: #{inspect(other)}"
    end
  end

  defp upgrade_stale_turn_settlement(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[shape]]
             when shape in [
                    @settlement_shape,
                    @terminal_credential_shape,
                    @agent_reparent_shape,
                    @artifact_origin_shape,
                    @identity_publication_denial_diagnostic_shape,
                    @notice_source_payload_shape,
                    @launch_preparation_boot_shape,
                    @session_identity_shape,
                    @closed_assignment_reconciliation_shape,
                    @session_custody_shape,
                    @artifact_process_attribution_shape,
                    @session_custody_artifact_process_shape,
                    @attest_lifecycle_actor_shape,
                    @holder_role_shape,
                    @evidence_release_shape,
                    @decision_request_row_schema_shape,
                    @assignment_source_replacement_shape,
                    @work_item_owner_link_shape
                  ] ->
               :ok

             [[@cannot_proceed_shape]] ->
               :ok = Tightbeam.Idempotency.upgrade_settlement_v1_in_txn(txn)
               :ok = Tightbeam.TurnLifecycle.ensure_schema_in_txn(txn)

               Txn.q(txn, "UPDATE schema_stamp SET shape=?1, stampedAt=?2 WHERE shape=?3", [
                 @settlement_shape,
                 System.system_time(:millisecond),
                 @cannot_proceed_shape
               ])

               if Txn.changes(txn) != 1 do
                 raise ShapeError, message: "settlement migration lost its exact stamp transition"
               end

               :ok

             other ->
               raise ShapeError, message: "incompatible settlement predecessor: #{inspect(other)}"
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  defp upgrade_terminal_credential_failure(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[shape]]
             when shape in [
                    @work_item_owner_link_shape,
                    @notice_source_payload_shape,
                    @launch_preparation_boot_shape,
                    @session_identity_shape,
                    @closed_assignment_reconciliation_shape,
                    @session_custody_shape,
                    @artifact_process_attribution_shape,
                    @session_custody_artifact_process_shape,
                    @attest_lifecycle_actor_shape,
                    @holder_role_shape,
                    @evidence_release_shape,
                    @decision_request_row_schema_shape,
                    @assignment_source_replacement_shape,
                    @identity_publication_denial_diagnostic_shape
                  ] ->
               :ok

             [[@agent_reparent_shape]] ->
               :ok

             [[@artifact_origin_shape]] ->
               :ok

             [[@terminal_credential_shape]] ->
               :ok

             [[@settlement_shape]] ->
               previous_fk_violations =
                 Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(turns))

               :ok = Tightbeam.TerminalCredentialFailure.ensure_schema_in_txn(txn)

               Txn.q(txn, "UPDATE schema_stamp SET shape=?1, stampedAt=?2 WHERE shape=?3", [
                 @terminal_credential_shape,
                 System.system_time(:millisecond),
                 @settlement_shape
               ])

               if Txn.changes(txn) != 1 do
                 raise ShapeError,
                   message: "terminal credential migration lost its exact stamp transition"
               end

               case Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(turns)) --
                      previous_fk_violations do
                 [] ->
                   :ok

                 rows ->
                   raise ShapeError,
                     message:
                       "terminal credential migration left invalid foreign keys: #{inspect(rows)}"
               end

             other ->
               raise ShapeError,
                 message: "incompatible terminal credential predecessor: #{inspect(other)}"
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  defp upgrade_agent_reparent(db) do
    case DB.migration_transaction(
           db,
           :agent_reparent,
           ["PRAGMA foreign_keys=OFF"],
           ["PRAGMA foreign_keys=ON"],
           fn txn ->
             case Txn.q(txn, "SELECT shape FROM schema_stamp") do
               [[shape]]
               when shape in [
                      @work_item_owner_link_shape,
                      @notice_source_payload_shape,
                      @launch_preparation_boot_shape,
                      @session_identity_shape,
                      @closed_assignment_reconciliation_shape,
                      @session_custody_shape,
                      @artifact_process_attribution_shape,
                      @session_custody_artifact_process_shape,
                      @attest_lifecycle_actor_shape,
                      @holder_role_shape,
                      @evidence_release_shape,
                      @decision_request_row_schema_shape,
                      @assignment_source_replacement_shape,
                      @identity_publication_denial_diagnostic_shape
                    ] ->
                 :ok

               [[@agent_reparent_shape]] ->
                 :ok

               [[@artifact_origin_shape]] ->
                 :ok

               [[@terminal_credential_shape]] ->
                 :ok = Tightbeam.SessionReparent.upgrade_agent_principals_in_txn(txn)

                 Txn.q(txn, "UPDATE schema_stamp SET shape=?1, stampedAt=?2 WHERE shape=?3", [
                   @agent_reparent_shape,
                   System.system_time(:millisecond),
                   @terminal_credential_shape
                 ])

                 if Txn.changes(txn) != 1 do
                   raise ShapeError,
                     message: "agent reparent migration lost its exact stamp transition"
                 end

                 :ok

               other ->
                 raise ShapeError,
                   message: "incompatible agent reparent predecessor: #{inspect(other)}"
             end
           end
         ) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  @artifact_origin_trigger """
  CREATE TRIGGER artifacts_origin_immutable
  BEFORE UPDATE OF originHost, originWorkspace ON artifacts
  WHEN NEW.originHost IS NOT OLD.originHost OR NEW.originWorkspace IS NOT OLD.originWorkspace
  BEGIN
    SELECT RAISE(ABORT, 'artifact_origin_immutable');
  END
  """

  defp upgrade_artifact_origins(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[shape]]
             when shape in [
                    @work_item_owner_link_shape,
                    @notice_source_payload_shape,
                    @launch_preparation_boot_shape,
                    @session_identity_shape,
                    @closed_assignment_reconciliation_shape,
                    @session_custody_shape,
                    @artifact_process_attribution_shape,
                    @session_custody_artifact_process_shape,
                    @attest_lifecycle_actor_shape,
                    @holder_role_shape,
                    @evidence_release_shape,
                    @decision_request_row_schema_shape,
                    @assignment_source_replacement_shape,
                    @identity_publication_denial_diagnostic_shape
                  ] ->
               validate_artifact_origins!(txn)

             [[@artifact_origin_shape]] ->
               validate_artifact_origins!(txn)

             [[@agent_reparent_shape]] ->
               # Legacy placement is not evidence of an artifact's origin.
               # Keep both fields NULL for every existing row.
               Txn.q(txn, "ALTER TABLE artifacts ADD COLUMN originHost TEXT")
               Txn.q(txn, "ALTER TABLE artifacts ADD COLUMN originWorkspace TEXT")
               Txn.q(txn, @artifact_origin_trigger)
               validate_artifact_origins!(txn)

               Txn.q(txn, "UPDATE schema_stamp SET shape=?1, stampedAt=?2 WHERE shape=?3", [
                 @artifact_origin_shape,
                 System.system_time(:millisecond),
                 @agent_reparent_shape
               ])

               if Txn.changes(txn) != 1,
                 do: raise(ShapeError, message: "artifact origin stamp race")

               :ok

             other ->
               raise ShapeError,
                 message: "incompatible artifact origin predecessor: #{inspect(other)}"
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> raise error
    end
  end

  defp validate_artifact_origins!(txn) do
    columns = Txn.q(txn, "PRAGMA table_info(artifacts)")

    for name <- ["originHost", "originWorkspace"] do
      case Enum.find(columns, &(Enum.at(&1, 1) == name)) do
        [_id, ^name, "TEXT", 0, nil, 0] -> :ok
        _ -> raise ShapeError, message: "incompatible artifact origin column: #{name}"
      end
    end

    expected = String.trim(@artifact_origin_trigger)

    case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE name='artifacts_origin_immutable'") do
      [[^expected]] -> :ok
      _ -> raise ShapeError, message: "incompatible artifact origin immutability trigger"
    end
  end

  defp upgrade_artifact_process_attribution(db) do
    result =
      DB.migration_transaction(
        db,
        :artifact_process_attribution,
        ["PRAGMA foreign_keys=OFF", "PRAGMA legacy_alter_table=ON"],
        ["PRAGMA legacy_alter_table=OFF", "PRAGMA foreign_keys=ON"],
        fn txn ->
          case Txn.q(txn, "SELECT shape FROM schema_stamp") do
            [[@closed_assignment_reconciliation_shape]] ->
              case artifact_process_table_kind!(txn) do
                :predecessor ->
                  migrate_artifact_process_attribution_in_txn(txn)

                :current ->
                  validate_artifact_process_schema!(
                    txn,
                    Tightbeam.Artifacts.current_table_definition()
                  )
              end

              stamp_artifact_process_attribution!(txn, @closed_assignment_reconciliation_shape)
              :migrated

            # A database that ran main before the 0.1.16 merge already carries
            # session custody; adding attribution completes the combined shape.
            [[@session_custody_shape]] ->
              case artifact_process_table_kind!(txn) do
                :predecessor ->
                  migrate_artifact_process_attribution_in_txn(txn)

                :current ->
                  validate_artifact_process_schema!(
                    txn,
                    Tightbeam.Artifacts.current_table_definition()
                  )
              end

              stamp_artifact_process_attribution!(
                txn,
                @session_custody_shape,
                @session_custody_artifact_process_shape
              )

              :migrated

            [[shape]]
            when shape in [
                   @artifact_process_attribution_shape,
                   @session_custody_artifact_process_shape,
                   @attest_lifecycle_actor_shape,
                   @holder_role_shape
                 ] ->
              validate_artifact_process_schema!(
                txn,
                Tightbeam.Artifacts.current_table_definition()
              )

              :current

            rows ->
              raise ShapeError,
                message: "incompatible artifact process attribution predecessor: #{inspect(rows)}"
          end
        end
      )

    case result do
      {:ok, :current} ->
        :ok

      {:ok, :migrated} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "artifact process attribution migration rolled back: #{Exception.message(error)}"
    end
  end

  defp artifact_process_table_kind!(txn) do
    expected_sql = fn definition ->
      ("CREATE TABLE IF NOT EXISTS artifacts (\n" <> definition <> "\n);")
      |> normalize_schema_sql()
    end

    case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='table' AND name='artifacts'") do
      [[actual]] when is_binary(actual) ->
        actual = normalize_schema_sql(actual)
        predecessor_definitions = Tightbeam.Artifacts.legacy_current_table_definitions()

        predecessor_definition =
          Enum.find(predecessor_definitions, &(actual == expected_sql.(&1)))

        cond do
          predecessor_definition != nil ->
            validate_artifact_process_schema!(txn, predecessor_definition)

            :predecessor

          actual == expected_sql.(Tightbeam.Artifacts.current_table_definition()) ->
            validate_artifact_process_schema!(txn, Tightbeam.Artifacts.current_table_definition())
            :current

          true ->
            raise ShapeError, message: "incompatible artifacts table for process attribution"
        end

      rows ->
        raise ShapeError,
          message: "incompatible artifacts table for process attribution: #{inspect(rows)}"
    end
  end

  defp validate_artifact_process_schema!(txn, table_definition) do
    expected_table_sql =
      ("CREATE TABLE IF NOT EXISTS artifacts (\n" <> table_definition <> "\n);")
      |> normalize_schema_sql()

    case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='table' AND name='artifacts'") do
      [[actual]] when is_binary(actual) ->
        if normalize_schema_sql(actual) != expected_table_sql do
          raise ShapeError, message: "incompatible artifacts table for process attribution"
        end

      rows ->
        raise ShapeError,
          message: "incompatible artifacts table for process attribution: #{inspect(rows)}"
    end

    expected_foreign_keys =
      MapSet.new([
        {"createdBySession", "sessions"},
        {"workItemId", "work_items"},
        {"producedByAssignmentId", "assignments"},
        {"parentSession", "sessions"},
        {"recordedMessageId", "messages"}
      ])

    actual_foreign_keys =
      Txn.q(txn, "PRAGMA foreign_key_list(artifacts)")
      |> Enum.map(fn row -> {Enum.at(row, 3), Enum.at(row, 2)} end)
      |> MapSet.new()

    if actual_foreign_keys != expected_foreign_keys do
      raise ShapeError, message: "incompatible artifacts foreign keys for process attribution"
    end

    expected_indexes =
      Tightbeam.Artifacts.index_ddl()
      |> Map.new(fn sql ->
        [_, name] = Regex.run(~r/CREATE INDEX IF NOT EXISTS ([A-Za-z0-9_]+)/i, sql)
        {name, sql}
      end)

    actual_indexes =
      Txn.q(
        txn,
        "SELECT name,sql FROM sqlite_master WHERE type='index' AND tbl_name='artifacts' AND name NOT LIKE 'sqlite_%' ORDER BY name"
      )
      |> Map.new(fn [name, sql] -> {name, sql} end)

    actual_index_names = actual_indexes |> Map.keys() |> MapSet.new()
    expected_index_names = expected_indexes |> Map.keys() |> MapSet.new()

    if actual_index_names != expected_index_names do
      raise ShapeError, message: "incompatible artifacts indexes for process attribution"
    end

    Enum.each(expected_indexes, fn {name, expected_sql} ->
      if normalize_schema_sql(actual_indexes[name]) != normalize_schema_sql(expected_sql) do
        raise ShapeError, message: "incompatible artifacts index for process attribution: #{name}"
      end
    end)

    expected_triggers = artifact_process_attribution_triggers()

    actual_triggers =
      Txn.q(
        txn,
        "SELECT name,sql FROM sqlite_master WHERE type='trigger' AND tbl_name='artifacts' ORDER BY name"
      )
      |> Map.new(fn [name, sql] -> {name, sql} end)

    actual_trigger_names = actual_triggers |> Map.keys() |> MapSet.new()
    expected_trigger_names = expected_triggers |> Map.keys() |> MapSet.new()

    if actual_trigger_names != expected_trigger_names do
      raise ShapeError, message: "incompatible artifacts triggers for process attribution"
    end

    Enum.each(expected_triggers, fn {name, expected_sql} ->
      if normalize_schema_sql(actual_triggers[name]) != normalize_schema_sql(expected_sql) do
        raise ShapeError,
          message: "incompatible artifacts trigger for process attribution: #{name}"
      end
    end)

    :ok
  end

  defp artifact_process_attribution_triggers do
    content_triggers =
      Tightbeam.ArtifactContent.schema_objects()
      |> Enum.filter(fn
        {"trigger", name, _sql} ->
          String.starts_with?(name, "artifacts_released_requires_content_")

        _ ->
          false
      end)
      |> Map.new(fn {"trigger", name, sql} -> {name, sql} end)

    Map.put(content_triggers, "artifacts_origin_immutable", @artifact_origin_trigger)
  end

  defp migrate_artifact_process_attribution_in_txn(txn) do
    foreign_key_tables = ~w(artifacts artifact_contents attests assignment_commit_ref_corrections)

    previous_foreign_keys = migration_foreign_keys_in_txn(txn, foreign_key_tables)
    triggers = artifact_process_attribution_triggers()

    Enum.each(Map.keys(triggers), fn name ->
      :ok = Txn.exec(txn, "DROP TRIGGER #{name}")
    end)

    :ok = Txn.exec(txn, "ALTER TABLE artifacts RENAME TO artifacts_process_attribution_source_v1")

    :ok =
      Txn.exec(txn, "CREATE TABLE artifacts (#{Tightbeam.Artifacts.current_table_definition()})")

    [[source_count]] =
      Txn.q(txn, "SELECT COUNT(*) FROM artifacts_process_attribution_source_v1")

    Txn.q(txn, """
    INSERT INTO artifacts
      (artifactId,kind,title,description,createdBySession,createdByProcess,workItemId,
       producedByAssignmentId,parentSession,originPath,contentSha256,recordedMessageId,
       recordedTurnEvidence,state,home,createdAt,updatedAt,originHost,originWorkspace)
    SELECT artifactId,kind,title,description,createdBySession,NULL,workItemId,
       producedByAssignmentId,parentSession,originPath,contentSha256,recordedMessageId,
       recordedTurnEvidence,state,home,createdAt,updatedAt,originHost,originWorkspace
    FROM artifacts_process_attribution_source_v1
    """)

    if Txn.changes(txn) != source_count do
      raise ShapeError,
        message: "artifact process attribution copied #{Txn.changes(txn)} of #{source_count} rows"
    end

    :ok = Txn.exec(txn, "DROP TABLE artifacts_process_attribution_source_v1")
    :ok = Tightbeam.Artifacts.ensure_indexes_in_txn(txn)
    :ok = Tightbeam.ArtifactContent.schema_in_txn(txn)
    :ok = Txn.exec(txn, @artifact_origin_trigger)
    :ok = validate_artifact_process_schema!(txn, Tightbeam.Artifacts.current_table_definition())

    new_foreign_keys = migration_foreign_keys_in_txn(txn, foreign_key_tables)

    case new_foreign_keys -- previous_foreign_keys do
      [] ->
        :ok

      added ->
        raise ShapeError,
          message: "artifact process attribution introduced foreign key errors: #{inspect(added)}"
    end

    :ok
  end

  defp stamp_artifact_process_attribution!(
         txn,
         predecessor,
         successor \\ @artifact_process_attribution_shape
       ) do
    Txn.q(txn, "UPDATE schema_stamp SET shape=?1,stampedAt=?2 WHERE shape=?3", [
      successor,
      System.system_time(:millisecond),
      predecessor
    ])

    if Txn.changes(txn) != 1 do
      raise ShapeError, message: "artifact process attribution stamp transition was not exact"
    end

    :ok
  end

  defp upgrade_identity_publication_denial_diagnostic(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[shape]]
             when shape in [
                    @identity_publication_denial_diagnostic_shape,
                    @notice_source_payload_shape,
                    @launch_preparation_boot_shape,
                    @session_identity_shape,
                    @closed_assignment_reconciliation_shape,
                    @session_custody_shape,
                    @artifact_process_attribution_shape,
                    @session_custody_artifact_process_shape,
                    @attest_lifecycle_actor_shape,
                    @holder_role_shape,
                    @evidence_release_shape,
                    @decision_request_row_schema_shape,
                    @assignment_source_replacement_shape,
                    @work_item_owner_link_shape
                  ] ->
               :ok

             [[@identity_publication_denial_diagnostic_previous_shape]] ->
               :ok = Tightbeam.AdminProjection.add_identity_denial_diagnostic_column_in_txn(txn)

               Txn.q(txn, "UPDATE schema_stamp SET shape=?1, stampedAt=?2 WHERE shape=?3", [
                 @identity_publication_denial_diagnostic_shape,
                 System.system_time(:millisecond),
                 @identity_publication_denial_diagnostic_previous_shape
               ])

               if Txn.changes(txn) != 1 do
                 raise ShapeError,
                   message:
                     "identity publication denial diagnostic migration lost its exact stamp transition"
               end

               :ok

             other ->
               raise ShapeError,
                 message:
                   "incompatible identity publication denial diagnostic predecessor: #{inspect(other)}"
           end
         end) do
      {:ok, :ok} ->
        :ok

      {:error, error} ->
        raise ShapeError,
          message:
            "identity publication denial diagnostic migration failed and was rolled back: #{Exception.message(error)}"
    end
  end

  defp upgrade_work_item_delivery_owner_link(db) do
    case DB.transaction(db, fn txn ->
           case Txn.q(txn, "SELECT shape FROM schema_stamp") do
             [[shape]]
             when shape in [
                    @work_item_owner_link_shape,
                    @assignment_source_replacement_shape,
                    @notice_source_payload_shape,
                    @launch_preparation_boot_shape,
                    @session_identity_shape,
                    @closed_assignment_reconciliation_shape,
                    @session_custody_shape,
                    @artifact_process_attribution_shape,
                    @session_custody_artifact_process_shape,
                    @attest_lifecycle_actor_shape,
                    @holder_role_shape,
                    @evidence_release_shape,
                    @decision_request_row_schema_shape
                  ] ->
               :ok

             [[@identity_publication_denial_diagnostic_shape]] ->
               previous_fk_violations =
                 Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(work_items))

               fresh_bootstrap? = fresh_owner_link_origin_in_txn(txn)

               backfill =
                 if fresh_bootstrap?,
                   do: {:ok, []},
                   else: Tightbeam.DeliveryResponsibilities.legacy_owner_link_backfill_in_txn(txn)

               case backfill do
                 {:ok, backfill} ->
                   Txn.exec(
                     txn,
                     "ALTER TABLE work_items ADD COLUMN deliveryOwnerSessionKey TEXT NULL REFERENCES sessions(sessionKey)"
                   )

                   Enum.each(backfill, fn {work_item_id, session_key} ->
                     Txn.q(
                       txn,
                       "UPDATE work_items SET deliveryOwnerSessionKey=?1 WHERE id=?2",
                       [session_key, work_item_id]
                     )

                     if Txn.changes(txn) != 1 do
                       raise ShapeError,
                         message:
                           "migration #{@identity_publication_denial_diagnostic_shape} -> #{@work_item_owner_link_shape} lost work item #{work_item_id} during owner backfill"
                     end
                   end)

                   [] =
                     Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(work_items)) --
                       previous_fk_violations

                   Txn.q(
                     txn,
                     "UPDATE schema_stamp SET shape=?1, stampedAt=?2 WHERE shape=?3",
                     [
                       @work_item_owner_link_shape,
                       System.system_time(:millisecond),
                       @identity_publication_denial_diagnostic_shape
                     ]
                   )

                   if Txn.changes(txn) != 1 do
                     raise ShapeError,
                       message:
                         "migration #{@identity_publication_denial_diagnostic_shape} -> #{@work_item_owner_link_shape} lost its exact stamp transition"
                   end

                   if fresh_bootstrap? do
                     Txn.exec(txn, "DROP TABLE #{@fresh_owner_link_origin_table}")
                   end

                   :ok

                 {:error, {:incomplete_legacy_owner_history, count}} ->
                   raise ShapeError,
                     message:
                       "incompatible owner-link predecessor: expected both legacy delivery-scope history tables or neither, found #{count} of 2"

                 {:error, %{work_item_id: item, session_key: session, state: state}} ->
                   raise ShapeError,
                     message:
                       "incompatible owner-link predecessor at work item #{item}: session #{inspect(session)} has delivery state #{state}; preserve history and repair the exact owner relation before migrating"
               end

             other ->
               raise ShapeError,
                 message:
                   "incompatible owner-link predecessor: expected exact #{@identity_publication_denial_diagnostic_shape}, found #{inspect(other)}"
           end
         end) do
      {:ok, :ok} ->
        :ok

      {:error, %ShapeError{} = error} ->
        raise error

      {:error, error} ->
        raise ShapeError,
          message:
            "migration #{@identity_publication_denial_diagnostic_shape} -> #{@work_item_owner_link_shape} failed and was rolled back: #{Exception.message(error)}"
    end
  end

  defp fresh_owner_link_origin_in_txn(txn) do
    case Txn.q(
           txn,
           "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1",
           [@fresh_owner_link_origin_table]
         ) do
      [] ->
        false

      [[1]] ->
        case Txn.q(
               txn,
               "SELECT origin FROM #{@fresh_owner_link_origin_table} WHERE id=1"
             ) do
          [["fresh"]] ->
            true

          rows ->
            raise ShapeError,
              message: "incompatible fresh owner-link bootstrap marker: #{inspect(rows)}"
        end

      rows ->
        raise ShapeError,
          message: "incompatible fresh owner-link bootstrap table: #{inspect(rows)}"
    end
  end

  defp migrate_cursor_provider_v1_020(db) do
    {:ok, [[legacy_alter_table]]} = DB.query(db, "PRAGMA legacy_alter_table")
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")
    # The current schema has triggers on other tables that reference sessions.
    # Preserve their source-owned references during the table swap.
    :ok = DB.execute(db, "PRAGMA legacy_alter_table = ON")

    Tightbeam.Schema.Restoration.with_diagnostics :migrate_cursor_provider_v1_020 do
      case DB.transaction(db, &migrate_cursor_provider_v1_020_in_txn/1) do
        {:ok, :ok} ->
          :ok

        {:error, %ShapeError{} = error} ->
          raise error

        {:error, error} ->
          raise ShapeError,
            message:
              "migration #{@cursor_provider_previous_shape} -> #{@cursor_provider_shape} failed and was rolled back: #{Exception.message(error)}"
      end
    after
      :ok = DB.execute(db, "PRAGMA legacy_alter_table = #{legacy_alter_table}")
      :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
    end
  end

  defp migrate_cursor_provider_v1_020_in_txn(%Txn{} = txn) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(sessions))

    session_ddl = """
    CREATE TABLE sessions_cursor_provider_v1_020 (
      sessionKey TEXT PRIMARY KEY, displayName TEXT NOT NULL,
      kind TEXT NOT NULL DEFAULT 'custom' CHECK (kind IN ('main','dm','custom')),
      orderIndex INTEGER NOT NULL DEFAULT 0, isBuiltIn INTEGER NOT NULL DEFAULT 0,
      adopted INTEGER NOT NULL DEFAULT 0, ownerUserId TEXT NOT NULL, origin TEXT NOT NULL,
      spawnedBy TEXT, handle TEXT UNIQUE, archetype TEXT NOT NULL, overrides TEXT,
      identityName TEXT, identityRevision TEXT, identityRenderContract TEXT,
      identityGuidanceDigest TEXT, cliToken TEXT,
      harness TEXT NOT NULL CHECK (typeof(harness) = 'text' AND trim(harness, char(9,10,11,12,13,32)) <> ''),
      provider TEXT NOT NULL CHECK (typeof(provider) = 'text' AND trim(provider, char(9,10,11,12,13,32)) <> ''),
      model TEXT NOT NULL, thinkingLevel TEXT, modelContext TEXT,
      host TEXT NOT NULL DEFAULT 'local', clearedThroughSeq INTEGER NOT NULL DEFAULT 0,
      state TEXT NOT NULL DEFAULT 'active' CHECK (state IN ('active','retired')),
      createdAt INTEGER NOT NULL, updatedAt INTEGER NOT NULL,
      mechanicalStatus TEXT NOT NULL DEFAULT 'idle'
        CHECK (mechanicalStatus IN ('idle','running'))
    )
    """

    marker_ddl = """
    CREATE TABLE subagent_markers_cursor_provider_v1_020 (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      kind TEXT NOT NULL CHECK (kind IN ('subagent_start','subagent_stop')),
      principal TEXT NOT NULL REFERENCES sessions(sessionKey),
      subagentRef TEXT NOT NULL, sourceEventRef TEXT NOT NULL,
      harness TEXT NOT NULL CHECK (typeof(harness) = 'text' AND trim(harness, char(9,10,11,12,13,32)) <> ''),
      at INTEGER NOT NULL, assignmentId TEXT, UNIQUE (kind, sourceEventRef)
    )
    """

    [[session_count]] = Txn.q(txn, "SELECT COUNT(*) FROM sessions")
    [[marker_count]] = Txn.q(txn, "SELECT COUNT(*) FROM subagent_markers")

    marker_sequence =
      case Txn.q(txn, "SELECT seq FROM sqlite_sequence WHERE name='subagent_markers'") do
        [] -> 0
        [[sequence]] -> sequence
      end

    :ok = Txn.exec(txn, session_ddl)
    :ok = Txn.exec(txn, marker_ddl)

    copy_exact_table!(
      txn,
      "sessions",
      "sessions_cursor_provider_v1_020",
      @cursor_session_columns,
      session_count
    )

    copy_exact_table!(
      txn,
      "subagent_markers",
      "subagent_markers_cursor_provider_v1_020",
      @cursor_marker_columns,
      marker_count
    )

    :ok =
      Txn.exec(
        txn,
        """
        DROP INDEX IF EXISTS subagent_markers_one_stop;
        DROP INDEX IF EXISTS subagent_markers_principal;
        DROP TABLE subagent_markers;
        DROP INDEX IF EXISTS sessions_owner;
        DROP INDEX IF EXISTS sessions_cli_token;
        DROP TABLE sessions;
        ALTER TABLE sessions_cursor_provider_v1_020 RENAME TO sessions;
        ALTER TABLE subagent_markers_cursor_provider_v1_020 RENAME TO subagent_markers;
        CREATE INDEX sessions_owner ON sessions (ownerUserId, state);
        CREATE UNIQUE INDEX sessions_cli_token ON sessions(cliToken);
        CREATE UNIQUE INDEX subagent_markers_one_stop
          ON subagent_markers (subagentRef) WHERE kind = 'subagent_stop';
        CREATE INDEX subagent_markers_principal
          ON subagent_markers (principal, id);
        """
      )

    [[rebuilt_marker_sequence]] = Txn.q(txn, "SELECT COALESCE(MAX(id), 0) FROM subagent_markers")

    marker_sequence = max(marker_sequence, rebuilt_marker_sequence)

    Txn.q(txn, "UPDATE sqlite_sequence SET seq=?1 WHERE name='subagent_markers'", [
      marker_sequence
    ])

    if Txn.changes(txn) == 0 do
      Txn.q(txn, "INSERT INTO sqlite_sequence(name, seq) VALUES ('subagent_markers', ?1)", [
        marker_sequence
      ])
    end

    case Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(sessions)) --
           previous_fk_violations do
      [] -> :ok
      rows -> incompatible_cursor_provider!("left invalid foreign keys: #{inspect(rows)}")
    end

    Txn.q(txn, "UPDATE schema_stamp SET shape=?1, stampedAt=?2 WHERE shape=?3", [
      @cursor_provider_shape,
      System.system_time(:millisecond),
      @cursor_provider_previous_shape
    ])

    if Txn.changes(txn) != 1,
      do: incompatible_cursor_provider!("lost its exact stamp transition")

    :ok
  end

  defp copy_exact_table!(txn, source, target, columns, expected_count) do
    Txn.q(txn, "INSERT INTO #{target} (#{columns}) SELECT #{columns} FROM #{source}")

    if Txn.changes(txn) != expected_count,
      do:
        incompatible_cursor_provider!(
          "copied #{Txn.changes(txn)} of #{expected_count} rows from #{source}"
        )

    case Txn.q(
           txn,
           "SELECT #{columns} FROM #{source} EXCEPT SELECT #{columns} FROM #{target}"
         ) do
      [] -> :ok
      rows -> incompatible_cursor_provider!("changed #{source} rows: #{inspect(rows)}")
    end

    case Txn.q(
           txn,
           "SELECT #{columns} FROM #{target} EXCEPT SELECT #{columns} FROM #{source}"
         ) do
      [] -> :ok
      rows -> incompatible_cursor_provider!("invented #{target} rows: #{inspect(rows)}")
    end
  end

  defp incompatible_cursor_provider!(detail) do
    raise ShapeError, message: "incompatible_cursor_provider_v1_020: #{detail}"
  end

  # A FRESH DATABASE MUST NEVER BE REFUSED, which is why the stamp is written
  # HERE — before a single table exists — rather than after the modules run.
  # Stamped last, a bootstrap interrupted between `sessions` and the stamp left
  # an unstamped database WITH sessions, indistinguishable from a genuinely old
  # one, and the next boot refused a database this build had just created. The
  # absence class again: "interrupted fresh bootstrap" and "genuine old
  # database" sharing one representation.
  #
  # Stamping first cannot lose that way. Interrupted after the stamp, the next
  # boot reads its own shape and carries on creating what is missing, which is
  # exactly what `CREATE TABLE IF NOT EXISTS` is for.
  defp unstamped(db) do
    case DB.query(db, "SELECT name FROM sqlite_master WHERE type='table' AND name='sessions'") do
      {:ok, []} ->
        stamp(db)

      {:ok, [_ | _]} ->
        raise ShapeError, """
        this Tightbeam database predates the structured model identity (#{@shape}).

        Its `sessions` table carries no shape stamp, so its `model` column holds
        PACKED identifiers — `claude-fable-5[1m]` meaning a 1M-context model —
        and `thinkingLevel`/`modelContext` were never written. This build reads
        those three columns as separate fields, so it would take the whole
        packed string as the model's family and silently run the wrong model.

        There is no migration and nothing here will repair it. Move the database
        aside and let it be recreated.
        """
    end
  end

  defp stamp(db) do
    {:ok, _} =
      DB.query(
        db,
        "INSERT OR IGNORE INTO schema_stamp (shape, stampedAt) VALUES (?1, ?2)",
        [@pre_liveness_shape, System.system_time(:millisecond)]
      )

    :ok
  end
end
