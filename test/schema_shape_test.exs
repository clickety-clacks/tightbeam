defmodule Tightbeam.SchemaShapeTest.LaneStub do
  use GenServer

  def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)
  @impl true
  def init(:ok), do: {:ok, :ok}
  @impl true
  def handle_call({:ensure_lane, _session_key}, _from, state), do: {:reply, :ok, state}
end

defmodule Tightbeam.SchemaShapeTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    Assignments,
    DB,
    Gateway,
    Schema,
    SessionPoAssociations,
    Wakes
  }

  @shape "decision-request-concise-ask-v1"
  @holder_role_previous_shape "attest-lifecycle-actor-v1-0117"
  @agent_reparent_shape "delivery-owner-reparent-v1-019"
  @owner_link_history_ddl """
  CREATE TABLE work_item_delivery_scope_events (
    eventSeq INTEGER PRIMARY KEY AUTOINCREMENT,
    eventId TEXT NOT NULL UNIQUE,
    workItemId TEXT NOT NULL REFERENCES work_items(id),
    bindingRevision INTEGER NOT NULL CHECK(bindingRevision >= 1),
    ownerUserId TEXT NOT NULL,
    poRole TEXT NOT NULL,
    associationSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    associationRevision INTEGER NOT NULL CHECK(associationRevision >= 1),
    previousOwnerUserId TEXT,
    previousPoRole TEXT,
    setByKind TEXT NOT NULL CHECK(setByKind IN ('user','session')),
    setByRef TEXT NOT NULL,
    cause TEXT NOT NULL CHECK(cause IN ('initial','reassigned')),
    createdAt INTEGER NOT NULL,
    UNIQUE(workItemId,bindingRevision)
  );
  CREATE TABLE delivery_scope_owner_events (
    eventSeq INTEGER PRIMARY KEY AUTOINCREMENT,
    eventId TEXT NOT NULL UNIQUE,
    ownerUserId TEXT NOT NULL,
    poRole TEXT NOT NULL,
    ownerRevision INTEGER NOT NULL CHECK(ownerRevision >= 1),
    previousSessionKey TEXT REFERENCES sessions(sessionKey),
    accountableSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    associationRevision INTEGER NOT NULL CHECK(associationRevision >= 1),
    expectedOwnerRevision INTEGER NOT NULL CHECK(expectedOwnerRevision >= 0),
    expectedSessionKey TEXT REFERENCES sessions(sessionKey),
    setByKind TEXT NOT NULL CHECK(setByKind IN ('user','session')),
    setByRef TEXT NOT NULL,
    cause TEXT NOT NULL CHECK(cause IN ('initial','transfer','recovery')),
    createdAt INTEGER NOT NULL,
    UNIQUE(ownerUserId,poRole,ownerRevision)
  );
  """
  @identity_publication_denial_diagnostic_shape "identity-publication-denial-diagnostic-v1-019"
  @identity_publication_denial_diagnostic_previous_shape "artifact-origin-v1-019"
  @be61_shape "model-identity-message-envelope-v2"

  # Captured from Schema.ensure_all/1 at be61cfc98df6b18c0cc280adeca42cba3fbf14b5.
  # Keep the old table exact: its missing ruledViaSessionKey column is why this
  # build must refuse the old stamp before it serves a decision-request read.
  @be61_decision_requests_ddl """
  CREATE TABLE decision_requests (
    id                TEXT PRIMARY KEY,
    kind              TEXT NOT NULL DEFAULT 'statute' CHECK (kind IN ('statute','effort')),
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
       AND (decision IS NULL OR decision IN ('allow','deny','waived')))
      OR
      (kind = 'effort' AND raiserId = 'process:tightbeam'
       AND raiserSessionKey IS NULL
       AND statuteName IS NULL AND actionKey IS NULL AND assignmentId IS NOT NULL
       AND ((expecterSessionKey IS NOT NULL) != (expecterUserId IS NOT NULL))
       AND lineageRung IS NOT NULL AND effortGeneration IS NOT NULL AND deadlineWakeId IS NOT NULL
       AND (decision IS NULL OR decision IN ('continue','dismiss')))
    )
  )
  """

  setup do
    name = :"schema_shape_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: name})
    %{db: name}
  end

  test "retry source migration refuses unknown columns without rewriting the table", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    assert :ok =
             DB.execute(
               db,
               "ALTER TABLE wake_retry_attempts ADD COLUMN unknownRetryContract TEXT"
             )

    before =
      DB.query(
        db,
        "SELECT type,name,sql FROM sqlite_master WHERE tbl_name='wake_retry_attempts' ORDER BY type,name"
      )

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert error.message =~ "incompatible_wake_retry_source_scope: malformed retry table"

    assert DB.query(
             db,
             "SELECT type,name,sql FROM sqlite_master WHERE tbl_name='wake_retry_attempts' ORDER BY type,name"
           ) == before

    assert {:ok, [[1]]} = DB.query(db, "PRAGMA foreign_keys")
    assert {:ok, [[0]]} = DB.query(db, "PRAGMA legacy_alter_table")
  end

  test "retry source migration preserves an unknown table-bound object by refusing it", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    assert :ok =
             DB.execute(
               db,
               "CREATE INDEX custom_retry_contract ON wake_retry_attempts(observedAt)"
             )

    before =
      DB.query(
        db,
        "SELECT type,name,sql FROM sqlite_master WHERE tbl_name='wake_retry_attempts' ORDER BY type,name"
      )

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert error.message =~ "incompatible_wake_retry_source_scope: unknown table-bound objects"

    assert DB.query(
             db,
             "SELECT type,name,sql FROM sqlite_master WHERE tbl_name='wake_retry_attempts' ORDER BY type,name"
           ) == before

    assert {:ok, [[1]]} = DB.query(db, "PRAGMA foreign_keys")
    assert {:ok, [[0]]} = DB.query(db, "PRAGMA legacy_alter_table")
  end

  @tag firehose_final_stamp: true
  test "elected notice cancellation upgrades its exact predecessor and stays valid on repeated boot",
       %{db: db} do
    assert :ok = Schema.ensure_all(db)
    :ok = Tightbeam.SchemaShapeRuntimeFixture.downgrade_effort_holder_activity_cancellation!(db)
    assert :ok = Schema.upgrade_effort_holder_activity_cancellation_v1(db)

    {:ok, [[before_sql]]} =
      DB.query(db, "SELECT sql FROM sqlite_master WHERE name='wake_cancellations'")

    refute before_sql =~ "tightbeam:row-reactions"
    assert :ok = Schema.upgrade_row_reaction_cancellation_v1(db)
    assert :ok = Schema.ensure_all(db)
    assert :ok = Schema.ensure_all(db)

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM supervision_liveness_migrations WHERE migrationId='row-reaction-cancellation/v1'"
             )

    assert {:ok, [[after_sql]]} =
             DB.query(db, "SELECT sql FROM sqlite_master WHERE name='wake_cancellations'")

    assert after_sql =~ "tightbeam:row-reactions"
    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
  end

  test "an unstamped cancellation successor refuses without guessing or changing its schema", %{
    db: db
  } do
    assert :ok = Schema.ensure_all(db)

    {:ok, _} =
      DB.query(
        db,
        "DELETE FROM supervision_liveness_migrations WHERE migrationId='row-reaction-cancellation/v1'"
      )

    {:ok, before_schema} =
      DB.query(db, "SELECT type,name,sql FROM sqlite_master ORDER BY type,name")

    assert_raise Schema.ShapeError, fn -> Schema.upgrade_row_reaction_cancellation_v1(db) end

    assert {:ok, ^before_schema} =
             DB.query(db, "SELECT type,name,sql FROM sqlite_master ORDER BY type,name")

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM supervision_liveness_migrations WHERE migrationId='row-reaction-cancellation/v1'"
             )
  end

  test "a fresh database is created and stamped", %{db: db} do
    assert :ok = Schema.ensure_all(db)
    assert "executionId" in table_columns(db, "command_executions")
    assert "deliveryOwnerSessionKey" in table_columns(db, "work_items")
    refute table?(db, "schema_bootstrap_origin")
    refute table?(db, "work_item_delivery_scope_events")
    refute table?(db, "delivery_scope_owner_events")

    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    # Idempotent: booting twice is the ordinary case, not a shape change.
    assert :ok = Schema.ensure_all(db)

    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert {:ok, [[1, operator_index]]} =
             DB.query(
               db,
               "SELECT COUNT(*), MIN(sql) FROM sqlite_master WHERE type='index' AND name='decision_requests_operator_open'"
             )

    assert operator_index =~ "(ownerUserId, raiserId, actionKey)"
    assert operator_index =~ ~r/WHERE\s+kind\s*=\s*'operator'\s+AND\s+status\s*=\s*'open'/

    assert :ok =
             DB.execute(db, """
             INSERT INTO users (userId, isAdmin, createdAt) VALUES ('george', 1, 1);
             INSERT INTO sessions
               (sessionKey, displayName, ownerUserId, origin, archetype, harness,
                provider, model, createdAt, updatedAt)
             VALUES ('cursor-session', 'cursor', 'george', 'user:george', 'coder',
                     'cursor', 'cursor', 'auto', 1, 1);
             INSERT INTO subagent_markers
               (kind, principal, subagentRef, sourceEventRef, harness, at)
             VALUES ('subagent_start', 'cursor-session', 'sub', 'event', 'cursor', 1);
             """)
  end

  test "holder-role migration backfills only one proven role and rolls back on interruption", %{
    db: db
  } do
    assert :ok = Schema.ensure_all(db)

    assert {:ok, _} =
             DB.query(db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES ('carla',0,1)")

    for key <- ["unique-holder", "ambiguous-holder", "unbound-holder"] do
      historical_session!(db, %{
        session_key: key,
        display_name: key,
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        harness: "claude",
        provider: "anthropic",
        model: Tightbeam.Model.new("fable"),
        host: "testhost"
      })
    end

    Tightbeam.Roles.create!(db, "unique-role", "carla", "unique-holder")
    Tightbeam.Roles.create!(db, "ambiguous-a", "carla", "ambiguous-holder")
    Tightbeam.Roles.create!(db, "ambiguous-b", "carla", "ambiguous-holder")

    assert :ok =
             DB.execute(db, """
             INSERT INTO assignments (id,subject,holderKey,holderRole,openedByUser,openedAt)
             VALUES ('asg_unique','unique','unique-holder',NULL,'carla',1),
                    ('asg_ambiguous','ambiguous','ambiguous-holder',NULL,'carla',2),
                    ('asg_unbound','unbound','unbound-holder',NULL,'carla',3),
                    ('asg_preserved','preserved','unique-holder','historical-role','carla',4)
             """)

    Tightbeam.SchemaShapeRuntimeFixture.downgrade_concise_ask!(db)

    assert {:ok, _} =
             DB.query(db, "UPDATE schema_stamp SET shape=?1", [@holder_role_previous_shape])

    assert_raise Schema.ShapeError, fn ->
      Schema.upgrade_holder_role_v1(db, fail_after_backfill: true)
    end

    assert {:ok, [[nil]]} =
             DB.query(db, "SELECT holderRole FROM assignments WHERE id='asg_unique'")

    assert {:ok, [[@holder_role_previous_shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert {:ok, [["unique-role"], [nil], [nil], ["historical-role"]]} =
             DB.query(
               db,
               "SELECT holderRole FROM assignments WHERE id IN ('asg_unique','asg_ambiguous','asg_unbound','asg_preserved') ORDER BY openedAt"
             )
  end

  test "the exact agent-reparent predecessor backfills current and retired owners", %{db: db} do
    assert :ok = Schema.ensure_all(db)
    assert :ok = DB.execute(db, @owner_link_history_ddl)
    seed_owner_link_history!(db, "current", "active", true)
    seed_owner_link_history!(db, "retired", "active", true)

    assert {:ok, []} =
             DB.query(
               db,
               "UPDATE sessions SET state='retired' WHERE sessionKey='link-agent-retired'"
             )

    rewind_to_agent_reparent!(db)

    assert :ok = Schema.ensure_all(db)

    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert {:ok, [["link-agent-current"], ["link-agent-retired"]]} =
             DB.query(
               db,
               "SELECT deliveryOwnerSessionKey FROM work_items ORDER BY id"
             )

    assert {:ok, [[2, 2]]} =
             DB.query(
               db,
               "SELECT (SELECT COUNT(*) FROM work_item_delivery_scope_events), (SELECT COUNT(*) FROM delivery_scope_owner_events)"
             )

    assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
    assert :ok = Schema.ensure_all(db)

    assert {:ok,
            [
              ["artifacts_cleanup_legacy_suffix"],
              ["artifacts_cleanup_path"],
              ["artifacts_cleanup_workspace"]
            ]} =
             DB.query(
               db,
               "SELECT name FROM sqlite_master WHERE type='index' AND name LIKE 'artifacts_cleanup_%' ORDER BY name"
             )

    refute table?(db, "schema_bootstrap_origin")
  end

  test "the agent-reparent migration refuses partial legacy owner history without changing it", %{
    db: db
  } do
    assert :ok = Schema.ensure_all(db)
    assert :ok = DB.execute(db, @owner_link_history_ddl)
    seed_owner_link_history!(db, "partial", "active", true)
    assert :ok = DB.execute(db, "DROP TABLE delivery_scope_owner_events")
    rewind_to_agent_reparent!(db)

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end

    assert error.message =~ "expected both legacy delivery-scope history tables or neither"
    assert error.message =~ "found 1 of 2"

    assert {:ok, [[@identity_publication_denial_diagnostic_shape]]} =
             DB.query(db, "SELECT shape FROM schema_stamp")

    refute "deliveryOwnerSessionKey" in table_columns(db, "work_items")
    assert table?(db, "work_item_delivery_scope_events")
    refute table?(db, "delivery_scope_owner_events")

    assert {:ok, [["scope-partial"]]} =
             DB.query(db, "SELECT eventId FROM work_item_delivery_scope_events")
  end

  test "a predecessor refused at the owner-link migration gains no sentinel launch records until retry succeeds",
       %{db: db} do
    assert :ok = Schema.ensure_all(db)

    assert :ok =
             DB.execute(db, """
             DROP TABLE sentinel_observations;
             DROP TABLE condition_fact_sentinel_launch;
             DROP TABLE sentinel_launches;
             """)

    assert :ok = DB.execute(db, @owner_link_history_ddl)
    seed_owner_link_history!(db, "partial", "active", true)
    assert :ok = DB.execute(db, "DROP TABLE delivery_scope_owner_events")
    rewind_to_agent_reparent!(db)
    before = schema_objects(db)
    assert sentinel_launch_objects(db) == []

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert error.message =~ "expected both legacy delivery-scope history tables or neither"
    # The owner-link migration refuses after the artifact-origin and
    # denial-diagnostic migrations have committed their own steps. Those are
    # the only changes; nothing else, and no sentinel launch record, appears.
    after_refusal = schema_objects(db)
    changed = fn rows -> rows |> Enum.map(&Enum.at(&1, 1)) |> Enum.sort() end

    assert changed.(after_refusal -- before) ==
             ["artifacts", "artifacts_origin_immutable", "identity_publication_markers"]

    assert changed.(before -- after_refusal) == ["artifacts", "identity_publication_markers"]
    assert sentinel_launch_objects(db) == []

    assert :ok = DB.execute(db, "DROP TABLE work_item_delivery_scope_events")
    assert :ok = Schema.ensure_all(db)

    assert sentinel_launch_objects(db) == [
             ["table", "condition_fact_sentinel_launch"],
             ["index", "condition_fact_sentinel_launch_by_launch"],
             ["table", "sentinel_launches"],
             ["index", "sentinel_launches_open"],
             ["table", "sentinel_observations"],
             ["index", "sentinel_observations_order"]
           ]
  end

  test "the exact agent-reparent migration preserves a stale owner while migrating a healthy relation",
       %{
         db: db
       } do
    assert :ok = Schema.ensure_all(db)
    assert :ok = DB.execute(db, @owner_link_history_ddl)
    seed_owner_link_history!(db, "stale", "active", false)
    seed_owner_link_history!(db, "healthy", "active", true)
    rewind_to_agent_reparent!(db)

    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end)
    assert log =~ "wi_link_stale"
    assert log =~ "link-agent-stale"
    assert log =~ "stale"

    assert {:ok, [[nil]]} =
             DB.query(
               db,
               "SELECT deliveryOwnerSessionKey FROM work_items WHERE id='wi_link_stale'"
             )

    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert {:ok, [[2, 2]]} =
             DB.query(
               db,
               "SELECT (SELECT COUNT(*) FROM work_item_delivery_scope_events), (SELECT COUNT(*) FROM delivery_scope_owner_events)"
             )

    assert {:ok, [["link-agent-healthy"]]} =
             DB.query(
               db,
               "SELECT deliveryOwnerSessionKey FROM work_items WHERE id='wi_link_healthy'"
             )

    refute ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end) =~
             "owner link-agent-stale unresolved"
  end

  test "an unknown predecessor refuses before the owner-link shape is accepted", %{db: db} do
    assert :ok = Schema.ensure_all(db)
    unexpected = "unknown-owner-link-predecessor"

    assert {:ok, []} =
             DB.query(db, "UPDATE schema_stamp SET shape=?1, stampedAt=1", [unexpected])

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end

    assert error.message =~ unexpected
    assert {:ok, [[^unexpected]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    assert "deliveryOwnerSessionKey" in table_columns(db, "work_items")
  end

  test "process event index and identity stamp commit together and preserve legacy events", %{
    db: db
  } do
    :ok = Schema.ensure_all(db)
    rewind_to_agent_reparent!(db)

    :ok =
      DB.execute(db, """
      INSERT INTO events(ts,kind,verb,origin,principal,payload)
      VALUES(1,'verb','wake','process:external','process:external','legacy payload');
      CREATE TRIGGER reject_identity_stamp BEFORE UPDATE ON schema_stamp
      WHEN NEW.shape='session-identity-v1-0114'
      BEGIN SELECT RAISE(ABORT,'test stamp interruption'); END;
      """)

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert error.message =~ "session identity migration rolled back"

    assert {:ok, []} =
             DB.query(db, "SELECT name FROM sqlite_master WHERE name='events_process_assignment'")

    assert {:ok, [["legacy payload"]]} =
             DB.query(db, "SELECT payload FROM events WHERE origin='process:external'")

    :ok = DB.execute(db, "DROP TRIGGER reject_identity_stamp")
    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert {:ok, [["events_process_assignment"]]} =
             DB.query(db, "SELECT name FROM sqlite_master WHERE name='events_process_assignment'")

    assert {:ok, [["legacy payload"]]} =
             DB.query(db, "SELECT payload FROM events WHERE origin='process:external'")
  end

  test "the harness health foundation is additive and exact", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    assert table_columns(db, "harness_health_observations") ==
             ~w(id correlationId harness host failureClass evidenceKind sessionKey assignmentId observedAt cause principal incidentId description descriptionDigest observedState evidenceMode exactObservedError exactProbe outputDigest recoveryCondition recoveryConditionDigest recoverySatisfied notKnownClassReason validUntil worldStatus redactionConfirmed)

    assert table_columns(db, "harness_health_incidents") ==
             ~w(id harness host failureClass state openedAt openObservationId openedFactId resolvedAt resolutionObservationId resolvedFactId descriptionDigest expiresAt expiredAt expiryFactId)

    assert table_columns(db, "harness_health_members") == ~w(incidentId sessionKey)

    assert table_columns(db, "harness_health_assignments") ==
             ~w(incidentId assignmentId sessionKey)

    assert table_columns(db, "turn_repair_attempts") ==
             ~w(id repairKey sourceSeq attemptSeq assignmentId principal createdAt)

    assert table_columns(db, "assignment_repair_attempts") ==
             ~w(id assignmentId repairKey requestFingerprint action principal state resultJson createdAt completedAt)

    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM harness_health_incidents")
  end

  test "the shared liveness activation creates one exact additive shape", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    assert table_columns(db, "supervision_entitlements") ==
             ~w(assignmentId generation dueAt state lastAttemptGeneration claimClock basisKind basisId terminusAt cause principal supervisionIntervalMs)

    assert table_columns(db, "supervision_progress_absorptions") ==
             ~w(attestId assignmentId attestTs generation recoveryBaseline cause principal)

    assert table_columns(db, "supervision_liveness_sidecar") ==
             ~w(wakeId assignmentId controllerOrigin wakeKind controllerState chargedGeneration transferEvidenceId retirementEpoch retiringSessionKey retirementOutcomeKind retirementOutcomeId retirementTargetSessionKey retirementCause retirementPrincipal retirementActionNeeded)

    assert table_columns(db, "wake_cancellations") ==
             ~w(wakeId wakeState canceledAt requesterKind requesterId reasonKind causalSourceKind causalSourceId outcomeKind replacementWakeId dispositionKind dispositionId primaryWorkKind primaryWorkId workImpactKind livenessTriggerKind livenessTriggerId actionNeeded)

    assert table_columns(db, "supervision_liveness_epoch") ==
             ~w(id activatedAt cause principal)

    assert table_columns(db, "supervision_liveness_migrations") ==
             ~w(migrationId appliedAt affectedRows cause principal)

    assert table_columns(db, "supervision_liveness_receipt_state") ==
             ~w(assignmentId artifactCursor attestCursor workItemEventCursor wakeCursor baselineCause baselinePrincipal)

    assert table_columns(db, "supervision_liveness_receipts") ==
             ~w(receiptId assignmentId sourceKind sourceId sourceAt acceptedAt generation expiresAt)

    assert table_columns(db, "supervision_liveness_checkpoint_bindings") ==
             ~w(wakeId assignmentId holderSessionKey sourceTurnSeq boundAt principal)

    assert length(owned_activation_objects(db)) == 29

    assert {:ok, [[0, activated_at, "schema_activation", "process:tightbeam"]]} =
             DB.query(
               db,
               "SELECT id,activatedAt,cause,principal FROM supervision_liveness_epoch"
             )

    assert is_integer(activated_at) and activated_at >= 0
    refute table?(db, "wake_cancellation_legacy")
    refute table?(db, "wake_cancellation_epoch")

    assert :ok = Schema.ensure_all(db)

    assert {:ok, [[1, ^activated_at]]} =
             DB.query(db, "SELECT COUNT(*),MIN(activatedAt) FROM supervision_liveness_epoch")
  end

  test "work-item body activation creates the exact additive shape", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    assert {:ok, [[shape_before, stamped_at_before]]} =
             DB.query(db, "SELECT shape, stampedAt FROM schema_stamp")

    assert table_columns(db, "work_item_bodies") ==
             ~w(workItemId body updatedByUser updatedBySession updatedAt)

    assert table_columns(db, "work_item_body_activation") ==
             ~w(id activatedAt cause principal)

    assert {:ok, [[0, "schema_activation", "process:tightbeam"]]} =
             DB.query(db, "SELECT id, cause, principal FROM work_item_body_activation")

    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM work_item_body_activation")

    assert :ok = Schema.ensure_work_item_body_schema(db)

    assert {:ok, [[^shape_before, ^stamped_at_before]]} =
             DB.query(db, "SELECT shape, stampedAt FROM schema_stamp")
  end

  test "malformed or incomplete work-item body activation refuses without repair", %{db: db} do
    assert :ok = Schema.ensure_all(db)
    assert :ok = DB.execute(db, "DROP TABLE work_item_body_activation")

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert error.message =~ "incompatible_work_item_body_v1"

    assert {:ok, []} =
             DB.query(db, "SELECT name FROM sqlite_master WHERE name='work_item_body_activation'")

    assert :ok = DB.execute(db, "CREATE TABLE work_item_body_activation (id INTEGER)")
    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_work_item_body_schema(db) end
    assert error.message =~ "incompatible_work_item_body_v1"
  end

  test "interrupted work-item body activation rolls back and retries", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    assert :ok =
             DB.execute(db, "DROP TABLE work_item_bodies; DROP TABLE work_item_body_activation")

    for statement <- [1, 2] do
      assert {:error, %RuntimeError{message: "forced activation interruption"}} =
               DB.transaction(db, fn txn ->
                 Schema.ensure_work_item_body_schema_in_txn(txn,
                   fail_after_statement: statement
                 )
               end)

      assert {:ok, []} =
               DB.query(
                 db,
                 "SELECT name FROM sqlite_master WHERE name IN ('work_item_bodies','work_item_body_activation')"
               )
    end

    assert :ok = Schema.ensure_work_item_body_schema(db)
    assert {:ok, [[1]]} = DB.query(db, "SELECT COUNT(*) FROM work_item_body_activation")
  end

  test "malformed work-item body storage refuses without repairing it", %{db: db} do
    assert :ok = Schema.ensure_all(db)
    assert :ok = DB.execute(db, "DROP TABLE work_item_body_activation")
    assert :ok = DB.execute(db, "DROP TABLE work_item_bodies")
    assert :ok = DB.execute(db, "CREATE TABLE work_item_bodies (workItemId TEXT PRIMARY KEY)")

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_work_item_body_schema(db) end
    assert error.message =~ "incompatible_work_item_body_v1"
    assert table_columns(db, "work_item_bodies") == ["workItemId"]
    refute table?(db, "work_item_body_activation")
  end

  test "a malformed additive object refuses without partial activation", %{db: db} do
    assert :ok = Schema.ensure_all(db)
    drop_liveness_activation(db)

    :ok = DB.execute(db, "CREATE TABLE supervision_liveness_sidecar (wakeId TEXT PRIMARY KEY)")

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert error.message =~ "incompatible_supervision_liveness_v1"
    assert error.message =~ "supervision_liveness_sidecar"
    assert table_columns(db, "supervision_liveness_sidecar") == ["wakeId"]
    refute table?(db, "supervision_entitlements")
    refute table?(db, "wake_cancellations")
    refute table?(db, "supervision_liveness_epoch")
  end

  test "an existing liveness activation gains the lineage firing invariant", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    :ok = DB.execute(db, "DROP TRIGGER supervision_lineage_fire_requires_sidecar")
    refute "supervision_lineage_fire_requires_sidecar" in owned_activation_objects(db)

    assert :ok = Schema.ensure_all(db)
    assert "supervision_lineage_fire_requires_sidecar" in owned_activation_objects(db)
  end

  test "the preceding continuation guard upgrades without promoting an old reminder", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    assert :ok =
             DB.execute(db, """
             INSERT INTO users(userId,isAdmin,createdAt) VALUES('dated-owner',1,1);
             INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,createdAt,updatedAt)
               VALUES('dated-holder','holder','dated-owner','user:dated-owner','default','claude','anthropic','fable',1,1);
             INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,state)
               VALUES('dated-assignment','dated work','dated-holder','dated-owner',1,'open');
             """)

    assert {:ok, [[current_guard]]} =
             DB.query(
               db,
               "SELECT sql FROM sqlite_master WHERE type='trigger' AND name='supervision_liveness_sidecar_insert_coherent'"
             )

    preceding_guard =
      Regex.replace(
        ~r/AND w\.prompt IS NOT NULL AND \(\s*w\.waitMode IN \('dependency','after-turn'\) OR\s*\(w\.waitMode IS NULL AND w\.conditionKind IS NULL AND w\.targetRole IS NULL\s*AND w\.creatorSessionKey=a\.holderKey AND w\.dueAt>w\.createdAt\)\s*\)/,
        current_guard,
        "AND w.waitMode IN ('dependency','after-turn') AND w.prompt IS NOT NULL"
      )

    refute preceding_guard == current_guard

    assert :ok =
             DB.execute(
               db,
               "DROP TRIGGER supervision_liveness_sidecar_insert_coherent; #{preceding_guard};"
             )

    input = %{
      session_key: "dated-holder",
      creator_session_key: "dated-holder",
      assignment_id: "dated-assignment",
      origin: "session:dated-holder",
      prompt: "resume later",
      due_at: System.system_time(:millisecond) + 60_000,
      sender_scheduled: true
    }

    historical = Wakes.schedule(db, input)
    assert historical.obligation_ref == nil
    assert :ok = Schema.ensure_all(db)
    assert Wakes.get(db, historical.wake_id).obligation_ref == nil

    dated =
      Wakes.schedule(db, Map.put(input, :dated_continuation_assignment_id, "dated-assignment"))

    assert dated.obligation_ref == "dated-assignment"

    assert {:ok, [["pending"]]} =
             DB.query(
               db,
               "SELECT controllerState FROM supervision_liveness_sidecar WHERE wakeId=?1 AND controllerOrigin='holder_continuation'",
               [dated.wake_id]
             )

    assert :ok = Schema.ensure_all(db)
    assert Wakes.get(db, historical.wake_id).obligation_ref == nil
    assert Wakes.get(db, dated.wake_id).obligation_ref == "dated-assignment"
  end

  test "only Tightbeam supervision lineage firing requires a sidecar", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    :ok =
      DB.execute(db, """
      INSERT INTO wakes
        (wakeId,sessionKey,origin,prompt,consumer,dueAt,state,createdAt,
         reresolve,reresolveSeed,reresolveRung,assignmentId)
      VALUES
        ('w_supervision','target','process:tightbeam','escalate','prompt',0,'pending',1,
         'lineage','holder',1,'asg_1'),
        ('w_other','target','process:ci','route','prompt',0,'pending',1,
         'lineage','holder',1,'asg_1')
      """)

    assert {:error, %DB.Error{message: message}} =
             DB.query(
               db,
               "UPDATE wakes SET state='fired', firedAt=2 WHERE wakeId='w_supervision'"
             )

    assert message =~ "supervision lineage wake requires controller sidecar"

    assert {:ok, [["pending"]]} =
             DB.query(db, "SELECT state FROM wakes WHERE wakeId='w_supervision'")

    assert {:ok, []} =
             DB.query(db, "UPDATE wakes SET state='fired', firedAt=2 WHERE wakeId='w_other'")

    assert {:ok, [["fired"]]} = DB.query(db, "SELECT state FROM wakes WHERE wakeId='w_other'")
  end

  test "every interrupted activation statement rolls back and retries once", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    for statement <- 1..15 do
      drop_liveness_activation(db)

      assert {:error, %RuntimeError{message: "forced activation interruption"}} =
               DB.transaction(db, fn txn ->
                 Schema.ensure_supervision_liveness_v1_in_txn(txn, 40_000,
                   fail_after_statement: statement
                 )
               end)

      assert owned_activation_objects(db) == []

      assert {:ok, :ok} =
               DB.transaction(db, fn txn ->
                 Schema.ensure_supervision_liveness_v1_in_txn(txn, 40_000 + statement)
               end)

      assert {:ok, [[activated_at]]} =
               DB.query(db, "SELECT activatedAt FROM supervision_liveness_epoch")

      assert activated_at == 40_000 + statement
    end
  end

  test "predecessor assignment file rows stay exact across ensure_all", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    :ok =
      DB.execute(db, """
      INSERT INTO users (userId, isAdmin, createdAt)
      VALUES ('carla', 0, 1);
      INSERT INTO sessions
        (sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,
         model,createdAt,updatedAt)
      VALUES
        ('holder','holder','carla','user:carla','coder','claude','anthropic',
         'fixture-model',1,1);
      """)

    :ok =
      DB.execute(db, """
      INSERT INTO assignments
        (id,subject,holderKey,holderRole,holderFallback,openedByUser,
         openedBySession,openedAt,state,outcome,closedAt,closedByUser,
         closedBySession,closingAttestId)
      VALUES
        ('asg_predecessor','advisory files','holder',NULL,0,'carla',
         NULL,1,'open',NULL,NULL,NULL,NULL,NULL)
      """)

    :ok =
      DB.execute(db, """
      INSERT INTO assignment_files (assignmentId, path)
      VALUES ('asg_predecessor','lib/a.ex'), ('asg_predecessor','test/a_test.exs')
      """)

    assert {:ok, before_rows} =
             DB.query(db, "SELECT * FROM assignment_files ORDER BY assignmentId, path")

    assert :ok = Schema.ensure_all(db)

    assert {:ok, ^before_rows} =
             DB.query(db, "SELECT * FROM assignment_files ORDER BY assignmentId, path")

    assert Assignments.declared_files(db, "asg_predecessor") ==
             ["lib/a.ex", "test/a_test.exs"]

    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")
  end

  test "an incomplete activation and an empty epoch refuse without repair", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    :ok = DB.execute(db, "DROP INDEX supervision_liveness_assignment")
    objects_before = owned_activation_objects(db)

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert error.message =~ "incompatible_supervision_liveness_v1"
    assert error.message =~ "supervision_liveness_assignment"
    assert owned_activation_objects(db) == objects_before

    :ok =
      DB.execute(
        db,
        "CREATE INDEX supervision_liveness_assignment ON supervision_liveness_sidecar(assignmentId, wakeId)"
      )

    :ok = DB.execute(db, "DELETE FROM supervision_liveness_epoch")

    assert ExUnit.CaptureLog.capture_log(fn -> assert :ok = Schema.ensure_all(db) end) =~
             "supervision_liveness_epoch row 0"

    assert {:ok, []} = DB.query(db, "SELECT id FROM supervision_liveness_epoch")
  end

  test "the real be61 decision-request shape is refused before it can be read", %{db: db} do
    :ok =
      DB.execute(db, """
      CREATE TABLE schema_stamp (
        shape     TEXT PRIMARY KEY,
        stampedAt INTEGER NOT NULL
      );
      INSERT INTO schema_stamp (shape, stampedAt) VALUES ('#{@be61_shape}', 1);
      #{@be61_decision_requests_ddl};
      """)

    refute "ruledViaSessionKey" in table_columns(db, "decision_requests")

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end

    assert error.message =~ @be61_shape
    assert error.message =~ @shape
    assert error.message =~ "upgrades through a 0.1.16 or newer"

    assert {:ok, [[@be61_shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    refute "ruledViaSessionKey" in table_columns(db, "decision_requests")
  end

  test "identity denial diagnostic migration preserves old marker rows and nullable shape", %{
    db: db
  } do
    assert :ok = Schema.ensure_all(db)

    assert :ok =
             DB.execute(db, """
             INSERT INTO users (userId, isAdmin, createdAt)
             VALUES ('origin-user', 0, 1);
             INSERT INTO sessions
               (sessionKey, displayName, ownerUserId, origin, archetype, harness,
                provider, model, createdAt, updatedAt)
             VALUES
               ('legacy-origin-session', 'Legacy origin', 'origin-user', 'user:origin-user',
                'coder', 'codex', 'openai', 'fixture-model', 1, 1);
             INSERT INTO work_items (id, title, ownerUserId, createdByUser, createdAt)
             VALUES ('wi_legacy_origin', 'Legacy origin', 'origin-user', 'origin-user', 1);
             INSERT INTO artifacts
               (artifactId, kind, title, createdBySession, workItemId, originPath,
                recordedMessageId, recordedTurnEvidence, createdAt, updatedAt)
             VALUES
               ('art_legacy_origin', 'report', 'Legacy origin', 'legacy-origin-session',
                'wi_legacy_origin', '/tmp/legacy-origin', NULL, 'none', 1, 1);
             """)

    assert {:ok, [[nil, nil]]} =
             DB.query(
               db,
               "SELECT originHost, originWorkspace FROM artifacts WHERE artifactId='art_legacy_origin'"
             )

    Tightbeam.SchemaShapeRuntimeFixture.downgrade_ephemeral!(db)

    assert :ok =
             DB.execute(
               db,
               "ALTER TABLE identity_publication_markers DROP COLUMN denialDiagnostic; ALTER TABLE work_items DROP COLUMN deliveryOwnerSessionKey;"
             )

    downgrade_assignment_source_replacement_cancellation!(db)

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE schema_stamp SET shape='#{@identity_publication_denial_diagnostic_previous_shape}', stampedAt=1"
             )

    assert {:ok, _} =
             DB.query(db, """
             INSERT INTO identity_publication_markers
               (invocationId, expectedPriorLive, treeFingerprint, principal,
                validationResult, denialCode, denialMessage, state, createdAt, updatedAt)
             VALUES ('old-denied', 'prior', '#{String.duplicate("a", 64)}', 'user:carla',
                     'denied', 'identity_include_invalid', 'legacy message', 'denied', 1, 1)
             """)

    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert {:ok, [[nil, nil]]} =
             DB.query(
               db,
               "SELECT originHost, originWorkspace FROM artifacts WHERE artifactId='art_legacy_origin'"
             )

    assert {:ok, [[trigger_sql]]} =
             DB.query(
               db,
               "SELECT sql FROM sqlite_master WHERE type='trigger' AND name='artifacts_origin_immutable'"
             )

    assert trigger_sql =~ "originHost"
    assert trigger_sql =~ "originWorkspace"

    assert {:error, _} =
             DB.query(
               db,
               "UPDATE artifacts SET originHost='invented-host' WHERE artifactId='art_legacy_origin'"
             )

    assert {:ok, [[nil]]} =
             DB.query(
               db,
               "SELECT denialDiagnostic FROM identity_publication_markers WHERE invocationId='old-denied'"
             )

    columns = table_columns(db, "identity_publication_markers")
    assert "denialDiagnostic" in columns

    assert {:ok, table_info} = DB.query(db, "PRAGMA table_info(identity_publication_markers)")

    assert Enum.any?(table_info, fn column ->
             Enum.at(column, 1) == "denialDiagnostic" and Enum.at(column, 3) == 0
           end)

    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")
  end

  test "identity denial diagnostic migration rolls back DDL with a refused stamp", %{db: db} do
    assert :ok = Schema.ensure_all(db)

    Tightbeam.SchemaShapeRuntimeFixture.downgrade_ephemeral!(db)

    assert :ok =
             DB.execute(
               db,
               "ALTER TABLE identity_publication_markers DROP COLUMN denialDiagnostic; ALTER TABLE work_items DROP COLUMN deliveryOwnerSessionKey;"
             )

    downgrade_assignment_source_replacement_cancellation!(db)

    assert {:ok, _} =
             DB.query(
               db,
               "UPDATE schema_stamp SET shape='#{@identity_publication_denial_diagnostic_previous_shape}', stampedAt=1"
             )

    assert :ok =
             DB.execute(db, """
             CREATE TRIGGER reject_identity_denial_diagnostic_stamp
             BEFORE UPDATE OF shape ON schema_stamp
             WHEN OLD.shape = '#{@identity_publication_denial_diagnostic_previous_shape}'
               AND NEW.shape = '#{@identity_publication_denial_diagnostic_shape}'
             BEGIN
               SELECT RAISE(ABORT, 'injected_identity_denial_stamp_failure');
             END;
             """)

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end

    assert error.message =~
             "identity publication denial diagnostic migration failed and was rolled back"

    assert {:ok, [[@identity_publication_denial_diagnostic_previous_shape]]} =
             DB.query(db, "SELECT shape FROM schema_stamp")

    refute "denialDiagnostic" in table_columns(db, "identity_publication_markers")
  end

  # The defect this refuses: `CREATE TABLE IF NOT EXISTS` is SILENT about a
  # table that already exists in an older shape. It adds no column, so the
  # first query naming `modelContext` dies as an accidental `no such column` —
  # and a column added by hand would be worse, because `sessions.model` from
  # before this change holds `claude-fable-5[1m]`, which this build reads as a
  # family. A wrong answer from data that was right when it was written.
  test "a database predating the structured identity is refused by name", %{db: db} do
    :ok =
      DB.execute(db, """
      CREATE TABLE sessions (
        sessionKey TEXT PRIMARY KEY,
        model      TEXT NOT NULL,
        harness    TEXT NOT NULL
      );
      INSERT INTO sessions (sessionKey, model, harness)
      VALUES ('k1', 'claude-fable-5[1m]', 'claude');
      """)

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end

    assert error.message =~ "predates the structured model identity"
    assert error.message =~ "claude-fable-5[1m]"
    assert error.message =~ "no migration"

    # It REFUSED — it did not repair, and it did not leave the row reinterpreted.
    assert {:ok, [["claude-fable-5[1m]"]]} =
             DB.query(db, "SELECT model FROM sessions WHERE sessionKey='k1'")
  end

  # A FRESH DATABASE MUST NEVER BE REFUSED — including one whose creation was
  # interrupted. Stamped last, a bootstrap that died between `sessions` and the
  # stamp left a database indistinguishable from a genuinely old one, and the
  # next boot refused what this build had just created.
  test "a fresh bootstrap interrupted midway is resumed, not refused", %{db: db} do
    # A GENUINE interruption stopped mid-run, not its end state rebuilt by hand
    # — the question is WHEN the stamp lands relative to the tables, and only a
    # real run can answer it. `work_state_events` is near the END of the module list
    # and executes its DDL directly (the stub matches SQL text, so a module that
    # wraps its DDL in a transaction closure cannot be interrupted this way), so
    # this fails well AFTER `sessions` exists: exactly the window. Stamped last, what
    # that leaves is indistinguishable from a database written before this
    # build, and the next boot refused one this build had just created.
    failing =
      start_supervised!({Tightbeam.SchemaShapeTest.FailingDb, db: db, fragment: "work_state"})

    assert catch_error(Schema.ensure_all(failing))

    assert {:ok, [["sessions"]]} =
             DB.query(db, "SELECT name FROM sqlite_master WHERE type='table' AND name='sessions'"),
           "the interruption must land AFTER sessions, or this proves nothing"

    # Boot again against the real server: this must RESUME, not refuse.
    assert :ok = Schema.ensure_all(db)

    assert {:ok, [["work_state_events"]]} =
             DB.query(
               db,
               "SELECT name FROM sqlite_master WHERE type='table' AND name='work_state_events'"
             )
  end

  test "more than one stamp is refused rather than crashing", %{db: db} do
    :ok = Schema.ensure_all(db)

    {:ok, _} =
      DB.query(db, "INSERT INTO schema_stamp (shape, stampedAt) VALUES ('other-shape', 1)")

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end
    assert error.message =~ "MORE THAN ONE shape stamp"
    assert error.message =~ "other-shape"
  end

  test "a database stamped with the nullable marker constraint is refused", %{db: db} do
    :ok = Schema.ensure_all(db)
    {:ok, _} = DB.query(db, "UPDATE schema_stamp SET shape='model-identity-message-envelope-v1'")

    error = assert_raise Schema.ShapeError, fn -> Schema.ensure_all(db) end

    assert error.message =~ "model-identity-message-envelope-v1"
    assert error.message =~ @shape
  end

  defp seed_owner_link_history!(db, suffix, agent_state, associate_agent?) do
    owner = "link-owner-#{suffix}"
    role = "product-owner:link-#{suffix}"
    office = "link-office-#{suffix}"
    agent = "link-agent-#{suffix}"
    item = "wi_link_#{suffix}"

    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO users(userId,isAdmin,createdAt) VALUES(?1,0,1)",
               [owner]
             )

    owner_link_session!(db, office, owner, "active")
    owner_link_session!(db, agent, owner, agent_state)

    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO roles(name,boundSessionKey,ownerUserId,createdAt,updatedAt) VALUES(?1,?2,?3,1,1)",
               [role, office, owner]
             )

    assert %{"changed" => true} =
             SessionPoAssociations.handle(db, %{
               principal: {:user, owner},
               params: %{
                 session_key: office,
                 po_role: role,
                 idempotency_key: "history-office-#{suffix}"
               }
             })

    if associate_agent? do
      assert %{"changed" => true} =
               SessionPoAssociations.handle(db, %{
                 principal: {:user, owner},
                 params: %{
                   session_key: agent,
                   po_role: role,
                   idempotency_key: "history-agent-#{suffix}"
                 }
               })
    end

    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt) VALUES(?1,?2,?3,?3,1)",
               [item, "Owner link #{suffix}", owner]
             )

    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO work_item_delivery_scope_events(eventId,workItemId,bindingRevision,ownerUserId,poRole,associationSessionKey,associationRevision,setByKind,setByRef,cause,createdAt) VALUES(?1,?2,1,?3,?4,?5,1,'user',?3,'initial',1)",
               ["scope-#{suffix}", item, owner, role, office]
             )

    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO delivery_scope_owner_events(eventId,ownerUserId,poRole,ownerRevision,accountableSessionKey,associationRevision,expectedOwnerRevision,setByKind,setByRef,cause,createdAt) VALUES(?1,?2,?3,1,?4,1,0,'user',?2,'initial',1)",
               ["owner-#{suffix}", owner, role, agent]
             )

    :ok
  end

  defp owner_link_session!(db, key, owner, state) do
    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,host,state,createdAt,updatedAt) VALUES(?1,?1,?2,?3,'coder','codex','openai','fixture-model','local',?4,1,1)",
               [key, owner, "user:" <> owner, state]
             )
  end

  # Restore the declared decision-request and attribution clauses before labeling this fixture as
  # the earlier reparent predecessor. No row values change.
  defp restore_predecessor_attribution!(db) do
    :ok = DB.execute(db, "DROP INDEX IF EXISTS events_process_assignment")

    objects = [
      {"work_item_bodies",
       """
       CREATE TABLE work_item_bodies (
         workItemId TEXT PRIMARY KEY REFERENCES work_items(id),
         body TEXT,
         updatedByUser TEXT REFERENCES users(userId),
         updatedBySession TEXT REFERENCES sessions(sessionKey),
         updatedAt INTEGER NOT NULL CHECK(updatedAt >= 0),
         CHECK(body IS NULL OR (typeof(body) = 'text' AND length(CAST(body AS BLOB)) <= 65536)),
         CHECK((updatedByUser IS NOT NULL) != (updatedBySession IS NOT NULL))
       )
       """},
      {"session_reparent_events",
       """
       CREATE TABLE session_reparent_events (
       eventSeq INTEGER PRIMARY KEY AUTOINCREMENT,
       eventId TEXT NOT NULL UNIQUE,
       ownerUserId TEXT NOT NULL,
       childSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
       assignmentId TEXT NOT NULL REFERENCES assignments(id),
       workItemId TEXT NOT NULL REFERENCES work_items(id),
       originParentSessionKey TEXT,
       previousCurrentParentSessionKey TEXT,
       newCurrentParentSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
       originAssignmentOpenerKind TEXT NOT NULL CHECK (originAssignmentOpenerKind IN ('user','session')),
       originAssignmentOpenerRef TEXT NOT NULL,
       previousCurrentCoordinationParentSessionKey TEXT,
       newCurrentCoordinationParentSessionKey TEXT NOT NULL REFERENCES sessions(sessionKey),
       cause TEXT NOT NULL CHECK (cause IN ('owner_topology_correction','delivery_owner_reparent')),
       principalKind TEXT NOT NULL CHECK (principalKind IN ('user','session')),
       principalRef TEXT NOT NULL,
       idempotencyKey TEXT NOT NULL,
       requestFingerprint TEXT NOT NULL,
       createdAt INTEGER NOT NULL,
       UNIQUE(ownerUserId,idempotencyKey),
       CHECK (newCurrentParentSessionKey=newCurrentCoordinationParentSessionKey),
       CHECK (
       (principalKind='user' AND cause='owner_topology_correction' AND
        principalRef='user:' || ownerUserId) OR
       (principalKind='session' AND cause='delivery_owner_reparent' AND
        substr(principalRef,1,8)='session:' AND length(principalRef)>8)
       )
       )
       """}
    ]

    assert {:ok, :ok} =
             DB.migration_transaction(
               db,
               :fixture_predecessor_attribution,
               [],
               ["PRAGMA writable_schema=OFF"],
               fn txn ->
                 [[version]] = Tightbeam.DB.Txn.q(txn, "PRAGMA schema_version")
                 :ok = Tightbeam.DB.Txn.exec(txn, "PRAGMA writable_schema=ON")

                 [[decision_sql]] =
                   Tightbeam.DB.Txn.q(
                     txn,
                     "SELECT sql FROM sqlite_master WHERE type='table' AND name='decision_requests'"
                   )

                 # A current bootstrap also allows the gateway's sessionless operator request.
                 # The predecessor accepts only operator requests with a raiser session.
                 coordinator_raiser_check =
                   ~r"""
                   \(\(raiserId\s+<>\s+'process:tightbeam/coordinator-hold'\s+
                   AND\s+raiserSessionKey\s+IS\s+NOT\s+NULL\)\s+
                   OR\s+\(raiserId\s+=\s+'process:tightbeam/coordinator-hold'\s+
                   AND\s+raiserSessionKey\s+IS\s+NULL\s+
                   AND\s+assignmentId\s+IS\s+NULL\s+AND\s+deadlineAt\s+IS\s+NULL\)\)
                   """x

                 decision_sql =
                   Regex.replace(
                     coordinator_raiser_check,
                     decision_sql,
                     "raiserSessionKey IS NOT NULL"
                   )

                 decision_sql =
                   Regex.replace(
                     ~r/(AND decision IS NOT NULL)\s+(AND ruledAt IS NOT NULL AND rulingFactId IS NOT NULL)/,
                     decision_sql,
                     "\\1 AND ruledBy = 'user:' || ownerUserId \\2"
                   )

                 Tightbeam.DB.Txn.q(
                   txn,
                   "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='decision_requests'",
                   [decision_sql]
                 )

                 for {name, sql} <- objects do
                   Tightbeam.DB.Txn.q(
                     txn,
                     "UPDATE sqlite_master SET sql=?2 WHERE type='table' AND name=?1",
                     [name, String.trim(sql)]
                   )
                 end

                 :ok = Tightbeam.DB.Txn.exec(txn, "PRAGMA schema_version=#{version + 1}")
                 :ok = Tightbeam.DB.Txn.exec(txn, "PRAGMA writable_schema=RESET")
               end
             )
  end

  defp schema_objects(db) do
    {:ok, rows} =
      DB.query(db, "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name")

    rows
  end

  defp sentinel_launch_objects(db) do
    {:ok, rows} =
      DB.query(db, """
      SELECT type, name FROM sqlite_master
      WHERE name IN ('sentinel_launches', 'sentinel_launches_open',
                     'condition_fact_sentinel_launch', 'condition_fact_sentinel_launch_by_launch',
                     'sentinel_observations', 'sentinel_observations_order')
      ORDER BY name
      """)

    rows
  end

  defp rewind_to_agent_reparent!(db) do
    downgrade_assignment_source_replacement_cancellation!(db)

    # This synthetic predecessor predates the cleanup lookup indexes as well
    # as the origin columns. Remove all three before restoring that exact shape.
    assert :ok =
             DB.execute(db, """
             DROP INDEX artifacts_cleanup_workspace;
             DROP INDEX artifacts_cleanup_path;
             DROP INDEX artifacts_cleanup_legacy_suffix;
             DROP TRIGGER artifacts_origin_immutable;
             ALTER TABLE artifacts DROP COLUMN originHost;
             ALTER TABLE artifacts DROP COLUMN originWorkspace;
             ALTER TABLE work_items DROP COLUMN deliveryOwnerSessionKey;
             ALTER TABLE identity_publication_markers DROP COLUMN denialDiagnostic;
             """)

    assert {:ok, []} =
             DB.query(db, "UPDATE schema_stamp SET shape=?1, stampedAt=1", [@agent_reparent_shape])
  end

  defp historical_session!(db, row) do
    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,host,createdAt,updatedAt)
               VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,1,1)
               """,
               [
                 row.session_key,
                 row.display_name,
                 row.owner_user_id,
                 row.origin,
                 row.archetype,
                 row.harness,
                 row.provider,
                 row.model.family,
                 row.host
               ]
             )

    :ok
  end

  defp table?(db, name) do
    {:ok, rows} =
      DB.query(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1", [name])

    rows == [[1]]
  end

  defp downgrade_assignment_source_replacement_cancellation!(db) do
    if DB.query(db, "SELECT shape FROM schema_stamp") == {:ok, [[@shape]]},
      do: Tightbeam.SchemaShapeRuntimeFixture.downgrade_custody!(db)

    restore_predecessor_attribution!(db)
    Tightbeam.SchemaShapeRuntimeFixture.downgrade_effort_holder_activity_cancellation!(db)
    downgrade_notice_source_storage!(db)

    {:ok, [[current_ddl]]} =
      DB.query(
        db,
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='wake_cancellations'"
      )

    assignment_route =
      ~r/\n\s+OR\n\s+\(requesterId = 'tightbeam:assignments' AND reasonKind = 'superseded' AND\n\s+causalSourceKind = 'wake' AND outcomeKind = 'replacement'\)/

    if Regex.match?(assignment_route, current_ddl) do
      predecessor_ddl = Regex.replace(assignment_route, current_ddl, "", global: false)

      {:ok, columns} = DB.query(db, "PRAGMA table_info(wake_cancellations)")
      column_names = Enum.map_join(columns, ",", &Enum.at(&1, 1))

      {:ok, trigger_rows} =
        DB.query(
          db,
          "SELECT sql FROM sqlite_master WHERE type='trigger' AND name IN ('wake_cancellations_pending_insert','wakes_typed_cancellation_required') ORDER BY name"
        )

      trigger_ddls = Enum.map_join(trigger_rows, ";\n", &hd/1)
      {:ok, [[foreign_keys]]} = DB.query(db, "PRAGMA foreign_keys")

      assert :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

      try do
        assert :ok =
                 DB.execute(db, """
                 DROP TRIGGER wake_cancellations_pending_insert;
                 DROP TRIGGER wakes_typed_cancellation_required;
                 ALTER TABLE wake_cancellations RENAME TO wake_cancellations_assignment_replacement_current;
                 #{predecessor_ddl};
                 INSERT INTO wake_cancellations (#{column_names})
                   SELECT #{column_names} FROM wake_cancellations_assignment_replacement_current;
                 DROP TABLE wake_cancellations_assignment_replacement_current;
                 #{trigger_ddls};
                 """)
      after
        assert :ok = DB.execute(db, "PRAGMA foreign_keys = #{foreign_keys}")
      end
    end
  end

  defp downgrade_notice_source_storage!(db),
    do: Tightbeam.SchemaShapeRuntimeFixture.downgrade_notice_source_storage!(db)

  defp table_columns(db, name) do
    {:ok, rows} = DB.query(db, "PRAGMA table_info(#{name})")
    Enum.map(rows, fn [_cid, column | _] -> column end)
  end

  defp owned_activation_objects(db) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT name FROM sqlite_master
        WHERE name IN (
          'supervision_entitlements',
          'supervision_progress_absorptions',
          'supervision_liveness_sidecar',
          'wake_cancellations',
          'supervision_liveness_epoch',
          'supervision_progress_assignment',
          'supervision_liveness_assignment',
          'supervision_liveness_pending_controller',
          'supervision_liveness_retirement_dedupe',
          'wakes_cancellation_state',
          'wake_cancellations_pending_insert',
          'wakes_typed_cancellation_required',
          'supervision_liveness_retirement_immutable_update',
          'supervision_liveness_retirement_immutable_delete',
          'supervision_liveness_migrations',
          'supervision_liveness_receipt_state',
          'supervision_liveness_receipts',
          'supervision_liveness_receipts_assignment',
          'supervision_liveness_checkpoint_bindings',
          'supervision_checkpoint_binding_insert_coherent',
          'supervision_liveness_sidecar_insert_coherent',
          'supervision_pending_controller_sidecar_update',
          'supervision_pending_controller_sidecar_delete',
          'supervision_pending_controller_wake_identity_immutable',
          'supervision_lineage_fire_requires_sidecar',
          'supervision_fired_lineage_sidecar_required_delete',
          'supervision_fired_lineage_sidecar_identity_immutable',
          'supervision_fired_lineage_turn_immutable_update',
          'supervision_fired_lineage_turn_immutable_delete'
        )
        ORDER BY name
        """
      )

    List.flatten(rows)
  end

  defp drop_liveness_activation(db) do
    Tightbeam.SchemaShapeRuntimeFixture.downgrade_supervision_recorded_state!(db)

    :ok =
      DB.execute(db, """
      DROP TRIGGER IF EXISTS supervision_liveness_retirement_immutable_delete;
      DROP TRIGGER IF EXISTS supervision_liveness_retirement_immutable_update;
      DROP TRIGGER IF EXISTS supervision_pending_controller_wake_identity_immutable;
      DROP TRIGGER IF EXISTS supervision_pending_controller_sidecar_delete;
      DROP TRIGGER IF EXISTS supervision_pending_controller_sidecar_update;
      DROP TRIGGER IF EXISTS supervision_liveness_sidecar_insert_coherent;
      DROP TRIGGER IF EXISTS supervision_checkpoint_binding_insert_coherent;
      DROP TRIGGER IF EXISTS supervision_fired_lineage_turn_immutable_delete;
      DROP TRIGGER IF EXISTS supervision_fired_lineage_turn_immutable_update;
      DROP TRIGGER IF EXISTS supervision_fired_lineage_sidecar_identity_immutable;
      DROP TRIGGER IF EXISTS supervision_fired_lineage_sidecar_required_delete;
      DROP TRIGGER IF EXISTS supervision_lineage_fire_requires_sidecar;
      DROP TRIGGER IF EXISTS wakes_typed_cancellation_required;
      DROP TRIGGER IF EXISTS wake_cancellations_pending_insert;
      DROP TABLE IF EXISTS wake_cancellations;
      DROP TABLE IF EXISTS supervision_liveness_sidecar;
      DROP TABLE IF EXISTS supervision_progress_absorptions;
      DROP TABLE IF EXISTS supervision_liveness_receipt_state;
      DROP TABLE IF EXISTS supervision_liveness_receipts;
      DROP TABLE IF EXISTS supervision_liveness_checkpoint_bindings;
      DROP TABLE IF EXISTS supervision_entitlements;
      DROP TABLE IF EXISTS supervision_liveness_epoch;
      DROP INDEX IF EXISTS row_reaction_receipt_candidates;
      DROP TABLE IF EXISTS row_reaction_actions;
      DROP TABLE IF EXISTS row_reaction_events;
      DROP TABLE IF EXISTS row_reaction_cutovers;
      DROP TABLE IF EXISTS supervision_liveness_migrations;
      DROP INDEX IF EXISTS wakes_cancellation_state;
      DROP TABLE IF EXISTS effort_holder_activity_cancellation_epoch;
      """)
  end
end
