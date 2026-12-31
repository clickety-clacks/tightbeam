defmodule Tightbeam.Assignments do
  @moduledoc "Assignments and their attests."

  require Logger

  alias Tightbeam.DB
  alias Tightbeam.DB.{CaptureStage, Txn}

  alias Tightbeam.{
    AggregateList,
    AttestEvidence,
    ConditionFacts,
    Dispatch,
    Escalation,
    EventLog,
    Mementos,
    Org,
    Projection,
    RailRemedy,
    RecordFyis,
    Rules,
    Supervision,
    Wakes,
    WorkItemSummary
  }

  @doc false
  def move_current_opener_in_txn(txn, id, from, to) do
    Txn.q(
      txn,
      """
      UPDATE assignments SET currentOpenerSessionKey=?2
      WHERE id=?1 AND state='open' AND COALESCE(currentOpenerSessionKey,openedBySession)=?3
      """,
      [id, to, from]
    )

    if Txn.changes(txn) == 1 do
      Tightbeam.Firehose.Publisher.assignment_participants_in_txn(txn, id)
      Escalation.move_assignment_expecter_in_txn(txn, id, from, to)
      true
    else
      false
    end
  end

  @doc false
  def transfer_current_custody_in_txn(txn, holders, openers, from, to) do
    moves = [
      {holders, "holderKey=?3", "holderKey"},
      {openers, "COALESCE(currentOpenerSessionKey,openedBySession)=?3", "currentOpenerSessionKey"}
    ]

    changed =
      Enum.all?(moves, fn {ids, predicate, column} ->
        Enum.all?(ids, fn id ->
          Txn.q(
            txn,
            "UPDATE assignments SET #{column}=?2 WHERE id=?1 AND #{predicate} AND state='open'",
            [id, to, from]
          )

          Txn.changes(txn) == 1
        end)
      end)

    if changed do
      Enum.each(
        Enum.uniq(holders ++ openers),
        &Tightbeam.Firehose.Publisher.assignment_participants_in_txn(txn, &1)
      )
    end

    changed
  end

  @effect_kinds ~w(code policy release live_mutation evidence review coordination)
  @effect_kind_sql Enum.map_join(@effect_kinds, ", ", &"'#{&1}'")
  @completion_blocking_verdict_kinds ~w(blocked waiting)
  @completion_state_verdict_kinds @completion_blocking_verdict_kinds ++ ["cleared"]
  @review_conclusion_verdict_kinds ~w(reviewed-clean changes-requested)
  @plan_verdicts @review_conclusion_verdict_kinds ++ ~w(verified verification-failed)
  @release_fact_match_predicate "releaseFactKind=?1 AND releaseFactScope=?2 AND releaseFactPrincipalRef IN (?3, ?4)"

  defmodule TransitionRace do
    @moduledoc false
    defexception message: "assignment closed"
  end

  defmodule TerminalNotificationRefused do
    @moduledoc false
    defexception [:code, :message]
  end

  defmodule UnknownReviewTarget do
    @moduledoc false
    defexception [:assignment_id]

    @impl true
    def message(%__MODULE__{assignment_id: id}), do: "unknown review target: #{id}"
  end

  @assignments_ddl """
  CREATE TABLE IF NOT EXISTS assignments (
    id TEXT PRIMARY KEY,
    subject TEXT NOT NULL CHECK(length(subject) BETWEEN 1 AND 2000 AND length(trim(subject)) >= 1),
    holderKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    holderRole TEXT NULL,
    holderFallback INTEGER NOT NULL DEFAULT 0 CHECK(holderFallback IN (0, 1)),
    openedByUser TEXT NULL,
    openedBySession TEXT NULL,
    openedAt INTEGER NOT NULL,
    state TEXT NOT NULL DEFAULT 'open' CHECK(state IN ('open', 'closed')),
    outcome TEXT NULL CHECK(outcome IN ('completed', 'surrendered', 'revoked')),
    closedAt INTEGER NULL,
    closedByUser TEXT NULL,
    closedBySession TEXT NULL,
    closingAttestId TEXT NULL REFERENCES attests(id),
    workItemId TEXT NULL REFERENCES work_items(id),
    reviewsAssignmentId TEXT NULL REFERENCES assignments(id),
    holderHarness TEXT NULL,
    holderProvider TEXT NULL,
    CHECK(holderRole IS NOT NULL OR holderFallback = 0),
    CHECK((openedByUser IS NOT NULL) != (openedBySession IS NOT NULL)),
    CHECK(
      (state = 'open' AND outcome IS NULL AND closedAt IS NULL AND
       closedByUser IS NULL AND closedBySession IS NULL AND closingAttestId IS NULL)
      OR
      (state = 'closed' AND outcome IS NOT NULL AND closedAt IS NOT NULL AND
       ((closedByUser IS NOT NULL) != (closedBySession IS NOT NULL)))
    ),
    CHECK(outcome NOT IN ('completed', 'surrendered') OR closingAttestId IS NOT NULL),
    CHECK(outcome != 'revoked' OR closingAttestId IS NULL)
  )
  """

  # Inactive, transaction-only preparation for the R1-to-process-actor rebuild.
  # Baseline DDL and the R1 ALTER remain unchanged; no startup caller is installed.
  @r1_process_columns "id,subject,holderKey,holderRole,holderFallback,openedByUser,openedBySession," <>
                        "openedAt,state,outcome,closedAt,closedByUser,closedBySession,closingAttestId," <>
                        "workItemId,reviewsAssignmentId,holderHarness,holderProvider,reminderState"
  @r1_process_ddl """
  CREATE TABLE assignments (
    id TEXT PRIMARY KEY,
    subject TEXT NOT NULL CHECK(length(subject) BETWEEN 1 AND 2000 AND length(trim(subject)) >= 1),
    holderKey TEXT NOT NULL REFERENCES sessions(sessionKey),
    holderRole TEXT NULL,
    holderFallback INTEGER NOT NULL DEFAULT 0 CHECK(holderFallback IN (0, 1)),
    openedByUser TEXT NULL,
    openedBySession TEXT NULL,
    openedAt INTEGER NOT NULL,
    state TEXT NOT NULL DEFAULT 'open' CHECK(state IN ('open', 'closed')),
    outcome TEXT NULL CHECK(outcome IN ('completed', 'surrendered', 'revoked')),
    closedAt INTEGER NULL,
    closedByUser TEXT NULL,
    closedBySession TEXT NULL,
    closedByProcess TEXT NULL CHECK(closedByProcess IS NULL OR closedByProcess = 'process:tightbeam'),
    closingAttestId TEXT NULL REFERENCES attests(id),
    workItemId TEXT NULL REFERENCES work_items(id),
    reviewsAssignmentId TEXT NULL REFERENCES assignments(id),
    holderHarness TEXT NULL,
    holderProvider TEXT NULL,
    reminderState TEXT NULL,
    CHECK(holderRole IS NOT NULL OR holderFallback = 0),
    CHECK((openedByUser IS NOT NULL) != (openedBySession IS NOT NULL)),
    CHECK(
      (state = 'open' AND outcome IS NULL AND closedAt IS NULL AND
       closedByUser IS NULL AND closedBySession IS NULL AND closedByProcess IS NULL AND closingAttestId IS NULL)
      OR
      (state = 'closed' AND outcome IS NOT NULL AND closedAt IS NOT NULL AND
       ((closedByUser IS NOT NULL) + (closedBySession IS NOT NULL) + (closedByProcess IS NOT NULL) = 1))
    ),
    CHECK(closedByProcess IS NULL OR outcome = 'revoked'),
    CHECK(outcome NOT IN ('completed', 'surrendered') OR closingAttestId IS NOT NULL),
    CHECK(outcome != 'revoked' OR closingAttestId IS NULL)
  )
  """

  @doc false
  def rebuild_r1_process_close_in_txn(%Txn{} = txn) do
    previous_fk_violations =
      Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(assignments))

    # The caller owns the exact predecessor and transaction. These settings
    # prevent SQLite from rewriting incoming references during the rename.
    unless Txn.q(txn, "PRAGMA foreign_keys") == [[0]] and
             Txn.q(txn, "PRAGMA legacy_alter_table") == [[1]],
           do:
             raise(
               ArgumentError,
               "R1 rebuild requires foreign_keys OFF and legacy_alter_table ON"
             )

    # Resolve every required column before the first write; never fill a missing
    # reminderState with NULL or infer a legacy upgrade from an incomplete shape.
    Txn.q(txn, "SELECT #{@r1_process_columns} FROM assignments LIMIT 0")

    objects =
      Txn.q(txn, """
      SELECT sql FROM sqlite_schema
      WHERE tbl_name='assignments' AND type IN ('index','trigger') AND sql IS NOT NULL
      ORDER BY type,name
      """)

    Txn.exec(txn, "ALTER TABLE assignments RENAME TO assignments_before_process_actor")
    Txn.exec(txn, @r1_process_ddl)

    Txn.exec(txn, """
    INSERT INTO assignments (#{@r1_process_columns})
    SELECT #{@r1_process_columns} FROM assignments_before_process_actor
    """)

    Txn.exec(txn, "DROP TABLE assignments_before_process_actor")
    Enum.each(objects, fn [sql] -> :ok = Txn.exec(txn, sql) end)

    unless Tightbeam.Schema.migration_foreign_keys_in_txn(txn, ~w(assignments)) --
             previous_fk_violations == [],
           do: raise(ArgumentError, "R1 rebuild foreign key violation")

    :ok
  end

  # Reopening clears the close fields on `assignments`, so the prior close must
  # move to an append-only row in the same transaction. The assignment CHECK
  # keeps open and closed rows distinct; this table keeps both facts durable.
  @reopenings_ddl """
  CREATE TABLE IF NOT EXISTS assignment_reopenings (
    id                   INTEGER PRIMARY KEY AUTOINCREMENT,
    assignmentId         TEXT    NOT NULL REFERENCES assignments(id),
    ts                   INTEGER NOT NULL,
    reopenedByUser       TEXT    NULL REFERENCES users(userId),
    reopenedBySession    TEXT    NULL REFERENCES sessions(sessionKey),
    reason               TEXT    NOT NULL
      CHECK(length(trim(reason)) BETWEEN 1 AND 2000),
    priorOutcome         TEXT    NOT NULL
      CHECK(priorOutcome IN ('completed', 'surrendered', 'revoked')),
    priorClosedAt        INTEGER NOT NULL,
    priorClosedByUser    TEXT    NULL,
    priorClosedBySession TEXT    NULL,
    priorClosedByProcess TEXT    NULL CHECK(priorClosedByProcess IS NULL OR priorClosedByProcess = 'process:tightbeam'),
    priorClosingAttestId TEXT    NULL REFERENCES attests(id),
    CHECK((reopenedByUser IS NOT NULL) != (reopenedBySession IS NOT NULL))
  );
  CREATE INDEX IF NOT EXISTS assignment_reopenings_assignment
    ON assignment_reopenings (assignmentId, id);
  """

  @revocations_table_ddl """
  CREATE TABLE IF NOT EXISTS assignment_revocations (
    id TEXT PRIMARY KEY,
    assignmentId TEXT NOT NULL REFERENCES assignments(id),
    revokedAt INTEGER NOT NULL,
    revokedByUser TEXT NULL REFERENCES users(userId),
    revokedBySession TEXT NULL REFERENCES sessions(sessionKey),
    revokedByProcess TEXT NULL CHECK(revokedByProcess IS NULL OR revokedByProcess = 'process:tightbeam'),
    -- Match String.trim/1's Unicode whitespace contract. SQLite's one-argument
    -- trim only removes ASCII spaces, so a tab-only reason would otherwise be
    -- a durable but content-free revocation motive.
    reason TEXT NOT NULL CHECK(
      length(reason) BETWEEN 1 AND 2000
      AND length(trim(reason,
        char(9) || char(10) || char(11) || char(12) || char(13) || ' ' ||
        char(133) || char(160) || char(5760) ||
        char(8192) || char(8193) || char(8194) || char(8195) || char(8196) ||
        char(8197) || char(8198) || char(8199) || char(8200) || char(8201) ||
        char(8202) || char(8232) || char(8233) || char(8239) || char(8287) ||
        char(12288)
      )) >= 1
    ),
    CHECK((revokedByUser IS NOT NULL) + (revokedBySession IS NOT NULL) + (revokedByProcess IS NOT NULL) = 1),
    CHECK(revokedByProcess IS NULL OR reason = 'holder session retired')
  )
  """

  @revocations_index_ddl """
  CREATE INDEX IF NOT EXISTS assignment_revocations_assignment
    ON assignment_revocations (assignmentId, revokedAt, id)
  """

  @revocation_generations_ddl """
  CREATE TABLE IF NOT EXISTS assignment_revocation_generations (
    revocationId TEXT PRIMARY KEY REFERENCES assignment_revocations(id),
    assignmentId TEXT NOT NULL REFERENCES assignments(id),
    reopeningId INTEGER NULL REFERENCES assignment_reopenings(id)
  );
  CREATE UNIQUE INDEX IF NOT EXISTS assignment_revocation_generation_initial
    ON assignment_revocation_generations (assignmentId)
    WHERE reopeningId IS NULL;
  CREATE UNIQUE INDEX IF NOT EXISTS assignment_revocation_generation_reopened
    ON assignment_revocation_generations (assignmentId, reopeningId)
    WHERE reopeningId IS NOT NULL;
  """

  @revocation_trigger_ddl """
  CREATE TRIGGER IF NOT EXISTS assignments_revocation_reason_required
  BEFORE UPDATE OF state, outcome, closedAt, closedByUser, closedBySession, closedByProcess ON assignments
  WHEN NEW.state = 'closed' AND NEW.outcome = 'revoked'
    AND NOT EXISTS (
      SELECT 1 FROM assignment_revocation_generations g
      JOIN assignment_revocations r ON r.id = g.revocationId
      WHERE g.assignmentId = NEW.id
        AND g.reopeningId IS (
          SELECT reopening.id FROM assignment_reopenings reopening
          WHERE reopening.assignmentId = NEW.id
          ORDER BY reopening.id DESC LIMIT 1
        )
        AND r.revokedAt = NEW.closedAt
        AND r.revokedByUser IS NEW.closedByUser
        AND r.revokedBySession IS NEW.closedBySession
        AND r.revokedByProcess IS NEW.closedByProcess
    )
  BEGIN
    SELECT RAISE(ABORT, 'revoked assignment requires revocation provenance');
  END;

  CREATE TRIGGER IF NOT EXISTS assignments_revocation_reason_required_insert
  BEFORE INSERT ON assignments
  WHEN NEW.state = 'closed' AND NEW.outcome = 'revoked'
    AND NOT EXISTS (
      SELECT 1 FROM assignment_revocation_generations g
      JOIN assignment_revocations r ON r.id = g.revocationId
      WHERE g.assignmentId = NEW.id
        AND g.reopeningId IS (
          SELECT reopening.id FROM assignment_reopenings reopening
          WHERE reopening.assignmentId = NEW.id
          ORDER BY reopening.id DESC LIMIT 1
        )
        AND r.revokedAt = NEW.closedAt
        AND r.revokedByUser IS NEW.closedByUser
        AND r.revokedBySession IS NEW.closedBySession
        AND r.revokedByProcess IS NEW.closedByProcess
    )
  BEGIN
    SELECT RAISE(ABORT, 'revoked assignment requires revocation provenance');
  END;

  CREATE TRIGGER IF NOT EXISTS assignment_revocations_immutable_update
  BEFORE UPDATE ON assignment_revocations
  BEGIN
    SELECT RAISE(ABORT, 'revocation provenance is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS assignment_revocations_immutable_delete
  BEFORE DELETE ON assignment_revocations
  BEGIN
    SELECT RAISE(ABORT, 'revocation provenance is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS assignment_revocation_generations_match_provenance
  BEFORE INSERT ON assignment_revocation_generations
  WHEN NOT EXISTS (
    SELECT 1 FROM assignment_revocations r
    WHERE r.id = NEW.revocationId AND r.assignmentId = NEW.assignmentId
  ) OR NEW.reopeningId IS NOT (
    SELECT reopening.id FROM assignment_reopenings reopening
    WHERE reopening.assignmentId = NEW.assignmentId
    ORDER BY reopening.id DESC LIMIT 1
  )
  BEGIN
    SELECT RAISE(ABORT, 'revocation generation requires current matching provenance');
  END;

  CREATE TRIGGER IF NOT EXISTS assignment_revocation_generations_immutable_update
  BEFORE UPDATE ON assignment_revocation_generations
  BEGIN
    SELECT RAISE(ABORT, 'revocation generation is immutable');
  END;

  CREATE TRIGGER IF NOT EXISTS assignment_revocation_generations_immutable_delete
  BEFORE DELETE ON assignment_revocation_generations
  BEGIN
    SELECT RAISE(ABORT, 'revocation generation is immutable');
  END;
  """

  defp install_revocation_tables_in_txn(txn) do
    :ok = Txn.exec(txn, @revocations_table_ddl)
    :ok = Txn.exec(txn, @revocations_index_ddl)
    :ok = Txn.exec(txn, @revocation_generations_ddl)
  end

  defp install_revocation_schema_in_txn(txn) do
    :ok = install_revocation_tables_in_txn(txn)
    :ok = Txn.exec(txn, @revocation_trigger_ddl)
  end

  @doc false
  def migrate_revocation_generations_in_txn(%Txn{} = txn) do
    :ok = rebuild_r1_process_close_in_txn(txn)
    # Historical upgrades reach this step before ensure_schema/1 installs the
    # reviewed reopening audit table. Reuse its exact DDL before the FK/query.
    :ok = Txn.exec(txn, @reopenings_ddl)
    # Existing historical audit tables retain every row and gain only the
    # nullable process actor field; absent tables already have this column.
    unless Enum.any?(Txn.q(txn, "PRAGMA table_info(assignment_reopenings)"), fn row ->
             Enum.at(row, 1) == "priorClosedByProcess"
           end) do
      Txn.q(txn, """
      ALTER TABLE assignment_reopenings ADD COLUMN priorClosedByProcess TEXT NULL
        CHECK(priorClosedByProcess IS NULL OR priorClosedByProcess = 'process:tightbeam')
      """)
    end

    :ok = install_revocation_tables_in_txn(txn)
    # This exact 019 predecessor has no provenance table. Preserve the recorded
    # close tuple and use only the contract's explicit historical sentinel.
    Txn.q(txn, """
    INSERT INTO assignment_revocations
      (id, assignmentId, revokedAt, revokedByUser, revokedBySession, reason)
    SELECT 'legacy:' || id || ':' || closedAt, id, closedAt, closedByUser,
      closedBySession, 'legacy_unknown'
    FROM assignments WHERE state = 'closed' AND outcome = 'revoked'
    """)

    Txn.q(txn, """
    INSERT INTO assignment_revocation_generations (revocationId, assignmentId, reopeningId)
    SELECT r.id, a.id,
      (SELECT reopening.id FROM assignment_reopenings reopening
       WHERE reopening.assignmentId = a.id ORDER BY reopening.id DESC LIMIT 1)
    FROM assignments a JOIN assignment_revocations r ON r.assignmentId = a.id
    WHERE a.state = 'closed' AND a.outcome = 'revoked'
      AND r.revokedAt IS a.closedAt AND r.revokedByUser IS a.closedByUser
      AND r.revokedBySession IS a.closedBySession
    """)

    :ok = Txn.exec(txn, @revocation_trigger_ddl)
  end

  @attests_ddl """
  CREATE TABLE IF NOT EXISTS attests (
    id TEXT PRIMARY KEY,
    assignmentId TEXT NOT NULL REFERENCES assignments(id),
    kind TEXT NOT NULL CHECK(kind IN ('progress', 'completion', 'surrender', 'cannot-proceed', 'verdict')),
    verdictKind TEXT NULL,
    note TEXT NULL CHECK(note IS NULL OR length(trim(note)) BETWEEN 1 AND 2000),
    bySession TEXT NULL REFERENCES sessions(sessionKey),
    byUser TEXT NULL REFERENCES users(userId),
    producer TEXT NULL,
    producerCommand TEXT NULL,
    byHarness TEXT NULL,
    byProvider TEXT NULL,
    commitRefs TEXT NULL,
    artifactId TEXT NULL REFERENCES artifacts(artifactId),
    contentSha256 TEXT NULL,
    waitId TEXT NULL REFERENCES wakes(wakeId),
    ts INTEGER NOT NULL,
    CHECK(
      (kind IN ('progress', 'completion', 'surrender', 'cannot-proceed') AND bySession IS NOT NULL AND
       byUser IS NULL AND verdictKind IS NULL)
      OR
      (kind = 'verdict' AND verdictKind IS NOT NULL AND
       ((bySession IS NOT NULL) != (byUser IS NOT NULL)))
    ),
    CHECK(producer IS NULL OR kind = 'verdict'),
    CHECK(producerCommand IS NULL OR producer IS NOT NULL),
    CHECK(byHarness IS NULL OR kind = 'verdict'),
    CHECK(byProvider IS NULL OR kind = 'verdict'),
    CHECK((artifactId IS NULL) = (contentSha256 IS NULL)),
    CHECK(artifactId IS NULL OR kind = 'verdict')
  )
  """

  @pre_cannot_proceed_attests_ddl @attests_ddl
                                  |> String.replace(
                                    "kind IN ('progress', 'completion', 'surrender', 'cannot-proceed', 'verdict')",
                                    "kind IN ('progress', 'completion', 'surrender', 'verdict')",
                                    global: false
                                  )
                                  |> String.replace(
                                    "kind IN ('progress', 'completion', 'surrender', 'cannot-proceed')",
                                    "kind IN ('progress', 'completion', 'surrender')",
                                    global: false
                                  )

  @cannot_proceed_ddl """
  CREATE TABLE IF NOT EXISTS assignment_cannot_proceed (
    id TEXT PRIMARY KEY,
    assignmentId TEXT NOT NULL REFERENCES assignments(id),
    attestId TEXT NOT NULL UNIQUE REFERENCES attests(id),
    decisionRequestId TEXT NOT NULL UNIQUE,
    decisionWakeId TEXT NOT NULL UNIQUE REFERENCES wakes(wakeId),
    openerRef TEXT NOT NULL,
    disposerRef TEXT NOT NULL,
    reason TEXT NOT NULL CHECK(length(trim(reason)) BETWEEN 1 AND 2000),
    releaseFactKind TEXT NULL,
    releaseFactScope TEXT NULL,
    releaseFactPrincipalRef TEXT NULL,
    state TEXT NOT NULL CHECK(state IN ('standing', 'settled')),
    createdAt INTEGER NOT NULL,
    settledAt INTEGER NULL,
    settlementKind TEXT NULL CHECK(settlementKind IN ('release-fact', 'disposed')),
    settlementFactId INTEGER NULL REFERENCES condition_facts(id),
    settledBy TEXT NULL,
    CHECK(
      (releaseFactKind IS NULL AND releaseFactScope IS NULL AND releaseFactPrincipalRef IS NULL)
      OR
      (releaseFactKind IS NOT NULL AND releaseFactScope IS NOT NULL AND
       releaseFactPrincipalRef IS NOT NULL)
    ),
    CHECK(
      (state = 'standing' AND settledAt IS NULL AND settlementKind IS NULL AND
       settlementFactId IS NULL AND settledBy IS NULL)
      OR
      (state = 'settled' AND settledAt IS NOT NULL AND settlementKind IS NOT NULL AND
       settledBy IS NOT NULL)
    )
  );
  CREATE UNIQUE INDEX IF NOT EXISTS assignment_cannot_proceed_standing
    ON assignment_cannot_proceed(assignmentId) WHERE state='standing';
  CREATE INDEX IF NOT EXISTS assignment_cannot_proceed_release
    ON assignment_cannot_proceed(releaseFactKind, releaseFactScope, releaseFactPrincipalRef)
    WHERE state='standing' AND releaseFactKind IS NOT NULL;
  """

  @assignment_files_ddl """
  CREATE TABLE IF NOT EXISTS assignment_files (
    assignmentId TEXT NOT NULL REFERENCES assignments(id),
    path TEXT NOT NULL,
    PRIMARY KEY (assignmentId, path)
  );
  CREATE INDEX IF NOT EXISTS assignment_files_path ON assignment_files(path)
  """

  @assignment_effects_ddl """
  CREATE TABLE IF NOT EXISTS assignment_effects (
    assignmentId TEXT PRIMARY KEY REFERENCES assignments(id),
    effectKind TEXT NOT NULL CHECK(effectKind IN (#{@effect_kind_sql}))
  )
  """

  @assignment_priorities_ddl """
  CREATE TABLE IF NOT EXISTS assignment_priorities (
    assignmentId TEXT PRIMARY KEY REFERENCES assignments(id),
    priority INTEGER NOT NULL
  )
  """

  @interruptions_ddl """
  CREATE TABLE IF NOT EXISTS assignment_interruptions (
    assignmentId TEXT PRIMARY KEY REFERENCES assignments(id),
    sessionKey   TEXT NOT NULL REFERENCES sessions(sessionKey),
    reason       TEXT NOT NULL CHECK(reason = 'interrupted-by-retire'),
    ts           INTEGER NOT NULL
  );
  """

  @doc "Create the assignment/attest schema."
  @spec ensure_schema(DB.server()) :: :ok
  def ensure_schema(db \\ Tightbeam.DB) do
    # The circular terminal reference requires creating assignments first;
    # SQLite permits the referenced table to arrive in the following DDL.
    :ok = DB.execute(db, @assignments_ddl)
    :ok = DB.execute(db, @attests_ddl)
    :ok = DB.execute(db, @cannot_proceed_ddl)
    :ok = DB.execute(db, @assignment_files_ddl)
    :ok = DB.execute(db, @assignment_effects_ddl)
    :ok = DB.execute(db, @assignment_priorities_ddl)
    :ok = DB.execute(db, @interruptions_ddl)
    Tightbeam.EffortCheckin.ensure_schema(db)
  end

  @doc false
  def ensure_pre_cannot_proceed_schema(db) do
    :ok = DB.execute(db, @assignments_ddl)
    :ok = DB.execute(db, @pre_cannot_proceed_attests_ddl)
    :ok = DB.execute(db, @assignment_files_ddl)
    :ok = DB.execute(db, @assignment_effects_ddl)
    :ok = DB.execute(db, @assignment_priorities_ddl)
    :ok = DB.execute(db, @interruptions_ddl)
    Tightbeam.EffortCheckin.ensure_schema(db)
  end

  @doc false
  def migrate_cannot_proceed_v1_in_txn(%Txn{} = txn) do
    unless Txn.q(txn, "PRAGMA foreign_keys") == [[0]] and
             Txn.q(txn, "PRAGMA legacy_alter_table") == [[1]],
           do:
             raise(
               ArgumentError,
               "cannot-proceed migration requires foreign_keys OFF and legacy_alter_table ON"
             )

    migrated_attests_ddl =
      String.replace(
        @attests_ddl,
        "CREATE TABLE IF NOT EXISTS attests",
        "CREATE TABLE attests_cannot_proceed_v1",
        global: false
      )

    columns =
      "id,assignmentId,kind,verdictKind,note,bySession,byUser,producer," <>
        "producerCommand,byHarness,byProvider,commitRefs,artifactId,contentSha256,waitId,ts"

    [[before_count]] = Txn.q(txn, "SELECT count(*) FROM attests")
    :ok = Txn.exec(txn, migrated_attests_ddl)

    :ok =
      Txn.exec(
        txn,
        "INSERT INTO attests_cannot_proceed_v1 (#{columns}) SELECT #{columns} FROM attests"
      )

    [[^before_count]] = Txn.q(txn, "SELECT count(*) FROM attests_cannot_proceed_v1")
    :ok = Txn.exec(txn, "DROP TABLE attests")
    :ok = Txn.exec(txn, "ALTER TABLE attests_cannot_proceed_v1 RENAME TO attests")
    :ok = Txn.exec(txn, @cannot_proceed_ddl)
    :ok
  end

  @doc "Revoke open assignments held by a retiring session, except those with a standing blocker."
  @spec interrupt_for_retire_in_txn(Txn.t(), String.t(), String.t(), String.t()) :: [map()]
  def interrupt_for_retire_in_txn(%Txn{} = txn, session_key, owner_user_id, principal)
      when is_binary(principal) and principal != "" do
    assignments =
      Txn.q(
        txn,
        """
        SELECT a.id, EXISTS(SELECT 1 FROM attests f WHERE f.assignmentId=a.id), a.workItemId
        FROM assignments a
        WHERE a.holderKey=?1 AND a.state='open'
          AND NOT EXISTS (
            SELECT 1 FROM assignment_cannot_proceed cp
            WHERE cp.assignmentId=a.id AND cp.state='standing'
          )
        ORDER BY a.openedAt, a.id
        """,
        [session_key]
      )
      |> Enum.map(fn [id, has_attests, work_item_id] ->
        %{
          assignment_id: id,
          from_state: if(has_attests == 1, do: "active", else: "open"),
          work_item_id: work_item_id
        }
      end)

    Enum.each(assignments, fn %{assignment_id: assignment_id, work_item_id: work_item_id} ->
      {revoked_by_user, revoked_by_session, revoked_by_process} =
        actor = retirement_provenance_actor(txn, principal, owner_user_id)

      coverage_principal =
        cond do
          is_binary(revoked_by_user) -> {:user, revoked_by_user}
          is_binary(revoked_by_session) -> {:session, revoked_by_session}
          is_binary(revoked_by_process) -> {:process, revoked_by_process}
          true -> {:process, principal}
        end

      revoke_open_assignment_in_txn(txn, assignment_id, work_item_id, %{
        actor: actor,
        reason: "holder session retired",
        coverage: %{principal: coverage_principal, retiring_session: session_key},
        requester: "tightbeam:retirement",
        settle_blocker_as: nil,
        retirement: {session_key, "[assignment interrupted by retire: #{assignment_id}]"}
      })

      DB.record_row_commit(txn, %{
        verb: "retire",
        domain: "assignment",
        row_id: assignment_id,
        owner_user_id: owner_user_id,
        principal: principal,
        bindings: %{assignmentId: assignment_id, workItemId: work_item_id},
        fields: %{
          state: %{old: "open", new: "closed"},
          outcome: %{old: nil, new: "revoked"}
        }
      })

      Tightbeam.Firehose.Publisher.assignment_changed_in_txn(
        txn,
        assignment_id,
        work_item_id,
        session_key
      )

      Tightbeam.Firehose.Publisher.breathing_changed_in_txn(
        txn,
        assignment_id,
        work_item_id,
        session_key
      )
    end)

    assignments
  end

  def interrupt_for_retire_in_txn(%Txn{}, _session_key, _owner_user_id, _principal) do
    raise ArgumentError, "retirement interruption requires a durable principal"
  end

  @doc "Count open assignments pinned to a holder session."
  @spec open_count(DB.server(), String.t()) :: non_neg_integer()
  def open_count(db, session_key) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT count(*) FROM assignments WHERE holderKey = ?1 AND state = 'open'", [
        session_key
      ])

    count
  end

  @doc "Return the oldest open assignment held by a session."
  @spec oldest_open(DB.server(), String.t()) :: map() | nil
  def oldest_open(db, session_key) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT #{columns()} FROM assignments WHERE holderKey = ?1 AND state = 'open' ORDER BY openedAt ASC, id ASC LIMIT 1",
        [session_key]
      )

    case rows do
      [row] -> assignment(row) |> then(&Mementos.attach(db, "assignment", &1))
      [] -> nil
    end
  end

  @doc false
  def cannot_proceed_standing_in_txn?(%Txn{} = txn, assignment_id) do
    Txn.q(
      txn,
      "SELECT 1 FROM assignment_cannot_proceed WHERE assignmentId=?1 AND state='standing' LIMIT 1",
      [assignment_id]
    ) != []
  end

  defp latest_completion_blocking_verdict_in_txn(txn, assignment_id) do
    case Txn.q(
           txn,
           """
           SELECT verdictKind, id
           FROM attests
           WHERE assignmentId=?1 AND kind='verdict' AND verdictKind IN (?2, ?3, ?4)
           ORDER BY ts DESC, rowid DESC
           LIMIT 1
           """,
           [assignment_id | @completion_state_verdict_kinds]
         ) do
      [[kind, attest_id]] when kind in @completion_blocking_verdict_kinds -> {kind, attest_id}
      _ -> nil
    end
  end

  @doc false
  def assert_retry_decision_in_txn!(%Txn{} = txn, wake_id, target \\ nil) do
    root = Tightbeam.NoticeAuthority.candidate_root(txn, wake_id)

    if root != wake_id and
         Txn.q(txn, "SELECT 1 FROM assignment_cannot_proceed WHERE decisionWakeId=?1", [root]) !=
           [] do
      authority = Tightbeam.NoticeAuthority.for_delivery!(txn, wake_id)

      rows =
        Txn.q(
          txn,
          """
          SELECT cp.state,a.state,cp.disposerRef,w.sessionKey,s.ownerUserId,s.state
          FROM assignment_cannot_proceed cp LEFT JOIN assignments a ON a.id=cp.assignmentId
          LEFT JOIN wakes w ON w.wakeId=?2 AND w.assignmentId=a.id
          LEFT JOIN sessions s ON s.sessionKey=w.sessionKey
          WHERE cp.decisionWakeId=?1
          """,
          [authority.root_wake_id, wake_id]
        )

      Enum.each(rows, fn [state, assignment_state, disposer, recipient, owner, session_state] ->
        unless state == "standing" and assignment_state == "open" and session_state == "active" and
                 is_binary(recipient) and is_binary(owner) and
                 target in [nil, recipient] and
                 (is_nil(disposer) or disposer == "session:" <> recipient or
                    (disposer == "user:" <> owner and recipient == Org.personal_session_key(owner))),
               do:
                 raise(DB.Error,
                   message: "notice_retry_authority_refused: decision disposer changed"
                 )
      end)
    end

    :ok
  end

  # Actual decision delivery may use a delegated source. Keep decisionWakeId
  # anchored to its authored root; no disposition or audit row is rewritten.
  @doc false
  def decision_conditions_for_delivery_in_txn(%Txn{} = txn, turn_seq) do
    Txn.q(
      txn,
      """
      SELECT d.sourceWakeId FROM (#{Tightbeam.NoticeBatcher.recorded_deliveries_sql()}) d
      JOIN wakes w ON w.wakeId=d.sourceWakeId JOIN turns t ON t.seq=d.turnSeq
      WHERE d.turnSeq=?1 AND w.sessionKey=t.sessionKey
      """,
      [turn_seq]
    )
    |> Enum.flat_map(fn [source] ->
      %{root_wake_id: candidate} = Tightbeam.NoticeAuthority.for_delivery!(txn, source)

      rows =
        Txn.q(
          txn,
          """
          SELECT cp.assignmentId,cp.decisionWakeId,cp.state,cp.disposerRef
          FROM assignment_cannot_proceed cp JOIN wakes w ON w.wakeId=cp.decisionWakeId
          WHERE cp.decisionWakeId=?1 AND w.assignmentId=cp.assignmentId
          """,
          [candidate]
        )

      rows
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc false
  def release_cannot_proceed_in_txn(%Txn{} = txn, fact) do
    rows =
      Txn.q(
        txn,
        """
        SELECT id, assignmentId, decisionRequestId, decisionWakeId
        FROM assignment_cannot_proceed
        WHERE state='standing' AND #{@release_fact_match_predicate}
        ORDER BY createdAt, id
        """,
        [fact.kind, fact.scope, fact.origin, release_principal_session_ref(txn, fact.origin)]
      )

    Enum.each(rows, fn [condition_id, assignment_id, request_id, wake_id] ->
      Txn.q(
        txn,
        """
        UPDATE assignment_cannot_proceed
        SET state='settled', settledAt=?2, settlementKind='release-fact',
            settlementFactId=?3, settledBy=?4
        WHERE id=?1 AND state='standing'
        """,
        [condition_id, fact.ts, fact.fact_id, fact.origin]
      )

      if Txn.changes(txn) == 1 do
        # Retract the active retry leaf under the clearing fact's provenance
        # before settling the linked request. Settling the request also clears
        # its stored notice, which would otherwise win first and hide the
        # source-owned condition clear.
        wake_id = Tightbeam.NoticeAuthority.current!(txn, wake_id)

        case Txn.q(txn, "SELECT state FROM wakes WHERE wakeId=?1", [wake_id]) do
          [["pending"]] ->
            # A block held past ladder end leaves no pending trigger (SN12(e)).
            trigger = optional_liveness_trigger(txn, {:assignment, assignment_id})

            true =
              Wakes.cancel_in_txn(txn, %{
                wake_id: wake_id,
                requester: %{kind: "process", id: "tightbeam:assignments"},
                reason_kind: "cannot_proceed_released",
                causal_source: %{kind: "condition_fact", id: to_string(fact.fact_id)},
                outcome: %{kind: "no_replacement", liveness_trigger: trigger}
              })

          [[state]] when state in ["fired", "canceled"] ->
            :ok
        end

        :ok =
          Escalation.settle_agent_request_in_txn(
            txn,
            request_id,
            "process:tightbeam",
            "cannot-proceed released by condition fact #{fact.fact_id}"
          )

        case fetch_assignment(txn, assignment_id) do
          %{holderKey: holder} ->
            append_substrate(
              txn,
              holder,
              "[cannot-proceed released: #{assignment_id} by #{fact.kind}/#{fact.scope}]"
            )

            schedule_release_continuation_in_txn(txn, assignment_id, holder, fact)

          nil ->
            :ok
        end
      end
    end)

    :ok
  end

  defp schedule_release_continuation_in_txn(txn, assignment_id, holder, fact) do
    recipient =
      case Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1 AND state='active'", [
             holder
           ]) do
        [[owner]] ->
          {:ok,
           %{
             session_key: holder,
             owner_user_id: owner,
             work_item_id: fetch_assignment(txn, assignment_id).workItemId
           }}

        _ ->
          Tightbeam.RailRemedy.review_notice_recipient_in_txn(txn, assignment_id)
      end

    case recipient do
      {:ok, recipient} ->
        if not Wakes.pending_fact_wait_in_txn?(txn, recipient.session_key, fact) do
          Wakes.schedule_in_txn(txn, %{
            session_key: recipient.session_key,
            owner_user_id: recipient.owner_user_id,
            work_item_id: recipient.work_item_id,
            assignment_id: assignment_id,
            origin: "process:tightbeam",
            prompt:
              "Cannot-proceed released for #{assignment_id} by #{fact.kind}/#{fact.scope}. " <>
                "Re-read the assignment and continue its work or arrange an active holder.",
            due_at: fact.ts,
            summon: true
          })
        end

      {:error, reason} ->
        Logger.warning(
          "cannot-proceed release notice for assignment #{assignment_id} undelivered: #{inspect(reason)}"
        )
    end

    :ok
  end

  @doc false
  def transfer_cannot_proceed_disposer_to_user_in_txn(
        %Txn{} = txn,
        assignment_id,
        user_id,
        cause_seq
      )
      when is_binary(assignment_id) and is_binary(user_id) do
    disposer_ref = "user:" <> user_id

    Txn.q(
      txn,
      "UPDATE assignment_cannot_proceed SET disposerRef=?2 WHERE assignmentId=?1 AND state='standing' AND disposerRef IS NOT ?2",
      [assignment_id, disposer_ref]
    )

    if Txn.changes(txn) == 1 do
      Tightbeam.WaitLinks.publish_source_change_in_txn(txn, nil, assignment_id)

      EventLog.lifecycle_in_txn(
        txn,
        "cannot_proceed_disposer_transferred",
        assignment_id,
        "disposer=#{disposer_ref} cause_seq=#{cause_seq}"
      )
    end

    :ok
  end

  def transfer_cannot_proceed_disposer_to_user_in_txn(
        %Txn{},
        _assignment_id,
        _user_id,
        _cause_seq
      ),
      do: :ok

  @doc false
  def transfer_cannot_proceed_disposer_to_session_in_txn(
        %Txn{} = txn,
        assignment_id,
        session_key,
        cause_seq,
        decision_wake_id
      )
      when is_binary(assignment_id) and is_binary(session_key) and is_binary(decision_wake_id) do
    %{root_wake_id: decision_wake_id} =
      Tightbeam.NoticeAuthority.for_delivery!(txn, decision_wake_id)

    disposer_ref = "session:" <> session_key

    Txn.q(
      txn,
      "UPDATE assignment_cannot_proceed SET disposerRef=?2 WHERE assignmentId=?1 AND decisionWakeId=?3 AND state='standing' AND disposerRef LIKE 'session:%' AND disposerRef IS NOT ?2",
      [assignment_id, disposer_ref, decision_wake_id]
    )

    if Txn.changes(txn) == 1 do
      Tightbeam.WaitLinks.publish_source_change_in_txn(txn, nil, assignment_id)

      EventLog.lifecycle_in_txn(
        txn,
        "cannot_proceed_disposer_transferred",
        assignment_id,
        "disposer=#{disposer_ref} cause_seq=#{cause_seq}"
      )
    end

    :ok
  end

  def transfer_cannot_proceed_disposer_to_session_in_txn(
        %Txn{},
        _assignment_id,
        _session_key,
        _cause_seq,
        _decision_wake_id
      ),
      do: :ok

  @doc false
  def transfer_retired_cannot_proceed_disposers_to_user_in_txn(%Txn{} = txn, user_id)
      when is_binary(user_id) do
    Txn.q(
      txn,
      "SELECT assignmentId, disposerRef FROM assignment_cannot_proceed WHERE state='standing' ORDER BY createdAt, id"
    )
    |> Enum.each(fn [assignment_id, disposer_ref] ->
      case disposer_ref do
        "session:" <> session_key ->
          case Txn.q(
                 txn,
                 "SELECT 1 FROM sessions WHERE sessionKey=?1 AND ownerUserId=?2 AND state='retired'",
                 [session_key, user_id]
               ) do
            [[1]] ->
              transfer_cannot_proceed_disposer_to_user_in_txn(
                txn,
                assignment_id,
                user_id,
                "user-alerted"
              )

            [] ->
              :ok
          end

        _other ->
          :ok
      end
    end)

    :ok
  end

  @doc "Count attest rows for an assignment."
  @spec attest_count(DB.server(), String.t()) :: non_neg_integer()
  def attest_count(db, assignment_id) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT count(*) FROM attests WHERE assignmentId = ?1", [assignment_id])

    count
  end

  @doc """
  List assignments using optional holder_key, holder_role, and state filters.

  Returns a partial response with omission metadata when a selected row cannot
  be enriched.
  """
  @spec list(DB.server(), map()) ::
          [map()] | %{assignments: [map()], partial: true, omissions: [map()]}
  def list(db, filters) do
    state = Map.get(filters, :state, "open")
    holder_key = Map.get(filters, :holder_key)
    holder_role = Map.get(filters, :holder_role)

    {clauses, params} =
      [
        {state != "all", "state", state},
        {not is_nil(holder_key), "holderKey", holder_key},
        {not is_nil(holder_role), "holderRole", holder_role}
      ]
      |> Enum.filter(&elem(&1, 0))
      |> Enum.with_index(1)
      |> Enum.map_reduce([], fn {{_present, column, value}, index}, values ->
        {"#{column} = ?#{index}", values ++ [value]}
      end)

    where = if clauses == [], do: "1 = 1", else: Enum.join(clauses, " AND ")

    {:ok, rows} =
      DB.query(
        db,
        "SELECT #{columns()} FROM assignments WHERE #{where} ORDER BY openedAt DESC, id DESC",
        params
      )

    assignments = Enum.map(rows, &assignment/1)
    ids = Enum.map(assignments, & &1.id)

    {:ok, file_rows} =
      DB.query(
        db,
        "SELECT assignmentId, path FROM assignment_files WHERE assignmentId IN (SELECT value FROM json_each(?1)) ORDER BY path",
        [JSON.encode!(ids)]
      )

    files = Enum.group_by(file_rows, &hd/1, &List.last/1)
    corrections = Tightbeam.AssignmentCommitRefCorrections.list_many_for_aggregate(db, ids)
    fyis = RecordFyis.list_many(db, "assignment", ids)

    assignments
    |> AggregateList.project(:assignment_id, fn assignment ->
      mementos = Mementos.attach_for_list(db, "assignment", assignment)
      refs = Map.get(corrections, assignment.id, [])
      failures = for {:error, field} <- [mementos | refs], uniq: true, do: field

      case {mementos, failures} do
        {{:ok, assignment}, []} ->
          assignment =
            assignment
            |> Map.put(:files, Map.get(files, assignment.id, []))
            |> Map.put(:commitRefCorrections, Enum.map(refs, fn {:ok, ref} -> ref end))

          case Map.get(fyis, assignment.id) do
            nil -> {:ok, assignment}
            fyi -> {:ok, Map.put(assignment, :fyi, fyi)}
          end

        {_, fields} ->
          {:omit, fields}
      end
    end)
    |> case do
      {items, []} -> items
      partial -> AggregateList.response(partial, :assignments)
    end
  end

  @doc "Return distinct verdict kinds filed against an assignment."
  @spec verdict_kinds(DB.server(), String.t()) :: [String.t()]
  def verdict_kinds(db, assignment_id) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT DISTINCT verdictKind FROM attests WHERE assignmentId = ?1 AND kind = 'verdict' ORDER BY verdictKind",
        [assignment_id]
      )

    Enum.map(rows, &hd/1)
  end

  @doc "Return commissioned independent review verdict authors for an assignment."
  @spec commissioned_review_authors(DB.server(), String.t(), String.t()) :: [map()]
  def commissioned_review_authors(db, assignment_id, a_holder_key) do
    {:ok, rows} =
      DB.query(db, commissioned_review_authors_sql(), [assignment_id, a_holder_key])

    Enum.map(rows, fn [verdict_kind, by_harness, by_provider] ->
      %{verdict_kind: verdict_kind, by_harness: by_harness, by_provider: by_provider}
    end)
  end

  @doc false
  def commissioned_review_authors_sql do
    """
    SELECT v.verdictKind, v.byHarness, v.byProvider
    FROM attests AS v
    JOIN assignments AS r ON r.id = v.assignmentId
    WHERE r.reviewsAssignmentId = ?1
      AND v.kind = 'verdict'
      AND v.bySession = r.holderKey
      AND v.bySession != ?2
    ORDER BY v.ts ASC, v.id ASC
    """
  end

  @doc """
  Return `["reviewed-clean"]` when the producing card's most recent REVIEW
  CONCLUSION concludes clean on an independent card, else `[]`.

  REVIEW-CONCLUSION POOL (owner-decision-request-relief-v1 R6): the judgment is
  read from the pool of every HOLDER-FILED REVIEW-CONCLUSION verdict across the
  producing card's `--reviews`-linked review cards and substantive unlinked
  review-effect cards on the same work item. A review-conclusion verdict is one
  whose kind is drawn from the closed set
  {`reviewed-clean`, `changes-requested`} — the only two kinds that state what a
  review round CONCLUDED about the reviewed work. A holder-filed verdict of any
  other kind seen on review cards (`verified`, `merged`, `release-approved`,
  `spirit-approved`, `spec-reviewed`, `spirit-reviewed`,
  `no-landing`, `work-blocked`, `pass`, or any novel kind) is a statement about
  the reviewer's OWN card, never a conclusion about the reviewed work; it is
  ignored here — it neither qualifies a card nor retracts a qualification. The
  set is closed because this fact's definition names it, never because storage
  constrains `verdictKind` (which is open text).

  This function used to make two mistakes it no longer makes. It selected only
  ONE linked review card, whichever carried the most recent holder-filed verdict
  row (CARD COLLAPSE), and on that one card it read the most recent holder-filed
  verdict of ANY kind, so a later `verified` filed to satisfy
  `completion-requires-verification` hid an earlier `reviewed-clean` (KIND
  COLLAPSE). Both discarded a `reviewed-clean` that was on the record. The pool
  above removes both: no card is dropped and no non-conclusion kind is read.

  WINNER RECENCY: order the pool by the VERDICT ROW's own recency — `v.ts` DESC,
  then `v.rowid` DESC, so two verdicts filed in the same millisecond still have
  exactly one winner — and take the single most recent verdict. Never
  `r.openedAt`: a reopened OLDER round can receive a fresh verdict after a
  chronologically younger round closed, and the newest JUDGMENT must win the
  selection even though its card opened first.

  INDEPENDENCE ON THE WINNER: the producing card qualifies if and only if that
  single winning verdict's kind is `reviewed-clean` AND the review card the
  winner sits on is held by a session other than the producing card's holder.
  The independence test is applied to the WINNER — it is NOT a filter that
  strips self-held cards from the pool before the winner is chosen. That
  ordering is load-bearing: a self-held LATEST round still disqualifies, so a
  holder cannot launder its own stale verdict past an earlier independent one
  (this is the third collapse R6 deliberately preserves). A later
  `changes-requested` — on this card or any sibling review card — likewise wins
  the pool and denies the parent, so a round that found problems still bites.

  SINGLE SOURCE OF TRUTH: the winning kind and the holder it is tested against
  are read from the SAME `attests` row. `v` is the winning verdict row and `r`
  is the card it was filed on (`r.id = v.assignmentId`); the kind is `v.verdictKind`
  and the independence holder is `r.holderKey` off that one row, never a second
  scan that must agree by construction. An empty pool — no qualifying linked or
  same-work-item review-effect card carries any holder-filed review-conclusion
  verdict — yields nothing and the rail denies
  exactly as before.
  """
  @spec qualifying_review_verdict_kinds(DB.server(), String.t(), String.t()) :: [String.t()]
  def qualifying_review_verdict_kinds(db, assignment_id, assignment_holder_key) do
    qualifying_review_verdict_kinds(db, assignment_id, assignment_holder_key, nil)
  end

  @doc """
  Return the current independent clean review for a submitted result.

  A linked review conclusion for this producer takes precedence over unlinked
  review conclusions on the same work item. An unlinked same-item review can
  qualify only when no linked conclusion exists. The commit refs a review or a
  verification names are evidence for readers; they do not decide whether the
  review qualifies.
  """
  @spec qualifying_review_verdict_kinds(DB.server(), String.t(), String.t(), list() | nil) ::
          [String.t()]
  def qualifying_review_verdict_kinds(db, assignment_id, assignment_holder_key, _commit_refs) do
    case qualifying_review_provider(db, assignment_id, assignment_holder_key) do
      {:ok, _provider} -> ["reviewed-clean"]
      :none -> []
    end
  end

  @doc """
  Return the qualifying review conclusions, as `qualifying_review_verdict_kinds/3`
  selects them, whose provider the holder did not use. `providers` is what
  `holder_providers/1` returned. The provider is the one recorded when the
  verdict was filed. Returns nil when a provider needed to answer is unknown.
  """
  @spec cross_provider_review_verdict_kinds(
          DB.server(),
          String.t(),
          String.t(),
          [String.t()] | nil
        ) :: [String.t()] | nil
  def cross_provider_review_verdict_kinds(db, assignment_id, assignment_holder_key, providers) do
    case qualifying_review_provider(db, assignment_id, assignment_holder_key) do
      :none -> []
      {:ok, provider} when is_nil(provider) or is_nil(providers) -> nil
      {:ok, provider} -> if provider in providers, do: [], else: ["reviewed-clean"]
    end
  end

  # The provider recorded on the one winning clean verdict.
  defp qualifying_review_provider(db, assignment_id, assignment_holder_key) do
    {:ok, rows} =
      DB.query(
        db,
        """
        WITH winning_verdict AS (
          SELECT
            r.holderKey AS reviewHolderKey,
            v.verdictKind AS verdictKind,
            v.byProvider AS byProvider
          FROM attests AS v
          JOIN assignments AS r
            ON r.id = v.assignmentId
          JOIN assignments AS producer
            ON producer.id = ?1
          LEFT JOIN assignment_effects AS review_effect
            ON review_effect.assignmentId = r.id
          WHERE (
              r.reviewsAssignmentId = producer.id
              OR (
                producer.workItemId IS NOT NULL
                AND r.id != producer.id
                AND r.reviewsAssignmentId IS NULL
                AND r.workItemId = producer.workItemId
                AND COALESCE(review_effect.effectKind, 'code') = 'review'
              )
            )
            AND v.kind = 'verdict'
            AND v.bySession = r.holderKey
            AND v.verdictKind IN ('reviewed-clean', 'changes-requested')
          ORDER BY CASE WHEN r.reviewsAssignmentId = producer.id THEN 0 ELSE 1 END,
            v.ts DESC, v.rowid DESC
          LIMIT 1
        )
        SELECT byProvider
        FROM winning_verdict
        WHERE reviewHolderKey != ?2
          AND verdictKind = 'reviewed-clean'
        """,
        [assignment_id, assignment_holder_key]
      )

    case rows do
      [[provider]] -> {:ok, provider}
      [] -> :none
    end
  end

  @doc """
  Return every provider used to hold the assignment while it was open: the one
  stamped when it opened, and the one stamped on each turn a holder ran while it
  held the assignment. A custody transfer ends one holder's period and starts
  the next one's. A turn that ran wholly between a close and a reopen is left
  out, and so is a turn from before turns recorded a provider. Returns nil when
  the assignment has no opening stamp.
  """
  @spec holder_providers(DB.server(), String.t()) :: [String.t()] | nil
  def holder_providers(db, assignment_id) do
    {:ok, rows} =
      DB.query(
        db,
        """
        WITH moves AS (
          SELECT e.id, e.ts, json_extract(b.value,'$.holderKey') AS fromHolder
          FROM lifecycle_events e,
               json_each(e.detail,'$.before.assignments') b,
               json_each(e.detail,'$.after.assignments') n
          WHERE e.kind='session_custody_transferred'
            AND json_extract(b.value,'$.id') = ?1
            AND json_extract(n.value,'$.id') = ?1
            AND json_extract(b.value,'$.holderKey') != json_extract(n.value,'$.holderKey')
        ),
        periods AS (
          SELECT m.fromHolder AS holder,
                 COALESCE(LAG(m.ts) OVER (ORDER BY m.id), a.openedAt) AS startsAt,
                 m.ts AS endsAt
          FROM moves m JOIN assignments a ON a.id = ?1
          UNION ALL
          SELECT a.holderKey, COALESCE((SELECT MAX(ts) FROM moves), a.openedAt), a.closedAt
          FROM assignments a WHERE a.id = ?1
        )
        SELECT a.holderProvider FROM assignments a WHERE a.id = ?1
        UNION
        SELECT t.provider
        FROM periods p
        JOIN turns t ON t.sessionKey = p.holder
        WHERE t.provider IS NOT NULL
          AND t.startedAt IS NOT NULL
          AND (t.endedAt IS NULL OR t.endedAt >= p.startsAt)
          AND (p.endsAt IS NULL OR t.startedAt <= p.endsAt)
          AND NOT EXISTS (
            SELECT 1 FROM assignment_reopenings r
            WHERE r.assignmentId = ?1
              AND t.startedAt > r.priorClosedAt
              AND t.endedAt < r.ts
          )
        ORDER BY 1
        """,
        [assignment_id]
      )

    providers = List.flatten(rows)
    if nil in providers, do: nil, else: providers
  end

  @doc "Return the current producer verification for a submitted result."
  @spec qualifying_verification_verdict_kinds(DB.server(), String.t(), String.t(), list() | nil) ::
          [String.t()]
  def qualifying_verification_verdict_kinds(db, assignment_id, holder_key, _commit_refs) do
    case DB.query(
           db,
           """
           SELECT verdictKind
           FROM attests
           WHERE assignmentId=?1 AND kind='verdict' AND bySession=?2
             AND verdictKind IN ('verified','verification-failed')
           ORDER BY ts DESC,rowid DESC
           LIMIT 1
           """,
           [assignment_id, holder_key]
         ) do
      {:ok, [["verified"]]} -> ["verified"]
      _ -> []
    end
  end

  @doc false
  @spec qualifying_verification_commit_refs(DB.server(), String.t(), String.t()) :: list() | nil
  def qualifying_verification_commit_refs(db, assignment_id, holder_key) do
    case DB.query(
           db,
           """
           SELECT verdictKind,commitRefs
           FROM attests
           WHERE assignmentId=?1 AND kind='verdict' AND bySession=?2
             AND verdictKind IN ('verified','verification-failed')
           ORDER BY ts DESC,rowid DESC
           LIMIT 1
           """,
           [assignment_id, holder_key]
         ) do
      {:ok, [["verified", encoded_refs]]} when is_binary(encoded_refs) ->
        JSON.decode!(encoded_refs)

      _ ->
        nil
    end
  end

  @doc "Return the declared file paths for an assignment."
  @spec declared_files(DB.server(), String.t()) :: [String.t()]
  def declared_files(db, assignment_id) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT path FROM assignment_files WHERE assignmentId = ?1 ORDER BY path",
        [assignment_id]
      )

    Enum.map(rows, &hd/1)
  end

  @doc "Return open assignment ids declaring any of the given paths."
  @spec open_assignments_touching(DB.server(), [String.t()], String.t() | nil) :: [String.t()]
  def open_assignments_touching(db, paths, exclude_id \\ nil)
  def open_assignments_touching(_db, [], _exclude_id), do: []

  def open_assignments_touching(db, paths, exclude_id) do
    {sql, params} = open_assignments_touching_query(paths, exclude_id)
    {:ok, rows} = DB.query(db, sql, params)
    Enum.map(rows, &hd/1)
  end

  @doc "List every attest filed against an assignment in deterministic order."
  @spec list_attests(DB.server() | map(), String.t() | map()) :: [map()] | map()
  def list_attests(%Txn{} = txn, %{
        assignment_id: assignment_id,
        filters: filters,
        boundary: boundary,
        limit: limit
      }) do
    {where, params} = attest_collection_where(assignment_id, filters)

    select_from = """
    SELECT att.id, att.assignmentId, att.kind, att.verdictKind, att.note,
           att.bySession, att.byUser, att.producer, att.producerCommand,
           att.byHarness, att.byProvider, att.commitRefs, att.ts
    FROM attests AS att
    JOIN assignments AS parent ON parent.id = att.assignmentId
    LEFT JOIN work_items AS wi ON wi.id = parent.workItemId
    """

    probe_from = """
    attests AS att
    JOIN assignments AS parent ON parent.id = att.assignmentId
    LEFT JOIN work_items AS wi ON wi.id = parent.workItemId
    """

    query = fn sql, query_params -> Txn.q(txn, sql, query_params) end

    Tightbeam.Keyset.page(
      query,
      select_from,
      probe_from,
      where,
      params,
      ["att.ts", "att.id"],
      boundary,
      limit,
      fn row -> [Enum.at(row, 12), hd(row)] end
    )
    |> then(fn page -> %{page | rows: attest_collection_rows(txn, page.rows)} end)
  end

  def list_attests(%Txn{} = txn, %{
        filters: filters,
        principal: principal,
        boundary: boundary,
        limit: limit
      }) do
    {visible_where, visible_params} = Tightbeam.StateVisibility.attest_collection_scope(principal)
    {filter_where, filter_params} = attest_collection_where(nil, filters)
    where = "(" <> visible_where <> ") AND (" <> filter_where <> ")"

    select_from = """
    SELECT att.id, att.assignmentId, att.kind, att.verdictKind, att.note,
           att.bySession, att.byUser, att.producer, att.producerCommand,
           att.byHarness, att.byProvider, att.commitRefs, att.ts
    FROM attests AS att
    JOIN assignments AS parent ON parent.id = att.assignmentId
    LEFT JOIN work_items AS wi ON wi.id = parent.workItemId
    """

    probe_from = """
    attests AS att
    JOIN assignments AS parent ON parent.id = att.assignmentId
    LEFT JOIN work_items AS wi ON wi.id = parent.workItemId
    """

    query = fn sql, query_params -> Txn.q(txn, sql, query_params) end

    Tightbeam.Keyset.page(
      query,
      select_from,
      probe_from,
      where,
      visible_params ++ filter_params,
      ["att.ts", "att.id"],
      boundary,
      limit,
      fn row -> [Enum.at(row, 12), hd(row)] end
    )
    |> then(fn page -> %{page | rows: attest_collection_rows(txn, page.rows)} end)
  end

  def list_attests(db, assignment_id) when is_binary(assignment_id) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT id, assignmentId, kind, verdictKind, note, bySession, byUser, producer, producerCommand, byHarness, byProvider, commitRefs, artifactId, contentSha256, waitId, ts FROM attests WHERE assignmentId = ?1 ORDER BY ts ASC, id ASC",
        [assignment_id]
      )

    attests =
      Enum.map(rows, fn row -> attest(row) |> then(&Mementos.attach(db, "attest", &1)) end)

    fyis = RecordFyis.list_many(db, "attest", Enum.map(attests, & &1.id))

    Enum.map(attests, fn attest ->
      case Map.get(fyis, attest.id) do
        nil -> attest
        fyi -> Map.put(attest, :fyi, fyi)
      end
    end)
  end

  defp attest_collection_where(assignment_id, filters) do
    initial =
      if is_nil(assignment_id),
        do: {"1 = 1", []},
        else: {"att.assignmentId = ?", [assignment_id]}

    Enum.reduce(filters, initial, fn {field, values}, {where, params} ->
      column =
        case field do
          "assignmentId" -> "att.assignmentId"
          "workItemId" -> "parent.workItemId"
          "kind" -> "att.kind"
          "verdictKind" -> "att.verdictKind"
          "bySession" -> "att.bySession"
          "byUser" -> "att.byUser"
          _ -> raise ArgumentError, "unsupported attest collection filter"
        end

      predicate = column <> " IN (" <> Enum.map_join(values, ", ", fn _ -> "?" end) <> ")"
      {"(" <> where <> ") AND " <> predicate, params ++ values}
    end)
  end

  # REST attest items always carry fyi: the stored FYI lines, or [].
  defp attest_collection_rows(txn, rows) do
    rows = Enum.map(rows, &attest_collection_row/1)
    fyis = RecordFyis.list_many(txn, "attest", Enum.map(rows, & &1.id))
    Enum.map(rows, &Map.put(&1, :fyi, Map.get(fyis, &1.id, [])))
  end

  defp attest_collection_row([
         id,
         assignment_id,
         kind,
         verdict_kind,
         note,
         by_session,
         by_user,
         producer,
         producer_command,
         by_harness,
         by_provider,
         commit_refs,
         ts
       ]) do
    %{
      id: id,
      assignment_id: assignment_id,
      kind: kind,
      verdict_kind: verdict_kind,
      note: note,
      by_session: by_session,
      by_user: by_user,
      producer: producer,
      producer_command: producer_command,
      by_harness: by_harness,
      by_provider: by_provider,
      commit_refs: if(is_binary(commit_refs), do: JSON.decode!(commit_refs), else: nil),
      ts: ts
    }
  end

  @spec list_reopenings(DB.server(), String.t()) :: [map()]
  def list_reopenings(db, assignment_id) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT id, assignmentId, ts, reopenedByUser, reopenedBySession, reason,
          priorOutcome, priorClosedAt, priorClosedByUser, priorClosedBySession, priorClosedByProcess,
          priorClosingAttestId
        FROM assignment_reopenings
        WHERE assignmentId = ?1
        ORDER BY ts ASC, id ASC
        """,
        [assignment_id]
      )

    Enum.map(rows, &reopening/1)
  end

  @doc false
  def __for_work_item__(db, work_item_id) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT #{columns()} FROM assignments WHERE workItemId = ?1 ORDER BY openedAt DESC, id DESC",
        [work_item_id]
      )

    Enum.map(rows, fn row -> assignment(row) |> then(&Mementos.attach(db, "assignment", &1)) end)
  end

  @doc "Resolve an assignment's story membership without changing direct ownership readers."
  @spec resolved_work_item_id(DB.server(), String.t()) :: String.t() | nil
  def resolved_work_item_id(db, assignment_id) do
    {:ok, work_item_id} =
      DB.transaction(db, fn txn ->
        resolved_work_item_id_in_txn(txn, assignment_id)
      end)

    work_item_id
  end

  @doc false
  def resolved_work_item_id_in_txn(%Txn{} = txn, assignment_id),
    do: resolve_work_item_id_in_txn(txn, assignment_id, MapSet.new())

  @doc "Log legacy review/item conflicts without mutating assignment rows."
  @spec audit_review_item_conflicts(DB.server()) :: :ok
  def audit_review_item_conflicts(db) do
    if DB.overloaded?(db) do
      Logger.debug("database overloaded; review item audit deferred")
      :ok
    else
      DB.background_pass(fn -> audit_review_item_conflicts_now(db) end)
    end
  end

  defp audit_review_item_conflicts_now(db) do
    {:ok, conflicts} =
      DB.transaction(db, fn txn ->
        Txn.q(
          txn,
          """
          SELECT id, workItemId, reviewsAssignmentId
          FROM assignments
          WHERE reviewsAssignmentId IS NOT NULL
          ORDER BY id
          """
        )
        |> Enum.reduce([], fn [id, work_item_id, reviews_assignment_id], conflicts ->
          reviewed_item_id = resolve_work_item_id_in_txn(txn, reviews_assignment_id, MapSet.new())

          if not is_nil(work_item_id) and work_item_id != reviewed_item_id do
            [{id, work_item_id, reviews_assignment_id, reviewed_item_id} | conflicts]
          else
            conflicts
          end
        end)
        |> Enum.reverse()
      end)

    Enum.each(conflicts, fn {id, work_item_id, reviews_assignment_id, reviewed_item_id} ->
      Logger.warning(
        "review_item_conflict legacy assignment=#{id} workItemId=#{work_item_id} " <>
          "reviewsAssignmentId=#{reviews_assignment_id} reviewedWorkItemId=#{inspect(reviewed_item_id)}"
      )
    end)

    :ok
  end

  @doc false
  def __handle__(db, "assign", call), do: assign_result(db, Map.put(call, :verb, "assign"))

  def __handle__(db, "dispatch", call),
    do: dispatch_result(db, Map.put(call, :verb, "dispatch"))

  def __handle__(db, "attest", call), do: attest_result(db, call)
  def __handle__(db, "attests", call), do: attests_result(db, call)
  def __handle__(db, "assignment-get", call), do: assignment_get_result(db, call)
  def __handle__(db, "revoke-assignment", call), do: revoke_result(db, call)
  def __handle__(db, "reopen-assignment", call), do: reopen_result(db, call)
  def __handle__(db, "assignments", call), do: assignments_result(db, call)

  defp assign_result(db, call) do
    open_assignment_result(
      db,
      call,
      fn _txn, assignment -> {:created, assignment, nil} end,
      fn -> :ok end,
      "assign"
    )
  end

  @doc """
  The dispatch-chokepoint precheck (work-item-brackets §Mechanism total order):
  hoisted ABOVE `Rules.decide` so both the terminal guard and the rail see the
  replay outcome first. For a keyed assign/dispatch, an idempotency hit returns
  the ORIGINAL assignment and bypasses work-item state, statutes and the
  terminal guard. On a miss, a workItemId pointing at a non-open item is
  refused BEFORE any statute or remedy episode can fire. Assign's pre-lookup
  validations (authority, subject, key-format, files) run verbatim first.
  """
  @spec dispatch_precheck(DB.server(), map()) ::
          :proceed
          | {:replay, map()}
          | {:refuse, map()}
  def dispatch_precheck(db, call) do
    verb = Map.fetch!(call, :verb)

    with :ok <- principal_allowed(call.principal, verb),
         :ok <- valid_subject(call.params[:subject]),
         :ok <- valid_idempotency_key(call.params[:idempotency_key]),
         :ok <- valid_effect_kind(call.params[:effect_kind]),
         {:ok, _files} <- assignment_files(verb, call.params) do
      key = call.params[:idempotency_key]
      if is_binary(key), do: Tightbeam.RequestContext.mark_idempotent()
      replay = if is_binary(key), do: replayed_assignment(db, call), else: nil

      case replay do
        %{} = assignment ->
          {:replay, assignment}

        nil ->
          case call.params[:work_item_id] do
            nil ->
              :proceed

            work_item_id ->
              dispatch_item_precheck(db, call, work_item_id)
          end
      end
    else
      %{code: _} = error -> {:refuse, error}
    end
  end

  defp work_item_not_open(work_item_id),
    do: error("work_item_not_open", "work item #{work_item_id} is not open")

  defp dispatch_item_precheck(db, call, work_item_id) do
    transaction(db, fn txn ->
      case Tightbeam.WorkItems.state_in_txn(txn, work_item_id) do
        state when state in [nil, "open"] ->
          case Txn.q(txn, "SELECT archetype FROM sessions WHERE sessionKey=?1", [
                 call.session_key
               ]) do
            [[target_archetype]] ->
              case Tightbeam.DeliveryResponsibilities.check_staffing_owner_in_txn(
                     txn,
                     call,
                     target_session_key: call.session_key,
                     target_archetype: target_archetype
                   ) do
                :ok ->
                  :proceed

                # Staffing-owner facts are stated as FYIs when the assignment
                # is created; they do not stop the dispatch here.
                {:ok, _facts} ->
                  :proceed

                %{code: _} = error ->
                  {:refuse, error}
              end

            # Preserve the existing unknown-target result in the dispatch handler.
            [] ->
              :proceed
          end

        _terminal ->
          {:refuse, work_item_not_open(work_item_id)}
      end
    end)
  end

  @doc false
  def condition_wait_hint(db, assignment_id) when is_binary(assignment_id) do
    case DB.query(db, "SELECT state FROM assignments WHERE id=?1", [assignment_id]) do
      {:ok, [["open"]]} -> condition_wait_hint(assignment_id)
      _ -> nil
    end
  end

  def condition_wait_hint(_db, _assignment_id), do: nil

  defp condition_wait_hint(assignment_id) do
    kind = "assignment-landed"

    record_condition = %{
      fact: "assignment.state",
      op: "eq",
      value: "closed"
    }

    record_dependency = %{
      conditions: [record_condition],
      bindings: %{"assignmentId" => assignment_id},
      message:
        "Partial row-condition hint only; it is not a complete --predicate. For any terminal " <>
          "card outcome, use assignment.state with assignmentId=#{assignment_id}. Registering " <>
          "a durable row wait also requires a caller-selected resolverRef (an accessible " <>
          "assignment or decision_request). No necessity or verifier assignment is required."
    }

    %{
      kind: kind,
      scope: assignment_id,
      fallback_after: "2h",
      record_dependency: record_dependency,
      message:
        "For any terminal card outcome, use the assignment.state row condition with " <>
          "assignmentId=#{assignment_id}. The legacy --when-fact #{kind} path is for a " <>
          "completion attestation only.",
      example:
        "tightbeam wake --session <session> --when-fact #{kind} --when-scope #{assignment_id} --fallback-after 2h --wait-reason \"Waiting for assignment completion\" --prompt \"re-read this card\""
    }
  end

  defp dispatch_result(db, call) do
    with :ok <- principal_allowed(call.principal, "dispatch"),
         :ok <- valid_subject(call.params[:subject]),
         :ok <- valid_idempotency_key(call.params[:idempotency_key]),
         {:ok, _files} <- assignment_files("dispatch", call.params),
         :ok <- valid_brief(call.params[:brief]) do
      case replayed_assignment(db, call) do
        nil ->
          case Org.get(db, call.session_key) do
            %{state: "active"} ->
              open_assignment_result(
                db,
                call,
                fn txn, assignment ->
                  prompt = "[assignment: #{assignment.id}]\n\n" <> call.params.brief

                  delivery =
                    Tightbeam.Delivery.deliver_prompt_in_txn(
                      txn,
                      assignment.holderKey,
                      call.origin,
                      prompt,
                      sender: call.origin,
                      role_ref: assignment.holderRole,
                      role_fallback: assignment.holderFallback,
                      creator_session_key:
                        case call.principal do
                          {:session, session_key} -> session_key
                          _ -> nil
                        end,
                      queue_when_busy: true,
                      assignment_id: assignment.id,
                      job_ref: assignment.workItemId,
                      replacement_assignment_id: assignment.id
                    )

                  {:created, assignment, delivery}
                end,
                fn -> :ok end,
                "dispatch"
              )

            nil ->
              error("not_found", "unknown holder session")

            %{state: "retired"} ->
              error("session_retired", "assignments require an active holder session")
          end

        assignment ->
          assignment
      end
    else
      error -> error
    end
  end

  defp open_assignment_result(
         db,
         call,
         after_create,
         extra_validation,
         verb
       ) do
    with :ok <- principal_allowed(call.principal, verb),
         :ok <- valid_subject(call.params[:subject]),
         :ok <- process_assignment_owner(db, call),
         :ok <- valid_idempotency_key(call.params[:idempotency_key]),
         :ok <- valid_effect_kind(call.params[:effect_kind]),
         {:ok, files} <- assignment_files(verb, call.params),
         :ok <- extra_validation.() do
      owner = principal_id(call.principal)
      key = call.params[:idempotency_key]
      snapshot = Rules.effective_snapshot()

      result =
        transaction_with_row_commits(
          db,
          fn txn ->
            Rules.with_snapshot(snapshot, fn ->
              result =
                case open_assignment_in_txn(txn, call, owner, key, files, verb) do
                  {:created, assignment, effects} ->
                    {:created, created_assignment, delivery} = after_create.(txn, assignment)

                    accept_assignment_in_txn(
                      {:created, created_assignment, delivery, effects},
                      txn,
                      call
                    )

                  other ->
                    other
                end

              case result do
                {:accepted_in_txn, _event_id, {:created, assignment, _delivery, _effects}} ->
                  WorkItemSummary.publish_change_in_txn(txn, assignment.workItemId, call)
                  Tightbeam.Firehose.Publisher.maybe_accepted_in_txn(txn, call, assignment)

                {:created, assignment, _delivery, _effects} ->
                  WorkItemSummary.publish_change_in_txn(txn, assignment.workItemId, call)
                  Tightbeam.Firehose.Publisher.maybe_accepted_in_txn(txn, call, assignment)

                {:replayed, _assignment} ->
                  Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

                _ ->
                  :ok
              end

              result
            end)
          end,
          &opened_assignment_commits(&1, &2, call, verb, &3)
        )

      case result do
        {:accepted_in_txn, event_id, {:created, assignment, delivery, effects}} ->
          Dispatch.close_rule_effects(db, effects)
          assignment = finalize_created_assignment(call, assignment, delivery)

          {:accepted_in_txn, event_id, %{assignment: assignment}}

        {:created, assignment, delivery, effects} ->
          Dispatch.close_rule_effects(db, effects)
          finalize_created_assignment(call, assignment, delivery)

        {:replayed, assignment} ->
          assignment

        error ->
          error
      end
    end
  rescue
    error in UnknownReviewTarget -> error("unknown_review_target", Exception.message(error))
    error in Mementos.Refusal -> memento_refusal(error)
  end

  defp finalize_created_assignment(call, assignment, delivery) do
    best_effort(:on_assignment_change, fn ->
      notify(call, :on_assignment_change, assignment.id, nil)
    end)

    if assignment.workItemId do
      best_effort(:on_work_item_change, fn ->
        notify(call, :on_work_item_change, assignment.workItemId, "composition")
      end)
    end

    if delivery,
      do:
        best_effort(:on_dispatch_delivery, fn ->
          notify(call, :on_dispatch_delivery, delivery, nil)
        end)

    assignment
  end

  defp process_assignment_owner(db, %{principal: {:process, _}, params: params}) do
    if params[:work_item_id] do
      :ok
    else
      case params[:owner_user_id] do
        nil ->
          error("owner_required", "ownerUserId is required")

        owner ->
          case Tightbeam.Devices.user(db, owner) do
            nil -> error("unknown_user", "unknown ownerUserId: #{owner}")
            _ -> :ok
          end
      end
    end
  end

  defp process_assignment_owner(_db, _call), do: :ok

  @doc false
  def process_event_in_txn(txn, assignment_id, verb \\ "assign") do
    verbs = if verb == "assign", do: ["assign", "dispatch"], else: [verb, verb]
    order = if verb == "assign", do: "ASC", else: "DESC"

    case Txn.q(
           txn,
           """
           SELECT principal,payload FROM events
           WHERE kind='verb' AND verb IN ('assign','dispatch','revoke-assignment')
             AND substr(principal,1,8)='process:' AND principal!='process:tightbeam'
             AND json_extract(payload,'$.id')=?1 AND verb IN (?2,?3)
           ORDER BY id #{order} LIMIT 1
           """,
           [assignment_id | verbs]
         ) do
      [[principal, payload]] -> Map.put(JSON.decode!(payload), "principal", principal)
      [] -> nil
    end
  end

  defp accept_assignment_in_txn({:created, assignment, _delivery, _effects} = result, txn, call) do
    if call[:accepted_event_in_txn] || match?({:process, _}, call.principal) do
      payload =
        case call.principal do
          {:process, _} ->
            assignment
            |> Map.put(:ownerUserId, call.params[:owner_user_id])
            |> JSON.encode!()

          _ ->
            assignment
        end

      event_id =
        EventLog.append_event_in_txn(
          txn,
          "verb",
          call.verb,
          call.origin,
          call.session_key,
          payload,
          call.principal,
          now()
        )

      if call[:accepted_event_in_txn], do: {:accepted_in_txn, event_id, result}, else: result
    else
      result
    end
  end

  defp open_assignment_in_txn(txn, call, owner, key, files, verb) do
    case key && idempotency_assignment(txn, owner, key) do
      nil ->
        case create_assignment(txn, call, owner, key, files, verb) do
          %{code: _} = error ->
            error

          assignment ->
            admitted =
              Mementos.admit_in_txn!(
                txn,
                call |> Map.put_new(:verb, verb) |> Map.put_new(:rules_prechecked, true)
              )

            Mementos.append_inline!(txn, "assignment", assignment.id, admitted)
            {:created, assignment, admitted.memento_close_effects}
        end

      id ->
        {:replayed, RecordFyis.attach(txn, "assignment", fetch_assignment!(txn, id))}
    end
  end

  defp attest_result(db, call) do
    with :ok <- principal_allowed(call.principal, "attest"),
         {:ok, call} <- commit_ref_filing_allowed(db, call),
         {:ok, call} <- prepare_attest_commit_refs(db, call) do
      assignment_id = call.params[:assignment_id]
      call = Tightbeam.ArtifactEvidence.prepare(db, call)

      from =
        best_effort_value(:work_state_status, fn ->
          Tightbeam.WorkState.status(db, assignment_id)
        end)

      snapshot = Rules.effective_snapshot()

      result =
        transaction_with_row_commits(
          db,
          fn txn ->
            Rules.with_snapshot(snapshot, fn ->
              result = attest_in_txn(txn, call)
              public_result = Map.delete(result, :memento_close_effects)

              cond do
                Map.get(result, :replayed, false) ->
                  Tightbeam.Firehose.Publisher.maybe_observed_accepted_in_txn(txn, call)

                not Map.has_key?(result, :code) ->
                  case result do
                    %{assignment: card, attest: %{kind: "verdict", verdictKind: verdict}}
                    when verdict in @plan_verdicts ->
                      WorkItemSummary.publish_review_in_txn(txn, card, call)

                    _ ->
                      WorkItemSummary.publish_assignment_change_in_txn(txn, assignment_id, call)
                  end

                  Tightbeam.Firehose.Publisher.maybe_accepted_in_txn(txn, call, public_result)

                true ->
                  :ok
              end

              result
            end)
          end,
          &attest_commits(&1, &2, call, &3)
        )

      Dispatch.close_rule_effects(db, Map.get(result, :memento_close_effects, []))
      result = Map.delete(result, :memento_close_effects)

      result =
        complete_attest_condition_fact_deliveries(
          db,
          Map.get(call, :wake_scheduler, Tightbeam.WakeScheduler),
          result
        )

      if not Map.has_key?(result, :code) and not Map.get(result, :replayed, false) and
           match?({:ok, _}, from) do
        {:ok, from} = from

        best_effort(:on_assignment_change, fn ->
          notify(call, :on_assignment_change, assignment_id, from)
        end)
      end

      result
    end
  rescue
    refusal in TerminalNotificationRefused ->
      error(refusal.code, refusal.message)

    TransitionRace ->
      assignment_closed()

    error in Mementos.Refusal ->
      memento_refusal(error)
  end

  defp memento_refusal(error),
    do: error.admission || error.details || %{code: error.code, message: error.message}

  defp revoke_result(db, call) do
    with :ok <- principal_allowed(call.principal, "revoke-assignment") do
      assignment_id = call.params[:assignment_id]

      from =
        best_effort_value(:work_state_status, fn ->
          Tightbeam.WorkState.status(db, assignment_id)
        end)

      result =
        transaction_with_row_commits(
          db,
          fn txn ->
            result = revoke_in_txn(txn, call)

            if is_map(result) and not Map.has_key?(result, :code) and
                 not Map.get(result, :revocation_replayed, false) do
              WorkItemSummary.publish_review_in_txn(txn, result, call)
              Tightbeam.Firehose.Publisher.maybe_accepted_in_txn(txn, call, result)
            end

            result
          end,
          &revocation_commits(&1, &2, call, &3)
        )

      if not Map.has_key?(result, :code) and not Map.get(result, :revocation_replayed, false) and
           match?({:ok, _}, from) do
        {:ok, from} = from

        best_effort(:on_assignment_change, fn ->
          notify(call, :on_assignment_change, assignment_id, from)
        end)
      end

      result |> Map.delete(:revocation_replayed) |> warn_non_owner_assignment(db, call)
    end
  rescue
    TransitionRace ->
      assignment_closed()

    refusal in TerminalNotificationRefused ->
      error(refusal.code, refusal.message)
  end

  # Reopening is an agent-reachable repair for a closed assignment. It records
  # the prior close, restores the existing custody row, and reopens supervision.
  defp reopen_result(db, call) do
    with :ok <- principal_allowed(call.principal, "reopen-assignment"),
         :ok <- valid_reopen_reason(call.params[:reason]) do
      assignment_id = call.params[:assignment_id]

      from =
        best_effort_value(:work_state_status, fn ->
          Tightbeam.WorkState.status(db, assignment_id)
        end)

      result =
        transaction_with_row_commits(
          db,
          fn txn ->
            result = reopen_in_txn(txn, call)

            if is_map(result) and not Map.has_key?(result, :code) do
              WorkItemSummary.publish_assignment_change_in_txn(txn, assignment_id, call)
              Tightbeam.Firehose.Publisher.maybe_accepted_in_txn(txn, call, result)
            end

            result
          end,
          fn txn, _result, _owner -> DB.take_row_commits(txn) end
        )

      if not Map.has_key?(result, :code) and match?({:ok, _}, from) do
        {:ok, prior_state} = from

        best_effort(:on_assignment_change, fn ->
          notify(call, :on_assignment_change, assignment_id, prior_state)
        end)
      end

      warn_non_owner_assignment(result, db, call)
    end
  rescue
    TransitionRace ->
      error("transition_race", "assignment changed state during the reopen; read it and retry")
  end

  defp warn_non_owner_assignment(%{code: _} = result, _db, _call), do: result

  defp warn_non_owner_assignment(result, db, %{principal: principal, params: params})
       when is_map(result) do
    case DB.query(
           db,
           """
           SELECT COALESCE(w.ownerUserId, a.openedByUser, s.ownerUserId)
           FROM assignments a
           LEFT JOIN work_items w ON w.id = a.workItemId
           LEFT JOIN sessions s ON s.sessionKey = COALESCE(a.currentOpenerSessionKey, a.openedBySession)
           WHERE a.id = ?1
           """,
           [params[:assignment_id]]
         ) do
      {:ok, [[owner]]} ->
        caller_owner =
          case principal do
            {:user, user} ->
              user

            {:session, session} ->
              case DB.query(db, "SELECT ownerUserId FROM sessions WHERE sessionKey = ?1", [
                     session
                   ]) do
                {:ok, [[user]]} ->
                  user

                {:ok, _} ->
                  nil

                {:error, reason} ->
                  Logger.warning(
                    "Assignment non-owner warning caller lookup failed (#{error_class(reason)})"
                  )

                  nil
              end

            _ ->
              owner
          end

        if caller_owner != owner do
          warning =
            "#{principal_id(principal)} acted on an assignment owned by #{owner}; the action proceeded."

          Logger.warning(warning)
          Map.put(result, :warning, warning)
        else
          result
        end

      {:ok, _} ->
        result

      {:error, reason} ->
        Logger.warning("Assignment non-owner warning lookup failed (#{error_class(reason)})")
        result
    end
  end

  defp assignments_result(db, call) do
    with :ok <- principal_allowed(call.principal, "assignments"),
         :ok <- valid_state(call.params[:state]) do
      holder_filter =
        case call[:target_role] do
          role when is_binary(role) -> %{holder_role: role}
          nil -> %{holder_key: call.session_key}
        end

      case list(db, Map.put(holder_filter, :state, call.params[:state] || "open")) do
        %{partial: true} = partial -> partial
        items -> %{assignments: items}
      end
    end
  end

  defp assignment_get_result(db, call) do
    assignment_id = call.params[:assignment_id]

    with :ok <- principal_allowed(call.principal, "assignment-get"),
         :ok <- valid_condition_fact_id(call.params[:fact_id]) do
      case DB.query(db, "SELECT #{columns()} FROM assignments WHERE id = ?1", [assignment_id]) do
        {:ok, [row]} ->
          cannot_proceed = latest_cannot_proceed_for_assignment(db, assignment_id)

          result =
            assignment(row)
            |> then(&Mementos.attach(db, "assignment", &1))
            |> then(&RecordFyis.attach(db, "assignment", &1))
            |> then(fn assignment ->
              case Tightbeam.HolderProd.evidence(db, assignment.id, assignment.holderKey) do
                nil -> assignment
                evidence -> Map.put(assignment, :holderProd, evidence)
              end
            end)
            |> Map.put(:reopenings, list_reopenings(db, assignment_id))
            |> Map.put(
              :commitRefCorrections,
              Tightbeam.AssignmentCommitRefCorrections.list(db, assignment_id)
            )

          result =
            if is_map(cannot_proceed),
              do: Map.put(result, :cannotProceed, cannot_proceed),
              else: result

          result =
            case Tightbeam.HarnessHealth.Hold.for_assignment(db, assignment_id) do
              nil ->
                result

              hold ->
                Map.put(result, :heldBehind, %{
                  incidentId: hold.incident_id,
                  failureClass: hold.failure_class,
                  since: hold.since,
                  openedByAssignmentId: hold.opened_by_assignment_id,
                  release: hold.release
                })
            end

          case call.params[:fact_id] do
            nil ->
              result

            fact_id ->
              Map.put(
                result,
                :releaseFactCheck,
                release_fact_check(db, cannot_proceed, fact_id)
              )
          end

        {:ok, []} ->
          error("not_found", "unknown assignment: #{assignment_id}")
      end
    end
  end

  defp latest_cannot_proceed_for_assignment(db, assignment_id) do
    case DB.query(
           db,
           """
           SELECT id, assignmentId, attestId, decisionRequestId, decisionWakeId, openerRef,
                  disposerRef, reason,
                  releaseFactKind, releaseFactScope, releaseFactPrincipalRef, state,
                  createdAt, settledAt, settlementKind, settlementFactId, settledBy
           FROM assignment_cannot_proceed
           WHERE assignmentId=?1
           ORDER BY createdAt DESC, id DESC
           LIMIT 1
           """,
           [assignment_id]
         ) do
      {:ok, [row]} ->
        row
        |> cannot_proceed()
        |> Map.take([
          :id,
          :assignmentId,
          :decisionRequestId,
          :releaseFactKind,
          :releaseFactScope,
          :releaseFactPrincipalRef,
          :state,
          :settledAt,
          :settlementKind,
          :settlementFactId,
          :settledBy
        ])

      {:ok, []} ->
        nil
    end
  end

  defp release_fact_check(db, cannot_proceed, fact_id) do
    fact = ConditionFacts.by_id(db, fact_id)

    predicate_matches =
      if is_map(cannot_proceed) and is_map(fact),
        do: release_fact_predicate_matches?(db, cannot_proceed.id, fact),
        else: nil

    %{
      exists: not is_nil(fact),
      fact: fact,
      matcherPredicate: predicate_matches,
      eligible:
        is_map(cannot_proceed) and cannot_proceed.state == "standing" and
          predicate_matches == true
    }
  end

  defp release_fact_predicate_matches?(db, condition_id, fact) do
    {:ok, [[matches]]} =
      DB.query(
        db,
        """
        SELECT EXISTS(
          SELECT 1 FROM assignment_cannot_proceed
          WHERE id=?5 AND #{@release_fact_match_predicate}
        )
        """,
        [
          fact.kind,
          fact.scope,
          fact.origin,
          release_principal_session_ref(db, fact.origin),
          condition_id
        ]
      )

    matches == 1
  end

  # A release tuple names its principal as a principal ref, and a session's ref
  # is `session:<key>`, the form this row also uses for its opener and disposer.
  # A session's condition fact records its origin as `agent:<handle>`. Both name
  # the same principal, so the matcher accepts either spelling.
  defp release_principal_session_ref(db, "agent:" <> handle = origin) do
    case Tightbeam.Origin.resolve_agent(db, handle) do
      {:ok, session_key, false} when is_binary(session_key) -> "session:" <> session_key
      _ -> origin
    end
  end

  defp release_principal_session_ref(_db, origin), do: origin

  defp valid_condition_fact_id(nil), do: :ok

  defp valid_condition_fact_id(fact_id) when is_integer(fact_id) and fact_id > 0, do: :ok

  defp valid_condition_fact_id(_fact_id),
    do: error("invalid", "factId must be a positive integer")

  defp attests_result(db, call) do
    assignment_id = call.params[:assignment_id]

    with :ok <- principal_allowed(call.principal, "attests") do
      case DB.query(db, "SELECT 1 FROM assignments WHERE id = ?1", [assignment_id]) do
        {:ok, [[1]]} -> %{attests: list_attests(db, assignment_id)}
        {:ok, []} -> error("unknown_assignment", "unknown assignment: #{assignment_id}")
      end
    end
  end

  defp opening_parent_in_txn(txn, %{principal: {:session, opener}, params: params}) do
    if Map.has_key?(params, :parent_assignment_id) do
      supplied = params[:parent_assignment_id]

      cond do
        parent_held_in_txn?(txn, supplied, opener) ->
          {supplied, nil}

        is_binary(supplied) ->
          reason =
            case Txn.q(txn, "SELECT state,holderKey FROM assignments WHERE id=?1", [supplied]) do
              [["closed", _]] -> "it is closed"
              [[_, _]] -> "it is not held by the opener"
              [] -> "it does not exist"
            end

          {nil,
           "Explicit parent #{supplied} was not used because #{reason}; no parent was linked."}

        true ->
          {nil, "Explicit parent is not an assignment id; no parent was linked."}
      end
    else
      candidates =
        case Txn.q(
               txn,
               "SELECT assignmentId,wakeId FROM turns WHERE sessionKey=?1 AND status='running' ORDER BY seq DESC LIMIT 1",
               [opener]
             ) do
          [[id, _]] when is_binary(id) ->
            [id]

          [[nil, wake_id]] when is_binary(wake_id) ->
            Txn.q(
              txn,
              """
              SELECT DISTINCT w.assignmentId FROM notice_batches b
              JOIN notice_batch_members m ON m.batchId=b.batchId AND m.state='included'
              JOIN wakes w ON w.wakeId=m.sourceWakeId
              WHERE b.deliveryWakeId=?1 AND b.state='delivered' AND w.assignmentId IS NOT NULL
              """,
              [wake_id]
            )
            |> List.flatten()

          _ ->
            []
        end

      case Enum.filter(candidates, &parent_held_in_txn?(txn, &1, opener)) do
        [parent] -> {parent, nil}
        _ -> {nil, nil}
      end
    end
  end

  defp opening_parent_in_txn(_txn, _call), do: {nil, nil}

  defp parent_held_in_txn?(txn, id, opener) do
    is_binary(id) and
      Txn.q(txn, "SELECT 1 FROM assignments WHERE id=?1 AND holderKey=?2 AND state='open'", [
        id,
        opener
      ]) == [[1]]
  end

  @doc false
  def ensure_delivery_owner_card_in_txn(
        txn,
        item,
        %{params: %{assignment_id: assignment_id}}
      ) do
    case Txn.q(
           txn,
           "SELECT id FROM assignments WHERE id=?1 AND workItemId=?2 AND holderKey=?3 AND state='open'",
           [assignment_id, item.id, item.deliveryOwnerSessionKey]
         ) do
      [[id]] -> {:existing, id}
      [] -> {:error, "the named assignment must be open on this item and held by the new owner"}
    end
  end

  def ensure_delivery_owner_card_in_txn(txn, %{state: "open"} = item, handoff) do
    owner = item.deliveryOwnerSessionKey

    case Txn.q(
           txn,
           """
           SELECT id FROM assignments
           WHERE workItemId=?1 AND holderKey=?2 AND state='open'
           ORDER BY openedAt, id LIMIT 1
           """,
           [item.id, owner]
         ) do
      [[id]] ->
        {:existing, id}

      [] ->
        call = %{
          verb: "assign",
          principal: handoff.principal,
          origin: handoff.origin,
          session_key: owner,
          role_fallback: false,
          params: %{
            work_item_id: item.id,
            owner_user_id: item.ownerUserId,
            subject: "Coordinate delivery: " <> item.title,
            effect_kind: "coordination"
          }
        }

        case create_assignment(txn, call, nil, nil, [], "assign") do
          %{id: id} = assignment ->
            Tightbeam.WorkItemWaits.inherit_for_handoff_in_txn(txn, item.id, id)
            accept_assignment_in_txn({:created, assignment, nil, []}, txn, call)

            Tightbeam.Firehose.Publisher.assignment_opened_in_txn(txn, assignment)

            {:created, id}

          %{code: _} = error ->
            {:error, error.message}
        end
    end
  rescue
    error in DB.Error ->
      {:error, "could not open the coordination card: #{Exception.message(error)}"}
  end

  def ensure_delivery_owner_card_in_txn(_txn, _item, _handoff), do: {:none, nil}

  defp create_assignment(txn, call, owner, key, files, verb) do
    case Txn.q(
           txn,
           "SELECT state, harness, provider, archetype FROM sessions WHERE sessionKey = ?1",
           [
             call.session_key
           ]
         ) do
      [["retired", _harness, _provider, _archetype]] ->
        error("session_retired", "assignments require an active holder session")

      [["active", harness, provider, target_archetype]] ->
        # F7 amendment: dispatch persists workItemId exactly as assign does.
        work_item_id = call.params[:work_item_id]

        staffing_facts =
          case Tightbeam.DeliveryResponsibilities.check_staffing_owner_in_txn(
                 txn,
                 call,
                 target_session_key: call.session_key,
                 target_archetype: target_archetype
               ) do
            :ok -> []
            {:ok, facts} -> facts
            %{code: _} = error -> throw({:delivery_owner_error, error})
          end

        reviews_assignment_id =
          if verb == "assign", do: call.params[:reviews_assignment_id], else: nil

        review_facts =
          if reviews_assignment_id do
            review_of_review_facts =
              case Txn.q(
                     txn,
                     "SELECT reviewsAssignmentId FROM assignments WHERE id = ?1",
                     [reviews_assignment_id]
                   ) do
                [] ->
                  raise UnknownReviewTarget, assignment_id: reviews_assignment_id

                [[nil]] ->
                  []

                [[_reviews_assignment_id]] ->
                  [
                    "assignment #{reviews_assignment_id} that this card reviews is itself a review card"
                  ]
              end

            reviewed_item_id =
              resolve_work_item_id_in_txn(txn, reviews_assignment_id, MapSet.new())

            item_facts =
              cond do
                is_nil(work_item_id) or work_item_id == reviewed_item_id ->
                  []

                is_nil(reviewed_item_id) ->
                  [
                    "this review card is on work item #{work_item_id}; " <>
                      "assignment #{reviews_assignment_id} it reviews is on no work item"
                  ]

                true ->
                  [
                    "this review card is on work item #{work_item_id}; " <>
                      "assignment #{reviews_assignment_id} it reviews is on work item #{reviewed_item_id}"
                  ]
              end

            review_of_review_facts ++ item_facts
          else
            []
          end

        fyi = Enum.map(Enum.uniq(staffing_facts ++ review_facts), &RecordFyis.line/1)

        {subject, succeeds_assignment_id} = prepare_successor_in_txn!(txn, call)

        # In-txn state='open' INTERLOCK (r4-F1): the pre-statute guard and this
        # insert are different transactions; a disposition committing between
        # them must not let a terminal item acquire an open assignment. The
        # optional probe seam drives a concurrent disposition between the checks.
        assert_work_item_open!(txn, call, work_item_id)

        if Tightbeam.Ephemeral.session?(txn, call.session_key) do
          throw(
            {:delivery_owner_error,
             error("ephemeral_obligation", "ephemeral sessions cannot hold assignments")}
          )
        end

        id = id("asg_")
        now = now()
        {opened_user, opened_session} = opener(call.principal)
        {parent_id, parent_explanation} = opening_parent_in_txn(txn, call)
        holder_role = historical_holder_role_in_txn(txn, call)

        Txn.q(
          txn,
          """
          INSERT INTO assignments
            (id, subject, holderKey, holderRole, holderFallback, openedByUser,
             openedBySession, openedAt, workItemId, reviewsAssignmentId,
             holderHarness, holderProvider, parentAssignmentId)
          VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
          """,
          [
            id,
            subject,
            call.session_key,
            holder_role,
            if(call.role_fallback, do: 1, else: 0),
            opened_user,
            opened_session,
            now,
            work_item_id,
            reviews_assignment_id,
            harness,
            provider,
            parent_id
          ]
        )

        Txn.q(
          txn,
          "INSERT INTO assignment_effects (assignmentId, effectKind) VALUES (?1, ?2)",
          [id, effective_effect_kind(reviews_assignment_id, call.params[:effect_kind])]
        )

        Txn.q(
          txn,
          "INSERT INTO assignment_priorities (assignmentId, priority) VALUES (?1, ?2)",
          [id, inherited_priority_in_txn(txn, work_item_id)]
        )

        Enum.each(files, fn path ->
          Txn.q(
            txn,
            "INSERT INTO assignment_files (assignmentId, path) VALUES (?1, ?2)",
            [id, path]
          )
        end)

        # A dispatch that opens work while delivery ownership is still unset does
        # not satisfy the owner's routing bracket. It only satisfies a slate
        # bracket left by a prior last-close. Other assignment transitions route
        # the item and cancel both brackets.
        if work_item_id do
          bracket_trigger = optional_liveness_trigger(txn, {:work_item, work_item_id})

          bracket_outcome = %{
            kind: "disposition",
            disposition_kind: "assignment_transition",
            disposition_id: id
          }

          bracket_outcome =
            if bracket_trigger,
              do: Map.put(bracket_outcome, :liveness_trigger, bracket_trigger),
              else: bracket_outcome

          bracket_transition = %{
            causal_source: %{kind: "assignment_transition", id: id},
            observation: %{
              principal: call.principal,
              at: now,
              before: nil,
              after: Tightbeam.RowReactions.Snapshot.assignment(txn, id)
            },
            outcome: bracket_outcome
          }

          Tightbeam.WorkItems.cancel_brackets_in_txn(txn, work_item_id, bracket_transition)
        end

        if key do
          # ownerUserId and sessionKey are historical column names: for assign
          # they store the prefixed principal id and assignment id respectively.
          Txn.q(
            txn,
            "INSERT INTO wire_idempotency (ownerUserId, operation, idempotencyKey, sessionKey) VALUES (?1, 'assign', ?2, ?3)",
            [owner, key, id]
          )
        end

        :ok = RecordFyis.put_in_txn(txn, "assignment", id, fyi)
        assignment = fetch_assignment!(txn, id)
        assignment = if fyi == [], do: assignment, else: Map.put(assignment, :fyi, fyi)

        assignment =
          if parent_explanation,
            do: Map.put(assignment, :parentExplanation, parent_explanation),
            else: assignment

        append_assignment_marker(txn, assignment, :opened)

        Tightbeam.Firehose.Publisher.breathing_changed_in_txn(
          txn,
          assignment.id,
          assignment.workItemId,
          assignment.holderKey
        )

        if succeeds_assignment_id do
          ConditionFacts.file_in_txn(txn, %{
            kind: "assignment-successor-created",
            scope: id,
            origin: "process:tightbeam",
            owner_user_id: assignment_owner_in_txn(txn, id)
          })
        end

        assignment

      [] ->
        error("not_found", "unknown sessionKey: #{call.session_key}")
    end
  catch
    {:work_item_not_open, work_item_id} ->
      error("work_item_not_open", "work item #{work_item_id} is not open")

    {:successor_error, error} ->
      error

    {:delivery_owner_error, error} ->
      error
  end

  defp historical_holder_role_in_txn(_txn, %{target_role: role}) when is_binary(role), do: role

  defp historical_holder_role_in_txn(txn, %{session_key: session_key}) do
    case Txn.q(
           txn,
           "SELECT name FROM roles WHERE boundSessionKey = ?1 ORDER BY name LIMIT 2",
           [session_key]
         ) do
      [[role]] -> role
      _ -> nil
    end
  end

  @doc false
  @spec backfill_holder_roles_in_txn(Txn.t()) :: non_neg_integer()
  def backfill_holder_roles_in_txn(%Txn{} = txn) do
    Txn.q(
      txn,
      """
      UPDATE assignments
      SET holderRole = (
        SELECT roles.name FROM roles WHERE roles.boundSessionKey = assignments.holderKey
      )
      WHERE holderRole IS NULL
        AND (
          SELECT COUNT(*) FROM roles WHERE roles.boundSessionKey = assignments.holderKey
        ) = 1
      """
    )

    Txn.changes(txn)
  end

  defp prepare_successor_in_txn!(txn, call) do
    supplied = call.params[:succeeds_assignment_id]

    if is_nil(supplied) do
      {call.params.subject, nil}
    else
      prepare_successor_link_in_txn!(txn, call, supplied)
    end
  end

  defp prepare_successor_link_in_txn!(txn, call, supplied) do
    predecessor_id =
      case resolve_assignment_id_in_txn(txn, supplied) do
        {:ok, id} -> id
        _ -> successor_error!("unknown_assignment", "unknown assignment: #{supplied}")
      end

    predecessor = fetch_assignment(txn, predecessor_id)

    if is_nil(predecessor),
      do: successor_error!("unknown_assignment", "unknown assignment: #{supplied}")

    if predecessor.state != "closed",
      do:
        successor_error!(
          "predecessor_not_terminal",
          "predecessor assignment is not terminal: #{predecessor_id}"
        )

    {assignment_ids, work_item_ids, carried_ids} =
      successor_chain_in_txn!(txn, predecessor_id, MapSet.new(), [], [], [])

    decision_ids =
      Escalation.applicable_late_rulings_in_txn(
        txn,
        assignment_ids,
        work_item_ids,
        carried_ids
      )

    decisions = if decision_ids == [], do: "none", else: Enum.join(decision_ids, ", ")

    subject =
      call.params.subject <>
        "\n\nRuled-but-unconsumed decisions carried from #{predecessor_id}: #{decisions}"

    if subject |> String.codepoints() |> length() > 2000,
      do:
        successor_error!(
          "successor_brief_too_long",
          "successor subject exceeds 2000 Unicode codepoints"
        )

    {subject, predecessor_id}
  end

  defp resolve_assignment_id_in_txn(_txn, supplied) when not is_binary(supplied), do: :unknown

  defp resolve_assignment_id_in_txn(txn, supplied) do
    case Txn.q(txn, "SELECT id FROM assignments WHERE id = ?1", [supplied]) do
      [[^supplied]] ->
        {:ok, supplied}

      [] ->
        if String.starts_with?(supplied, "asg_") do
          case Txn.q(
                 txn,
                 "SELECT id FROM assignments WHERE substr(id, 1, length(?1)) = ?1 ORDER BY id",
                 [supplied]
               ) do
            [[id]] -> {:ok, id}
            [] -> :unknown
            _many -> :ambiguous
          end
        else
          :unknown
        end
    end
  end

  defp successor_chain_in_txn!(
         txn,
         assignment_id,
         visited,
         assignment_ids,
         work_item_ids,
         carried_ids
       ) do
    if MapSet.member?(visited, assignment_id),
      do: invalid_successor_chain!()

    case Txn.q(txn, "SELECT subject, workItemId FROM assignments WHERE id = ?1", [assignment_id]) do
      [] ->
        invalid_successor_chain!()

      [[subject, work_item_id]] ->
        next_visited = MapSet.put(visited, assignment_id)
        next_assignments = [assignment_id | assignment_ids]
        next_work_items = if work_item_id, do: [work_item_id | work_item_ids], else: work_item_ids

        case successor_marker_count_in_txn(txn, assignment_id) do
          0 ->
            {Enum.reverse(next_assignments), Enum.uniq(next_work_items), Enum.uniq(carried_ids)}

          1 ->
            case parse_successor_suffix(subject) do
              {:ok, predecessor_id, ids} ->
                successor_chain_in_txn!(
                  txn,
                  predecessor_id,
                  next_visited,
                  next_assignments,
                  next_work_items,
                  ids ++ carried_ids
                )

              :error ->
                invalid_successor_chain!()
            end

          _ ->
            invalid_successor_chain!()
        end
    end
  end

  defp successor_marker_count_in_txn(txn, assignment_id) do
    [[count]] =
      Txn.q(
        txn,
        "SELECT COUNT(*) FROM condition_facts WHERE kind = 'assignment-successor-created' AND scope = ?1 AND origin = 'process:tightbeam'",
        [assignment_id]
      )

    count
  end

  defp parse_successor_suffix(subject) do
    pattern =
      ~r/\n\nRuled-but-unconsumed decisions carried from (asg_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}): (none|dr_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}(?:, dr_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})*)\z/u

    case Regex.run(pattern, subject) do
      [_, predecessor_id, "none"] ->
        {:ok, predecessor_id, []}

      [_, predecessor_id, ids] ->
        {:ok, predecessor_id, String.split(ids, ", ")}

      _ ->
        :error
    end
  end

  defp invalid_successor_chain!,
    do:
      successor_error!(
        "invalid_successor_chain",
        "successor chain is missing, malformed, repeated, or cyclic"
      )

  defp successor_error!(code, message), do: throw({:successor_error, error(code, message)})

  defp resolve_work_item_id_in_txn(txn, assignment_id, visited) do
    if MapSet.member?(visited, assignment_id) do
      nil
    else
      case Txn.q(
             txn,
             "SELECT workItemId, reviewsAssignmentId FROM assignments WHERE id = ?1",
             [assignment_id]
           ) do
        [[work_item_id, _reviews_assignment_id]] when not is_nil(work_item_id) ->
          work_item_id

        [[nil, nil]] ->
          nil

        [[nil, reviews_assignment_id]] ->
          resolve_work_item_id_in_txn(
            txn,
            reviews_assignment_id,
            MapSet.put(visited, assignment_id)
          )

        [] ->
          nil
      end
    end
  end

  defp assert_work_item_open!(_txn, _call, nil), do: :ok

  defp assert_work_item_open!(txn, call, work_item_id) do
    case Map.get(call, :on_work_item_interlock) do
      fun when is_function(fun, 1) -> fun.(txn)
      _ -> :ok
    end

    case Tightbeam.WorkItems.state_in_txn(txn, work_item_id) do
      "open" -> :ok
      _ -> throw({:work_item_not_open, work_item_id})
    end
  end

  defp attest_in_txn(txn, call) do
    prepared = AttestEvidence.prepare_in_txn!(txn, Map.put_new(call, :verb, "attest"))

    result =
      with {:ok, prepared} <- require_producer_commit_refs_after_evidence(txn, prepared),
           {:ok, prepared} <- validate_revision_binding_in_txn(txn, prepared) do
        if prepared.params[:kind] == "verdict",
          do: verdict_in_txn(txn, prepared),
          else: lifecycle_attest_in_txn(txn, prepared)
      end

    # FYI lines stored with the attest are also returned at the top level.
    result =
      case result do
        %{attest: %{fyi: [_ | _] = fyi}} = accepted when not is_map_key(accepted, :code) ->
          Map.put(accepted, :fyi, fyi)

        other ->
          other
      end

    if prepared.params[:kind] == "verdict" and prepared.params[:verdict_kind] == "verified" and
         prepared.params[:commit_refs] in [nil, []] and
         not is_nil(prepared[:validated_operational_evidence]) and
         is_map(result) and not Map.has_key?(result, :code) do
      Logger.warning(
        "verified_artifact_only assignmentId=#{prepared.params[:assignment_id]} " <>
          "artifactId=#{prepared.params[:artifact_id]}"
      )
    end

    result
  end

  # A holder verification with neither commit refs nor validated operational
  # evidence is recorded with an FYI (spec row A5).
  defp require_producer_commit_refs_after_evidence(txn, call) do
    if call.params[:kind] == "verdict" and call.params[:verdict_kind] == "verified" and
         call.params[:commit_refs] in [nil, []] and
         is_nil(call[:validated_operational_evidence]) do
      case Txn.q(txn, "SELECT holderKey,reviewsAssignmentId FROM assignments WHERE id=?1", [
             call.params[:assignment_id]
           ]) do
        [[holder, nil]] when call.principal == {:session, holder} ->
          {:ok, RecordFyis.note(call, "this verified verdict carries no commit refs")}

        _ ->
          {:ok, call}
      end
    else
      {:ok, call}
    end
  end

  defp validate_revision_binding_in_txn(txn, call) do
    artifact_id = call.params[:artifact_id]
    hash = call.params[:content_sha256]

    cond do
      is_nil(artifact_id) and is_nil(hash) ->
        {:ok, call}

      is_nil(artifact_id) or is_nil(hash) ->
        error("invalid_revision_binding", "artifact and sha256 must be supplied together")

      call.params[:kind] != "verdict" ->
        error(
          "invalid_revision_binding",
          "artifact revision binding is valid only for verdict attests"
        )

      not (is_binary(artifact_id) and artifact_id != "" and is_binary(hash) and hash != "") ->
        error("invalid_revision_binding", "artifact and sha256 must be nonblank text")

      call[:validated_operational_evidence] != nil ->
        {:ok, call}

      true ->
        revision_binding_facts_in_txn(txn, call, artifact_id, hash)
    end
  end

  # Spec rows A7 and A8. A missing artifact or one owned by another user stays
  # a refusal; a binding to another producer or another recorded hash is
  # recorded with FYIs naming both sides.
  defp revision_binding_facts_in_txn(txn, call, artifact_id, hash) do
    card_id = call.params[:assignment_id]

    rows =
      Txn.q(
        txn,
        """
        SELECT art.contentSha256, art.producedByAssignmentId, art.workItemId,
               COALESCE(wi.ownerUserId, creator.ownerUserId),
               card.reviewsAssignmentId, card.workItemId, card.holderKey, holder.ownerUserId
        FROM artifacts art
        JOIN assignments card ON card.id=?1
        JOIN sessions holder ON holder.sessionKey=card.holderKey
        LEFT JOIN work_items wi ON wi.id=art.workItemId
        LEFT JOIN sessions creator ON creator.sessionKey=art.createdBySession
        WHERE art.artifactId=?2
        """,
        [card_id, artifact_id]
      )

    case rows do
      [
        [
          recorded_hash,
          producer_id,
          artifact_item,
          artifact_owner,
          reviews_id,
          card_item,
          holder,
          holder_owner
        ]
      ]
      when is_binary(artifact_owner) and artifact_owner == holder_owner ->
        producer_owner =
          case producer_id &&
                 Txn.q(
                   txn,
                   """
                   SELECT s.ownerUserId FROM assignments p
                   JOIN sessions s ON s.sessionKey=p.holderKey WHERE p.id=?1
                   """,
                   [producer_id]
                 ) do
            [[owner]] -> owner
            _ -> artifact_owner
          end

        if producer_owner != artifact_owner do
          revision_binding_unavailable()
        else
          by =
            case call.principal do
              {:session, session} -> session
              {:user, user} -> user
              _ -> nil
            end

          call =
            cond do
              not is_nil(reviews_id) and producer_id == reviews_id ->
                call

              not is_nil(reviews_id) and producer_id == card_id ->
                RecordFyis.note(
                  call,
                  "artifact #{artifact_id} was produced by this review card, " <>
                    "not by assignment #{reviews_id} that it reviews"
                )

              not is_nil(reviews_id) ->
                RecordFyis.note(
                  call,
                  "artifact #{artifact_id} was produced by #{producer_text(producer_id)}, " <>
                    "not by this assignment or the assignment this card reviews"
                )

              producer_id != card_id ->
                RecordFyis.note(
                  call,
                  "artifact #{artifact_id} was produced by #{producer_text(producer_id)}, " <>
                    "not by this assignment or the assignment this card reviews"
                )

              artifact_item != card_item ->
                RecordFyis.note(
                  call,
                  "artifact #{artifact_id} is on work item #{artifact_item || "none"}; " <>
                    "this assignment is on work item #{card_item || "none"}"
                )

              by != holder ->
                RecordFyis.note(
                  call,
                  "artifact #{artifact_id} was produced by this assignment; " <>
                    "this verdict is filed by #{by}, not its holder #{holder}"
                )

              call.params[:verdict_kind] != "verified" ->
                RecordFyis.note(
                  call,
                  "artifact #{artifact_id} was produced by this assignment; " <>
                    "it is bound here to a #{call.params[:verdict_kind]} verdict, " <>
                    "not a holder verified verdict"
                )

              true ->
                call
            end

          call =
            if recorded_hash == hash,
              do: call,
              else:
                RecordFyis.note(
                  call,
                  "artifact #{artifact_id} is recorded with sha256 #{recorded_hash || "none"}; " <>
                    "this verdict cites sha256 #{hash}"
                )

          {:ok, call}
        end

      _ ->
        revision_binding_unavailable()
    end
  end

  defp producer_text(nil), do: "no recorded assignment"
  defp producer_text(producer_id), do: "assignment #{producer_id}"

  defp revision_binding_unavailable,
    do:
      error(
        "invalid_revision_binding",
        "expected an artifact produced by this assignment for holder verification, " <>
          "or by the assignment reviewed by this review card"
      )

  defp lifecycle_attest_in_txn(txn, call) do
    assignment_id = call.params[:assignment_id]

    case fetch_assignment(txn, assignment_id) do
      nil ->
        error("unknown_assignment", "unknown assignment: #{assignment_id}")

      %{holderKey: holder} = assignment ->
        # Any session, user or automation may record what happened; the row
        # names who filed it.
        cond do
          assignment.state != "open" and call.params[:kind] == "cannot-proceed" ->
            cannot_proceed_closed(assignment.outcome)

          assignment.state != "open" ->
            assignment_closed()

          true ->
            with :ok <- valid_kind(call.params[:kind]),
                 :ok <- valid_cannot_proceed_reason(call.params),
                 :ok <- valid_note(call.params[:note]),
                 :ok <- absent_verdict_kind(call.params[:verdict_kind]),
                 :ok <- valid_release_tuple_for_kind(call.params),
                 {:ok, call} <- applicable_code_completion_in_txn(txn, assignment, call) do
              if Txn.q(txn, "SELECT 1 FROM assignments WHERE id = ?1 AND state = 'open'", [
                   assignment_id
                 ]) != [[1]],
                 do: raise(TransitionRace)

              case call.params.kind do
                "cannot-proceed" ->
                  case standing_cannot_proceed(txn, assignment_id) do
                    %{} = prior ->
                      cannot_proceed_replay(call.params, assignment, prior)

                    nil ->
                      case latest_cannot_proceed(txn, assignment_id) do
                        nil ->
                          insert_and_apply_lifecycle_attest(txn, call, assignment, holder)

                        %{state: "settled"} = prior ->
                          if same_cannot_proceed_filing?(call.params, prior) do
                            cannot_proceed_replay(call.params, assignment, prior)
                          else
                            insert_and_apply_lifecycle_attest(txn, call, assignment, holder)
                          end

                        prior ->
                          cannot_proceed_replay(call.params, assignment, prior)
                      end
                  end

                "completion" ->
                  case standing_cannot_proceed(txn, assignment_id) do
                    nil ->
                      case latest_completion_blocking_verdict_in_txn(txn, assignment_id) do
                        nil ->
                          insert_and_apply_lifecycle_attest(txn, call, assignment, holder)

                        {blocking_kind, blocking_attest_id} ->
                          # Spec row A3: the completion is recorded with an FYI.
                          call =
                            RecordFyis.note(
                              call,
                              "the latest state verdict on this assignment is #{blocking_kind} " <>
                                "(#{blocking_attest_id}) with no later cleared verdict"
                            )

                          insert_and_apply_lifecycle_attest(txn, call, assignment, holder)
                      end

                    _standing ->
                      error(
                        "cannot_proceed_standing",
                        "assignment completion is blocked while cannot-proceed is standing; its exact configured release fact must settle it before completion"
                      )
                  end

                _other ->
                  insert_and_apply_lifecycle_attest(txn, call, assignment, holder)
              end
            end
        end
    end
  end

  defp insert_and_apply_lifecycle_attest(txn, call, assignment, holder) do
    case validate_new_wait_attest(call.params) do
      :ok -> record_lifecycle_attest(txn, call, assignment, holder)
      {:error, refusal} -> refusal
    end
  end

  defp validate_new_wait_attest(%{kind: "cannot-proceed"} = params),
    do: Tightbeam.WaitReason.validate(params[:note], "--note")

  defp validate_new_wait_attest(_params), do: :ok

  defp record_lifecycle_attest(txn, call, assignment, holder) do
    admitted =
      call
      |> Map.put_new(:verb, "attest")
      |> Map.put_new(:rules_prechecked, true)
      |> then(&Mementos.admit_in_txn!(txn, &1))

    attest = insert_attest(txn, admitted, assignment.id)
    Mementos.append_inline!(txn, "attest", attest.id, admitted)
    Wakes.record_terminal_handoff_action_in_txn(txn, holder, attest)
    result = apply_lifecycle_attest(txn, admitted, assignment, attest)

    txn
    |> file_attest_condition_fact(assignment, attest, result)
    |> Map.put(:memento_close_effects, admitted.memento_close_effects)
  end

  defp apply_lifecycle_attest(txn, %{params: %{kind: "progress"}}, assignment, attest) do
    append_attest_marker(txn, attest)
    %{assignment: assignment, attest: attest}
  end

  defp apply_lifecycle_attest(
         txn,
         %{params: %{kind: "cannot-proceed"}} = call,
         assignment,
         attest
       ),
       do: cannot_proceed_in_txn(txn, call, assignment, attest)

  defp apply_lifecycle_attest(
         txn,
         %{params: %{kind: "completion"}, review_pending: true} = call,
         assignment,
         attest
       ) do
    case completion_review_conclusion_in_txn(txn, assignment) do
      "reviewed-clean" ->
        completion_call = Map.delete(call, :review_pending)
        close_completed_assignment_in_txn(txn, completion_call, assignment, attest)

      "changes-requested" ->
        schedule_author_review_changes_in_txn(txn, assignment, attest)
        append_attest_marker(txn, attest)
        %{assignment: assignment, attest: attest}

      _ ->
        append_attest_marker(txn, attest)
        %{assignment: assignment, attest: attest}
    end
  end

  defp apply_lifecycle_attest(txn, call, assignment, attest) do
    close_completed_assignment_in_txn(txn, call, assignment, attest)
  end

  defp close_assignment_row_in_txn(txn, assignment_id, item_id, close) do
    position = CaptureStage.position_in_txn(txn, "assignment.state", "update")

    Txn.q(
      txn,
      """
      UPDATE assignments SET state='closed', outcome=?2, closedAt=?3,
        closedByUser=?4, closedBySession=?5, closedByProcess=?6, closingAttestId=?7
      WHERE id=?1 AND state='open'
      """,
      [
        assignment_id,
        close.outcome,
        close.at,
        close[:by_user],
        close[:by_session],
        close[:by_process],
        close[:closing_attest]
      ]
    )

    if Txn.changes(txn) != 1, do: raise(TransitionRace)

    stage =
      CaptureStage.match_update_in_txn(
        txn,
        "assignment.state",
        position,
        assignment_id,
        "open",
        "closed"
      )

    source =
      Map.put(
        close.source,
        :after,
        Tightbeam.RowReactions.Snapshot.assignment(txn, assignment_id)
      )

    Tightbeam.WorkItems.observe_coverage_in_txn(txn, item_id, source)
    stage
  end

  defp close_assignment_in_txn(txn, assignment_id, work_item_id, close, after_row_close) do
    reaction_before = Tightbeam.RowReactions.Snapshot.assignment(txn, assignment_id)
    close = put_in(close.source[:before], reaction_before)

    # Notice admission sees the closed row and coverage, before disposals run.
    stage = close_assignment_row_in_txn(txn, assignment_id, work_item_id, close)
    result = after_row_close.(reaction_before, stage)
    liveness_trigger = disposition_liveness_trigger!(txn, work_item_id)

    if close.blocker_disposition do
      {actor, kind} = close.blocker_disposition

      settle_cannot_proceed_by_disposition_in_txn(
        txn,
        assignment_id,
        actor,
        close.at,
        %{kind: kind, id: close.source.id},
        liveness_trigger
      )
    end

    disposition =
      assignment_disposition_command(assignment_id, close.requester, liveness_trigger)

    RailRemedy.dispose_assignment_in_txn(txn, assignment_id, disposition)
    Supervision.assignment_closed_in_txn(txn, assignment_id)

    result
  end

  defp close_completed_assignment_in_txn(txn, call, assignment, attest) do
    close = %{
      outcome: "completed",
      at: attest.ts,
      by_session: attest.bySession,
      by_user: attest.byUser,
      closing_attest: attest.id,
      requester: "tightbeam:assignments",
      blocker_disposition: {principal_id(call.principal), "completion_attest"},
      source: %{kind: "attest", id: attest.id, at: attest.ts, principal: call.principal}
    }

    closed_assignment =
      close_assignment_in_txn(txn, assignment.id, assignment.workItemId, close, fn before,
                                                                                   stage ->
        closed_assignment = fetch_assignment!(txn, assignment.id)
        admit_completion_notice!(txn, assignment.id, before, stage)
        closed_assignment
      end)

    append_attest_marker(txn, attest)
    append_assignment_marker(txn, closed_assignment, :closed)
    %{assignment: closed_assignment, attest: attest}
  end

  defp admit_completion_notice!(txn, assignment_id, reaction_before, stage) do
    case Wakes.admit_terminal_notification_in_txn(txn, assignment_id, reaction_before, stage) do
      {:ok, _wake} ->
        :ok

      {:error, refusal} ->
        raise TerminalNotificationRefused, code: refusal.code, message: refusal.message
    end
  end

  defp cannot_proceed_in_txn(txn, call, assignment, attest) do
    release_kind = call.params[:release_fact_kind]
    release_scope = call.params[:release_fact_scope]
    release_principal = call.params[:release_fact_principal_ref]

    case standing_cannot_proceed(txn, assignment.id) do
      nil ->
        condition_id = id("cp_")
        opener_ref = assignment_opener_ref(assignment)
        target = assignment_opener_session(txn, assignment)

        disposer_ref =
          if is_binary(assignment.currentOpenerSessionKey),
            do: "session:" <> assignment.currentOpenerSessionKey,
            else: opener_ref

        [[asker_owner]] =
          Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [
            assignment.holderKey
          ])

        target_owner =
          if is_nil(assignment.openedByUser) and is_nil(assignment.openedBySession) do
            {_recipient, owner} = process_notification_recipient_in_txn(txn, assignment.id)
            owner
          else
            [[owner]] =
              Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [target])

            owner
          end

        %{request: request, wake: wake} =
          Escalation.file_agent_request_in_txn(txn, %{
            asker_session_key: assignment.holderKey,
            owner_user_id: asker_owner,
            asked: %{session_key: target, owner_user_id: target_owner},
            asked_of_role: nil,
            role_fallback: false,
            concise_ask: "Resolve or dispose the blocked assignment.",
            question:
              "Assignment #{assignment.id} cannot proceed: #{attest.note}. " <>
                "Resolve or dispose this exact assignment; condition #{condition_id} remains standing until then.",
            assignment_id: assignment.id,
            verb: "cannot-proceed"
          })

        Txn.q(
          txn,
          """
          INSERT INTO assignment_cannot_proceed
            (id, assignmentId, attestId, decisionRequestId, decisionWakeId, openerRef,
             disposerRef, reason,
             releaseFactKind, releaseFactScope, releaseFactPrincipalRef, state, createdAt)
          VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?12, ?7, ?8, ?9, ?10, 'standing', ?11)
          """,
          [
            condition_id,
            assignment.id,
            attest.id,
            request.id,
            wake.wake_id,
            opener_ref,
            attest.note,
            release_kind,
            release_scope,
            release_principal,
            attest.ts,
            disposer_ref
          ]
        )

        append_attest_marker(txn, attest)

        %{
          assignment: assignment,
          attest: attest,
          cannotProceed: cannot_proceed_row(txn, condition_id),
          decisionRequest: request,
          decisionWake: wake
        }

      prior ->
        raise "cannot-proceed replay reached after attest insertion: #{prior.id}"
    end
  end

  defp cannot_proceed_replay(params, assignment, prior) do
    if same_cannot_proceed_filing?(params, prior) do
      %{assignment: assignment, cannotProceed: prior, replayed: true}
    else
      error(
        "cannot_proceed_conflict",
        "assignment already has a different cannot-proceed record"
      )
    end
  end

  defp same_cannot_proceed_filing?(params, prior) do
    supplied =
      {params[:note], params[:release_fact_kind], params[:release_fact_scope],
       params[:release_fact_principal_ref]}

    recorded =
      {prior.reason, prior.releaseFactKind, prior.releaseFactScope, prior.releaseFactPrincipalRef}

    supplied == recorded
  end

  defp latest_cannot_proceed(txn, assignment_id) do
    case Txn.q(
           txn,
           """
           SELECT id, assignmentId, attestId, decisionRequestId, decisionWakeId, openerRef,
                  disposerRef, reason,
                  releaseFactKind, releaseFactScope, releaseFactPrincipalRef, state,
                  createdAt, settledAt, settlementKind, settlementFactId, settledBy
           FROM assignment_cannot_proceed
           WHERE assignmentId=?1
           ORDER BY createdAt DESC, id DESC
           LIMIT 1
           """,
           [assignment_id]
         ) do
      [row] -> cannot_proceed(row)
      [] -> nil
    end
  end

  defp standing_cannot_proceed(txn, assignment_id) do
    case Txn.q(
           txn,
           """
           SELECT id, assignmentId, attestId, decisionRequestId, decisionWakeId, openerRef,
                  disposerRef, reason,
                  releaseFactKind, releaseFactScope, releaseFactPrincipalRef, state,
                  createdAt, settledAt, settlementKind, settlementFactId, settledBy
           FROM assignment_cannot_proceed
           WHERE assignmentId=?1 AND state='standing'
           LIMIT 1
           """,
           [assignment_id]
         ) do
      [row] -> cannot_proceed(row)
      [] -> nil
    end
  end

  defp cannot_proceed_row(txn, condition_id) do
    [row] =
      Txn.q(
        txn,
        """
        SELECT id, assignmentId, attestId, decisionRequestId, decisionWakeId, openerRef,
               disposerRef, reason,
               releaseFactKind, releaseFactScope, releaseFactPrincipalRef, state,
               createdAt, settledAt, settlementKind, settlementFactId, settledBy
        FROM assignment_cannot_proceed WHERE id=?1
        """,
        [condition_id]
      )

    cannot_proceed(row)
  end

  defp cannot_proceed(row) do
    [
      id,
      assignment_id,
      attest_id,
      decision_request_id,
      decision_wake_id,
      opener_ref,
      disposer_ref,
      reason,
      release_kind,
      release_scope,
      release_principal,
      state,
      created_at,
      settled_at,
      settlement_kind,
      settlement_fact_id,
      settled_by
    ] = row

    %{
      id: id,
      assignmentId: assignment_id,
      attestId: attest_id,
      decisionRequestId: decision_request_id,
      decisionWakeId: decision_wake_id,
      openerRef: opener_ref,
      disposerRef: disposer_ref,
      reason: reason,
      releaseFactKind: release_kind,
      releaseFactScope: release_scope,
      releaseFactPrincipalRef: release_principal,
      state: state,
      createdAt: created_at,
      settledAt: settled_at,
      settlementKind: settlement_kind,
      settlementFactId: settlement_fact_id,
      settledBy: settled_by
    }
  end

  defp assignment_opener_ref(%{openedBySession: session}) when is_binary(session),
    do: "session:" <> session

  defp assignment_opener_ref(%{openedByUser: user}) when is_binary(user), do: "user:" <> user

  defp assignment_opener_ref(_assignment), do: nil

  defp assignment_opener_session(_txn, %{currentOpenerSessionKey: session})
       when is_binary(session),
       do: session

  defp assignment_opener_session(_txn, %{openedBySession: session}) when is_binary(session),
    do: session

  defp assignment_opener_session(_txn, %{openedByUser: user}) when is_binary(user),
    do: Org.personal_session_key(user)

  defp assignment_opener_session(txn, assignment) do
    case process_notification_recipient_in_txn(txn, assignment.id) do
      {recipient, _owner} -> recipient
      nil -> nil
    end
  end

  @doc false
  def process_notification_recipient_in_txn(txn, assignment_id) do
    case Tightbeam.SessionReparent.current_coordination_parent(txn, assignment_id) do
      nil ->
        case Txn.q(
               txn,
               "SELECT w.ownerUserId FROM assignments a JOIN work_items w ON w.id=a.workItemId WHERE a.id=?1",
               [assignment_id]
             ) do
          [[owner]] ->
            {Org.personal_session_key(owner), owner}

          [] ->
            owner = process_event_in_txn(txn, assignment_id)["ownerUserId"]
            {Org.personal_session_key(owner), owner}
        end

      parent ->
        [[owner]] = Txn.q(txn, "SELECT ownerUserId FROM sessions WHERE sessionKey=?1", [parent])
        {parent, owner}
    end
  end

  defp verdict_in_txn(txn, call) do
    assignment_id = call.params[:assignment_id]

    case fetch_assignment(txn, assignment_id) do
      nil ->
        error("unknown_assignment", "unknown assignment: #{assignment_id}")

      assignment ->
        case late_ruling_receipt_request_id(call.params[:verdict_kind]) do
          {:ok, request_id} ->
            late_ruling_receipt_in_txn(txn, call, assignment, request_id)

          :ordinary ->
            cond do
              assignment.state != "open" ->
                assignment_closed()

              not is_nil(assignment.reviewsAssignmentId) and
                  call.principal != {:session, assignment.holderKey} ->
                error("not_holder", "assignment is held by session #{assignment.holderKey}")

              true ->
                with :ok <- valid_verdict_kind(call.params[:verdict_kind]),
                     :ok <- valid_note(call.params[:note]),
                     {by_user, by_session} = opener(call.principal),
                     :ok <-
                       Wakes.validate_verification_verdict_in_txn(txn, %{
                         assignment_id: assignment_id,
                         verdict_kind: call.params[:verdict_kind],
                         wait_id: call.params[:wait_id],
                         by_user: by_user,
                         by_session: by_session
                       }) do
                  if Txn.q(txn, "SELECT 1 FROM assignments WHERE id = ?1 AND state = 'open'", [
                       assignment_id
                     ]) != [[1]],
                     do: raise(TransitionRace)

                  admitted =
                    call
                    |> Map.put_new(:verb, "attest")
                    |> Map.put_new(:rules_prechecked, true)
                    |> then(&Mementos.admit_in_txn!(txn, &1))

                  attest = insert_attest(txn, admitted, assignment_id)
                  Mementos.append_inline!(txn, "attest", attest.id, admitted)

                  :ok =
                    Wakes.verification_verdict_in_txn(txn, %{
                      assignment_id: assignment_id,
                      verdict_kind: attest.verdictKind,
                      wait_id: attest.waitId,
                      by_user: attest.byUser,
                      by_session: attest.bySession,
                      attest_id: attest.id
                    })

                  :ok = settle_reviewed_assignment_in_txn(txn, call, assignment, attest)

                  append_attest_marker(txn, attest)

                  result = %{
                    assignment: assignment,
                    attest: attest,
                    memento_close_effects: admitted.memento_close_effects
                  }

                  file_attest_condition_fact(txn, assignment, attest, result)
                else
                  {:error, error} -> error
                  %{code: _} = error -> error
                end
            end
        end
    end
  end

  defp settle_reviewed_assignment_in_txn(
         _txn,
         _call,
         %{reviewsAssignmentId: producer_id},
         _review_attest
       )
       when not is_binary(producer_id),
       do: :ok

  defp settle_reviewed_assignment_in_txn(txn, call, review_assignment, review_attest) do
    case fetch_assignment(txn, review_assignment.reviewsAssignmentId) do
      %{id: producer_id} = producer ->
        case latest_completion_attest_in_txn(txn, producer_id) do
          %{id: _completion_id} = completion ->
            case completion_review_conclusion_in_txn(txn, producer) do
              "reviewed-clean" ->
                settle_completed_assignment_after_review_in_txn(
                  txn,
                  call,
                  producer,
                  completion
                )

              "changes-requested" ->
                reopen_completed_assignment_for_review_in_txn(
                  txn,
                  call,
                  producer,
                  review_assignment,
                  review_attest
                )

              _ ->
                :ok
            end

          _ ->
            :ok
        end

      _ ->
        :ok
    end
  end

  defp settle_completed_assignment_after_review_in_txn(txn, call, producer, completion) do
    qualified? =
      if producer.effectKind == "code" do
        verification =
          latest_verification_conclusion_in_txn(txn, producer.id, producer.holderKey)

        review = latest_review_conclusion_in_txn(txn, producer.id)

        match?(
          %{kind: "verified", holder: holder} when holder == producer.holderKey,
          verification
        ) and
          match?(
            %{kind: "reviewed-clean", holder: holder} when holder != producer.holderKey,
            review
          )
      else
        true
      end

    # Informational FYIs do not qualify or veto this automatic transition.
    if producer.state == "open" and
         not completion_superseded_by_reopening?(txn, producer.id, completion) and
         qualified? do
      close_completed_assignment_in_txn(txn, call, producer, completion)
    end

    :ok
  end

  # A reopening starts a new round: the completion that closed the earlier
  # round, or any completion recorded before the reopening, no longer stands for
  # the reopened assignment. A clean review must not close the reopened row with
  # it; the holder records a fresh completion instead.
  defp completion_superseded_by_reopening?(txn, assignment_id, completion) do
    Txn.q(
      txn,
      """
      SELECT 1 FROM assignment_reopenings
      WHERE assignmentId=?1 AND (ts > ?2 OR priorClosingAttestId=?3)
      LIMIT 1
      """,
      [assignment_id, completion.ts, completion.id]
    ) != []
  end

  defp reopen_completed_assignment_for_review_in_txn(
         txn,
         call,
         producer,
         review_assignment,
         review_attest
       ) do
    producer =
      if producer.state == "closed" and producer.outcome == "completed" and
           reopen_holder_active(txn, producer) == :ok and
           reopen_work_item_open(txn, producer) == :ok do
        reopen_call =
          Map.put(
            call,
            :params,
            Map.merge(call.params, %{
              assignment_id: producer.id,
              reason:
                "Independent review #{review_assignment.id} requested changes on " <>
                  "the completed assignment."
            })
          )

        apply_reopen(txn, reopen_call, producer, :review)
      else
        producer
      end

    schedule_author_review_changes_in_txn(txn, producer, review_attest)
    :ok
  end

  defp schedule_author_review_changes_in_txn(txn, assignment, review_attest) do
    recipient =
      if assignment.state == "open" do
        {:ok, %{session_key: assignment.holderKey}}
      else
        Tightbeam.RailRemedy.review_notice_recipient_in_txn(txn, assignment.id)
      end

    case recipient do
      {:ok, %{session_key: session_key}} ->
        next_step =
          if assignment.state == "open",
            do: "address the review and record the next result.",
            else:
              "the assignment was not reopened; reassign the requested changes " <>
                "and reopen the work item first if needed."

        Wakes.schedule_in_txn(txn, %{
          session_key: session_key,
          origin: "remedy:completion-requires-review",
          creator_session_key: review_attest.bySession,
          prompt:
            "Independent review #{review_attest.id} requested changes to assignment #{assignment.id}; " <>
              next_step,
          due_at: now(),
          assignment_id: assignment.id,
          work_item_id: assignment.workItemId,
          class: "input-needed"
        })

      {:error, reason} ->
        Logger.warning(
          "review changes notice for assignment #{assignment.id} undelivered: #{inspect(reason)}"
        )
    end

    :ok
  end

  # Closing evidence belongs to the holder. An opener may also report the
  # result while review is pending, but that report cannot replace the
  # holder's completion in the exact terminal-notification relation.
  defp latest_completion_attest_in_txn(txn, assignment_id) do
    case Txn.q(
           txn,
           """
           SELECT id,assignmentId,kind,verdictKind,note,bySession,byUser,producer,
             producerCommand,byHarness,byProvider,commitRefs,artifactId,contentSha256,
             waitId,ts
           FROM attests
           WHERE assignmentId=?1 AND kind='completion'
             AND bySession=(SELECT holderKey FROM assignments WHERE id=?1)
             AND byUser IS NULL
           ORDER BY ts DESC,rowid DESC
           LIMIT 1
           """,
           [assignment_id]
         ) do
      [row] -> attest(row)
      [] -> nil
    end
  end

  defp completion_review_conclusion_in_txn(txn, assignment) do
    case latest_review_conclusion_in_txn(txn, assignment.id) do
      %{kind: kind, holder: review_holder}
      when review_holder != assignment.holderKey and
             kind in ["reviewed-clean", "changes-requested"] ->
        kind

      _ ->
        nil
    end
  end

  # These facts report the exact card-level attest that was filed. They do not
  # claim that a PR or a session independently reached a state: completion is
  # the holder's landed report, review conclusions are scoped to the card that
  # the review card names, and blocked is an explicit blocked/cannot-proceed
  # attest.
  defp file_attest_condition_fact(_txn, _assignment, _attest, %{code: _} = result),
    do: result

  defp file_attest_condition_fact(txn, assignment, attest, result) do
    fact_identity =
      case {attest.kind, attest.verdictKind, assignment.reviewsAssignmentId} do
        {"completion", _, _} ->
          {"assignment-landed", assignment.id}

        {"cannot-proceed", _, _} ->
          {"assignment-blocked", assignment.id}

        {"verdict", verdict, reviewed_assignment}
        when is_binary(reviewed_assignment) and verdict in @review_conclusion_verdict_kinds ->
          {"assignment-reviewed", reviewed_assignment}

        {"verdict", "blocked", _} ->
          {"assignment-blocked", assignment.id}

        _ ->
          nil
      end

    case fact_identity do
      {kind, scope} ->
        fact =
          ConditionFacts.file_in_txn(txn, %{
            kind: kind,
            scope: scope,
            origin: "process:tightbeam",
            owner_user_id: assignment_owner_in_txn(txn, scope)
          })

        deliveries = ConditionFacts.recognize_in_txn(txn, fact.fact_id)

        result
        |> Map.put(:fact, fact)
        |> Map.put(:condition_wake_hint, ConditionFacts.wake_hint(kind, scope))
        |> Map.put(:condition_fact_deliveries, deliveries)

      nil ->
        result
    end
  end

  defp complete_attest_condition_fact_deliveries(
         db,
         scheduler,
         %{condition_fact_deliveries: deliveries, fact: %{fact_id: fact_id}} = result
       ) do
    ConditionFacts.complete_deliveries(db, scheduler, deliveries)

    try do
      Wakes.fire_matching(scheduler, fact_id)
    catch
      :exit, reason ->
        Logger.warning(
          "Assignment attest condition fact delivery failed to notify scheduler (#{exit_class(reason)})"
        )

        :ok
    end

    Map.delete(result, :condition_fact_deliveries)
  end

  defp complete_attest_condition_fact_deliveries(_db, _scheduler, result), do: result

  defp late_ruling_receipt_request_id(verdict_kind) when is_binary(verdict_kind) do
    case Regex.run(
           ~r/^ruling-consumed:(dr_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12})$/u,
           verdict_kind
         ) do
      [_, request_id] -> {:ok, request_id}
      _ -> :ordinary
    end
  end

  defp late_ruling_receipt_request_id(_), do: :ordinary

  defp late_ruling_receipt_in_txn(txn, call, assignment, request_id) do
    with :ok <-
           Escalation.late_ruling_receipt_context_in_txn(
             txn,
             request_id,
             assignment.id,
             call.principal
           ),
         {:ok, target} <- late_ruling_receipt_call_target(call.params) do
      verdict_kind = "ruling-consumed:" <> request_id

      case late_ruling_receipt_rows_in_txn(txn, assignment.id, verdict_kind) do
        [] ->
          resolved_call = put_in(call, [:params, :verdict_kind], verdict_kind)
          attest = insert_attest(txn, resolved_call, assignment.id, true)

          append_attest_marker(txn, attest)
          %{assignment: assignment, attest: attest}

        [attest] ->
          if stored_late_ruling_receipt_target(attest) == target do
            %{assignment: assignment, attest: attest}
          else
            ruling_consumption_conflict()
          end

        _ ->
          ruling_consumption_conflict()
      end
    else
      :not_found -> error("not_found", "decision request not found")
      %{code: _} = error -> error
    end
  end

  defp late_ruling_receipt_call_target(params) do
    refs = params[:commit_refs]
    note = params[:note]

    case {refs, note} do
      {[ref], nil} ->
        {:ok, {:commit, normalize_commit_ref(ref)}}

      {refs, note} when refs in [nil, []] and is_binary(note) ->
        prefix = "operational-action: "

        if String.starts_with?(note, prefix) and
             note |> String.replace_prefix(prefix, "") |> String.trim() != "" and
             note |> String.codepoints() |> length() <= 2000 do
          {:ok, {:operational_action, note}}
        else
          invalid_ruling_consumption_target()
        end

      _ ->
        invalid_ruling_consumption_target()
    end
  end

  defp stored_late_ruling_receipt_target(%{commitRefs: [ref], note: nil}),
    do: {:commit, normalize_commit_ref(ref)}

  defp stored_late_ruling_receipt_target(%{commitRefs: refs, note: note})
       when refs in [nil, []],
       do: {:operational_action, note}

  defp stored_late_ruling_receipt_target(_), do: :invalid

  defp normalize_commit_ref(ref),
    do: Map.new(ref, fn {key, value} -> {to_string(key), value} end)

  defp invalid_ruling_consumption_target,
    do:
      error(
        "invalid_ruling_consumption_target",
        "ruling consumption requires one verified commit ref or an operational-action note"
      )

  defp ruling_consumption_conflict,
    do:
      error(
        "ruling_consumption_conflict",
        "ruling consumption already has a different durable target"
      )

  defp late_ruling_receipt_rows_in_txn(txn, assignment_id, verdict_kind) do
    txn
    |> Txn.q(
      """
      SELECT id, assignmentId, kind, verdictKind, note, bySession, byUser, producer,
             producerCommand, byHarness, byProvider, commitRefs,
             artifactId, contentSha256, waitId, ts
      FROM attests
      WHERE assignmentId = ?1 AND kind = 'verdict' AND verdictKind = ?2
      ORDER BY ts ASC, id ASC
      """,
      [assignment_id, verdict_kind]
    )
    |> Enum.map(&attest/1)
  end

  defp revoke_in_txn(txn, call) do
    assignment_id = call.params[:assignment_id]

    case fetch_assignment(txn, assignment_id) do
      nil ->
        error("unknown_assignment", "unknown assignment: #{assignment_id}")

      assignment ->
        cond do
          assignment.state != "open" ->
            with :ok <- valid_revocation_reason(call.params[:reason]) do
              if assignment.outcome == "revoked" and
                   assignment.revocationReason == call.params[:reason] and
                   revoked_by?(txn, assignment, call.principal) do
                Map.put(assignment, :revocation_replayed, true)
              else
                assignment_closed()
              end
            end

          true ->
            with :ok <- valid_revocation_reason(call.params[:reason]) do
              # Release and disposition each use a state-qualified CAS. The
              # winner settles the standing row; the other route observes the
              # committed state and contributes no duplicate settlement.
              revoke_explicitly_in_txn(txn, call, assignment)
            end
        end
    end
  end

  defp revoke_explicitly_in_txn(txn, call, assignment) do
    {by_user, by_session} = opener(call.principal)

    revoked_assignment =
      revoke_open_assignment_in_txn(txn, assignment.id, assignment.workItemId, %{
        actor: {by_user, by_session, nil},
        reason: call.params[:reason],
        coverage: %{principal: call.principal},
        requester: "tightbeam:assignments",
        settle_blocker_as: principal_id(call.principal),
        retirement: nil
      })

    append_assignment_marker(txn, revoked_assignment, :revoked)
    revoked_assignment
  end

  defp revoke_open_assignment_in_txn(txn, assignment_id, work_item_id, options) do
    {by_user, by_session, by_process} = options.actor
    closed_at = now()
    revocation_id = id("rev_")
    reopening_id = current_reopening_id(txn, assignment_id)

    Txn.q(
      txn,
      """
      INSERT INTO assignment_revocations
        (id, assignmentId, revokedAt, revokedByUser, revokedBySession, revokedByProcess, reason)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
      """,
      [revocation_id, assignment_id, closed_at, by_user, by_session, by_process, options.reason]
    )

    Txn.q(
      txn,
      """
      INSERT INTO assignment_revocation_generations
        (revocationId, assignmentId, reopeningId)
      VALUES (?1, ?2, ?3)
      """,
      [revocation_id, assignment_id, reopening_id]
    )

    close = %{
      outcome: "revoked",
      at: closed_at,
      by_user: by_user,
      by_session: by_session,
      by_process: by_process,
      requester: options.requester,
      blocker_disposition: options.settle_blocker_as && {options.settle_blocker_as, "revocation"},
      source: Map.merge(options.coverage, %{kind: "revocation", id: revocation_id, at: closed_at})
    }

    close_assignment_in_txn(txn, assignment_id, work_item_id, close, fn before, stage ->
      revoked_assignment =
        case options.retirement do
          {session_key, _marker} ->
            Txn.q(
              txn,
              """
              INSERT INTO assignment_interruptions (assignmentId, sessionKey, reason, ts)
              VALUES (?1, ?2, 'interrupted-by-retire', ?3)
              """,
              [assignment_id, session_key, closed_at]
            )

            nil

          nil ->
            fetch_assignment!(txn, assignment_id)
        end

      admit_revocation_notice!(txn, assignment_id, revocation_id, before, stage)

      if options.retirement do
        {session_key, marker} = options.retirement
        append_substrate(txn, session_key, marker)
      end

      revoked_assignment
    end)
  end

  @doc false
  def reconcile_closed_cannot_proceed_in_txn(%Txn{} = txn) do
    rows =
      Txn.q(
        txn,
        """
        SELECT cp.id, cp.assignmentId, cp.decisionRequestId, cp.decisionWakeId,
               a.outcome, a.closedAt, a.closedByUser, a.closedBySession,
               a.closedByProcess, a.closingAttestId, a.workItemId
        FROM assignment_cannot_proceed cp
        JOIN assignments a ON a.id=cp.assignmentId
        WHERE cp.state='standing' AND a.state='closed'
        ORDER BY cp.createdAt, cp.id
        """
      )

    Enum.reduce(rows, %{settled: [], skipped: []}, fn
      [
        condition_id,
        assignment_id,
        request_id,
        wake_id,
        outcome,
        closed_at,
        closed_by_user,
        closed_by_session,
        closed_by_process,
        closing_attest_id,
        work_item_id
      ],
      report ->
        assignment = %{
          id: assignment_id,
          outcome: outcome,
          closed_at: closed_at,
          closed_by_user: closed_by_user,
          closed_by_session: closed_by_session,
          closed_by_process: closed_by_process,
          closing_attest_id: closing_attest_id
        }

        case closed_assignment_record_in_txn(txn, assignment) do
          {:ok, %{principal: principal} = closure} when is_binary(principal) ->
            case cannot_proceed_disposition_context_in_txn(
                   txn,
                   assignment_id,
                   request_id,
                   wake_id
                 ) do
              :ok ->
                liveness_trigger = disposition_liveness_trigger!(txn, work_item_id)

                :settled =
                  settle_cannot_proceed_by_disposition_in_txn(
                    txn,
                    assignment_id,
                    principal,
                    closed_at,
                    closure,
                    liveness_trigger
                  )

                %{report | settled: [condition_id | report.settled]}

              {:skip, reason} ->
                skipped_cannot_proceed(report, condition_id, assignment_id, reason)
            end

          {:ok, _closure} ->
            skipped_cannot_proceed(report, condition_id, assignment_id, :missing_closing_actor)

          {:skip, reason} ->
            skipped_cannot_proceed(report, condition_id, assignment_id, reason)
        end
    end)
    |> Map.update!(:settled, &Enum.reverse/1)
    |> Map.update!(:skipped, &Enum.reverse/1)
  end

  defp skipped_cannot_proceed(report, condition_id, assignment_id, reason) do
    Map.update!(report, :skipped, fn rows ->
      [%{condition_id: condition_id, assignment_id: assignment_id, reason: reason} | rows]
    end)
  end

  defp closed_assignment_record_in_txn(txn, %{outcome: "completed"} = assignment) do
    case Txn.q(
           txn,
           """
           SELECT ts, byUser, bySession
           FROM attests
           WHERE id=?1 AND assignmentId=?2 AND kind='completion'
           """,
           [assignment.closing_attest_id, assignment.id]
         ) do
      [[closed_at, by_user, by_session]]
      when closed_at == assignment.closed_at and by_user == assignment.closed_by_user and
             by_session == assignment.closed_by_session and
             assignment.closed_by_process == nil ->
        {:ok,
         %{
           kind: "completion_attest",
           id: assignment.closing_attest_id,
           principal: stored_principal(by_user, by_session, nil)
         }}

      [] ->
        {:skip, :missing_closing_completion_attest}

      _ ->
        {:skip, :ambiguous_or_mismatched_closing_completion_attest}
    end
  end

  defp closed_assignment_record_in_txn(txn, %{outcome: "revoked"} = assignment) do
    rows =
      Txn.q(
        txn,
        """
        SELECT r.id, r.reason, r.revokedByUser, r.revokedBySession, r.revokedByProcess
        FROM assignment_revocations r
        JOIN assignment_revocation_generations g ON g.revocationId=r.id
        WHERE g.assignmentId=?1
          AND g.reopeningId IS (
            SELECT reopening.id FROM assignment_reopenings reopening
            WHERE reopening.assignmentId=?1 ORDER BY reopening.id DESC LIMIT 1
          )
          AND r.assignmentId=?1
          AND r.revokedAt IS ?2
          AND r.revokedByUser IS ?3
          AND r.revokedBySession IS ?4
          AND r.revokedByProcess IS ?5
        ORDER BY r.id
        """,
        [
          assignment.id,
          assignment.closed_at,
          assignment.closed_by_user,
          assignment.closed_by_session,
          assignment.closed_by_process
        ]
      )

    case rows do
      [[revocation_id, reason, by_user, by_session, by_process]]
      when is_binary(revocation_id) and is_binary(reason) ->
        if String.starts_with?(revocation_id, "legacy:") or reason == "legacy_unknown" do
          {:skip, :legacy_revocation_provenance}
        else
          {:ok,
           %{
             kind: "revocation",
             id: revocation_id,
             principal: stored_principal(by_user, by_session, by_process)
           }}
        end

      [] ->
        {:skip, :missing_closing_revocation_record}

      [_ | _] ->
        {:skip, :ambiguous_closing_revocation_record}
    end
  end

  defp closed_assignment_record_in_txn(_txn, _assignment),
    do: {:skip, :unsupported_closed_assignment_outcome}

  defp stored_principal(user, _session, _process) when is_binary(user), do: "user:" <> user

  defp stored_principal(_user, session, _process) when is_binary(session),
    do: "session:" <> session

  defp stored_principal(_user, _session, process) when is_binary(process), do: process
  defp stored_principal(_user, _session, _process), do: nil

  defp cannot_proceed_disposition_context_in_txn(txn, assignment_id, request_id, wake_id) do
    case Txn.q(txn, "SELECT kind,status,assignmentId FROM decision_requests WHERE id=?1", [
           request_id
         ]) do
      [["agent", "open", ^assignment_id]] ->
        try do
          current_wake_id = Tightbeam.NoticeAuthority.current!(txn, wake_id)

          case Txn.q(
                 txn,
                 "SELECT assignmentId,state FROM wakes WHERE wakeId=?1",
                 [current_wake_id]
               ) do
            [[^assignment_id, state]] when state in ["pending", "fired", "canceled"] -> :ok
            _ -> {:skip, :missing_or_invalid_decision_wake}
          end
        rescue
          error ->
            Logger.warning(
              "Assignment cannot-proceed disposition wake context lookup failed with exception (#{inspect(error.__struct__)})"
            )

            {:skip, :missing_or_invalid_decision_wake}
        end

      _ ->
        {:skip, :linked_question_not_open}
    end
  end

  defp settle_cannot_proceed_by_disposition_in_txn(
         txn,
         assignment_id,
         principal,
         settled_at,
         closure,
         liveness_trigger
       ) do
    case Txn.q(
           txn,
           "SELECT id, decisionRequestId, decisionWakeId FROM assignment_cannot_proceed WHERE assignmentId=?1 AND state='standing'",
           [assignment_id]
         ) do
      [[condition_id, request_id, wake_id]] ->
        Txn.q(
          txn,
          """
          UPDATE assignment_cannot_proceed
          SET state='settled', settledAt=?2, settlementKind='disposed', settledBy=?3
          WHERE id=?1 AND state='standing'
          """,
          [condition_id, settled_at, principal]
        )

        if Txn.changes(txn) != 1, do: raise(TransitionRace)

        closure_label =
          case closure.kind do
            "completion_attest" -> "completion attest #{closure.id}"
            "revocation" -> "revocation record #{closure.id}"
          end

        reason =
          "cannot-proceed #{condition_id} for assignment #{assignment_id} is moot because " <>
            "the assignment was closed by #{closure_label}"

        :ok =
          Escalation.settle_agent_request_in_txn(
            txn,
            request_id,
            principal,
            reason
          )

        wake_id = Tightbeam.NoticeAuthority.current!(txn, wake_id)

        case Txn.q(txn, "SELECT state FROM wakes WHERE wakeId=?1", [wake_id]) do
          [["pending"]] ->
            true =
              Wakes.cancel_in_txn(txn, %{
                wake_id: wake_id,
                requester: %{kind: "process", id: "tightbeam:assignments"},
                reason_kind: "obligation_disposed",
                causal_source: %{kind: "assignment_transition", id: assignment_id},
                outcome: %{
                  kind: "disposition",
                  disposition_kind: "assignment_transition",
                  disposition_id: assignment_id,
                  liveness_trigger: liveness_trigger
                }
              })

          [[state]] when state in ["fired", "canceled"] ->
            :ok
        end

        :settled

      [] ->
        :unchanged
    end
  end

  defp admit_revocation_notice!(txn, assignment_id, revocation_id, reaction_before, stage) do
    case Wakes.admit_terminal_revocation_in_txn(
           txn,
           assignment_id,
           revocation_id,
           reaction_before,
           stage
         ) do
      {:ok, _wake} ->
        :ok

      {:error, refusal} ->
        raise TerminalNotificationRefused, code: refusal.code, message: refusal.message
    end
  end

  defp reopen_in_txn(txn, call) do
    assignment_id = call.params[:assignment_id]

    case fetch_assignment(txn, assignment_id) do
      nil ->
        error("unknown_assignment", "unknown assignment: #{assignment_id}")

      assignment ->
        cond do
          assignment.state == "open" ->
            error("assignment_open", "assignment #{assignment_id} is already open")

          true ->
            with :ok <- lawful_closed_shape(assignment),
                 :ok <- reopen_holder_active(txn, assignment),
                 :ok <- reopen_work_item_open(txn, assignment) do
              apply_reopen(txn, call, assignment, :explicit)
            end
        end
    end
  end

  defp apply_reopen(txn, call, assignment, source) do
    assignment_id = assignment.id
    reopened_at = now()
    {reopened_user, reopened_session} = opener(call.principal)

    Txn.q(
      txn,
      """
      INSERT INTO assignment_reopenings
        (assignmentId, ts, reopenedByUser, reopenedBySession, reason, priorOutcome,
         priorClosedAt, priorClosedByUser, priorClosedBySession, priorClosedByProcess, priorClosingAttestId)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
      """,
      [
        assignment_id,
        reopened_at,
        reopened_user,
        reopened_session,
        call.params[:reason],
        assignment.outcome,
        assignment.closedAt,
        assignment.closedByUser,
        assignment.closedBySession,
        assignment.closedByProcess,
        assignment.closingAttestId
      ]
    )

    position = CaptureStage.position_in_txn(txn, "assignment.state", "update")

    Txn.q(
      txn,
      """
      UPDATE assignments SET state = 'open', outcome = NULL, closedAt = NULL,
        closedByUser = NULL, closedBySession = NULL, closedByProcess = NULL, closingAttestId = NULL
      WHERE id = ?1 AND state = 'closed'
      """,
      [assignment_id]
    )

    if Txn.changes(txn) != 1, do: raise(TransitionRace)

    stage =
      CaptureStage.match_update_in_txn(
        txn,
        "assignment.state",
        position,
        assignment_id,
        "closed",
        "open"
      )

    # This ledger row represents the closed-to-open transition even without
    # a work item or a publication subscriber.
    if stage do
      reopening = current_reopening_id(txn, assignment_id)
      true = is_integer(reopening)

      CaptureStage.consume_in_txn(
        txn,
        "assignment.state",
        stage,
        "#{assignment_id}:reopen:#{reopening}"
      )
    end

    reopened = fetch_assignment!(txn, assignment_id)

    canonical =
      if source == :review and reopened.workItemId,
        do: Tightbeam.Firehose.Publisher.canonical_reopen(txn, reopened.id)

    if reopened.workItemId do
      after_snapshot =
        case canonical do
          {_, snapshot} ->
            Tightbeam.RowReactions.Snapshot.reopened_assignment(
              snapshot,
              reopened.currentOpenerSessionKey
            )

          nil ->
            Tightbeam.RowReactions.Snapshot.assignment(txn, assignment_id)
        end

      bracket_trigger = optional_liveness_trigger(txn, {:work_item, reopened.workItemId})

      bracket_outcome = %{
        kind: "disposition",
        disposition_kind: "assignment_transition",
        disposition_id: assignment_id
      }

      bracket_outcome =
        if bracket_trigger,
          do: Map.put(bracket_outcome, :liveness_trigger, bracket_trigger),
          else: bracket_outcome

      Tightbeam.WorkItems.cancel_brackets_in_txn(txn, reopened.workItemId, %{
        causal_source: %{kind: "assignment_transition", id: assignment_id},
        observation: %{
          principal: call.principal,
          at: reopened_at,
          generation: "#{assignment_id}:reopen:#{current_reopening_id(txn, assignment_id)}",
          before: assignment,
          after: after_snapshot
        },
        outcome: bracket_outcome
      })
    end

    append_assignment_marker(
      txn,
      reopened,
      :reopened,
      principal_id(call.principal),
      call.params[:reason]
    )

    DB.record_row_commit(
      txn,
      assignment_transition(txn, reopened, call, "reopen-assignment", %{
        state: %{old: "closed", new: "open"},
        outcome: %{old: assignment.outcome, new: nil}
      })
    )

    if canonical do
      Tightbeam.Firehose.Publisher.assignment_reopened_in_txn(
        txn,
        canonical,
        reopened.holderKey,
        call
      )
    end

    Tightbeam.Firehose.Publisher.breathing_changed_in_txn(
      txn,
      reopened.id,
      reopened.workItemId,
      reopened.holderKey
    )

    reopened
  end

  defp lawful_closed_shape(%{
         outcome: "revoked",
         closedAt: closed_at,
         closedByUser: nil,
         closedBySession: nil,
         closedByProcess: "process:tightbeam"
       })
       when is_integer(closed_at),
       do: :ok

  # An automation act keeps both typed actors empty; the event names it.
  defp lawful_closed_shape(%{
         outcome: outcome,
         closedAt: closed_at,
         closedByUser: nil,
         closedBySession: nil,
         closedByProcess: nil
       })
       when outcome == "completed" and is_integer(closed_at),
       do: :ok

  defp lawful_closed_shape(%{
         outcome: outcome,
         closedAt: closed_at,
         closedByUser: closed_by_user,
         closedBySession: closed_by_session,
         closedByProcess: nil
       })
       when outcome in ["completed", "surrendered", "revoked"] and is_integer(closed_at) and
              ((is_binary(closed_by_user) and is_nil(closed_by_session)) or
                 (is_nil(closed_by_user) and is_binary(closed_by_session))),
       do: :ok

  defp lawful_closed_shape(assignment) do
    found =
      "state=#{inspect(assignment.state)} outcome=#{inspect(assignment.outcome)} " <>
        "closedAt=#{inspect(assignment.closedAt)} closedByUser=#{inspect(assignment.closedByUser)} " <>
        "closedBySession=#{inspect(assignment.closedBySession)}"

    Logger.error(
      "reopen refused: assignment #{assignment.id} is not a lawful closed row: #{found}"
    )

    error(
      "unexpected_assignment_shape",
      "assignment #{assignment.id} is not a lawful closed row (#{found}); this is a bug report, not a repair"
    )
  end

  defp reopen_holder_active(txn, assignment) do
    case Txn.q(txn, "SELECT state FROM sessions WHERE sessionKey = ?1", [assignment.holderKey]) do
      [["active"]] ->
        :ok

      _ ->
        error(
          "session_retired",
          "assignment #{assignment.id} is held by #{assignment.holderKey}, which is not active; " <>
            "reopening it would create an assignment no agent can work"
        )
    end
  end

  defp reopen_work_item_open(_txn, %{workItemId: nil}), do: :ok

  defp reopen_work_item_open(txn, assignment) do
    case Tightbeam.WorkItems.state_in_txn(txn, assignment.workItemId) do
      "open" ->
        :ok

      state ->
        error(
          "work_item_not_open",
          "work item #{assignment.workItemId} is #{state || "missing"}; reopen the item before its assignment"
        )
    end
  end

  defp append_attest_marker(_txn, %{bySession: nil}), do: :ok

  defp append_attest_marker(txn, attest) do
    text =
      case attest.kind do
        "verdict" ->
          "[verdict filed: #{attest.verdictKind} on #{attest.assignmentId}]"

        "completion" ->
          "[completion filed on #{attest.assignmentId}]"

        "surrender" ->
          "[surrendered #{attest.assignmentId} — needs user input]"

        "cannot-proceed" ->
          "[cannot-proceed filed on #{attest.assignmentId}: #{attest.note}]"

        "progress" ->
          "[progress filed on #{attest.assignmentId}]"
      end

    text =
      if attest.kind in ["progress", "completion", "verdict"] do
        append_attest_marker_summary(text, attest.note)
      else
        text
      end

    append_substrate(txn, attest.bySession, text)
  end

  @attest_marker_summary_limit 120

  defp append_attest_marker_summary(text, note) when is_binary(note) do
    summary = note |> String.replace(~r/\s+/u, " ") |> String.trim()
    graphemes = String.graphemes(summary)

    case graphemes do
      [] ->
        text

      graphemes when length(graphemes) > @attest_marker_summary_limit ->
        summary = graphemes |> Enum.take(@attest_marker_summary_limit - 1) |> Enum.join()
        String.replace_suffix(text, "]", ": #{summary}…]")

      _ ->
        String.replace_suffix(text, "]", ": #{summary}]")
    end
  end

  defp append_attest_marker_summary(text, _note), do: text

  @doc false
  def settle_cannot_proceed_by_answer_in_txn(
        %Txn{} = txn,
        request_id,
        principal,
        settled_at
      )
      when is_binary(request_id) and is_binary(principal) and is_integer(settled_at) do
    case Txn.q(
           txn,
           """
           SELECT cp.id, cp.assignmentId
           FROM assignment_cannot_proceed cp
           JOIN decision_requests dr ON dr.id=cp.decisionRequestId
           WHERE cp.decisionRequestId=?1 AND cp.state='standing' AND dr.status='answered'
           """,
           [request_id]
         ) do
      [[condition_id, assignment_id]] ->
        Txn.q(
          txn,
          """
          UPDATE assignment_cannot_proceed
          SET state='settled', settledAt=?2, settlementKind='disposed', settledBy=?3
          WHERE id=?1 AND state='standing'
          """,
          [condition_id, settled_at, principal]
        )

        if Txn.changes(txn) != 1, do: raise(TransitionRace)

        case fetch_assignment(txn, assignment_id) do
          %{holderKey: holder} ->
            append_substrate(txn, holder, "[cannot-proceed settled by opener answer]")

          nil ->
            :ok
        end

      [] ->
        :ok
    end

    :ok
  end

  defp append_assignment_marker(txn, assignment, :opened) do
    event_id = "assignment.opened:" <> assignment.id

    {:appended, _message} =
      Projection.append_substrate_in_txn(
        txn,
        assignment.holderKey,
        "[assignment opened: #{assignment.id}]",
        :normal,
        [event_id]
      )

    Tightbeam.RecordEvents.assignment_opened_in_txn(txn, assignment.id)
    |> Enum.each(fn {session_key, item} ->
      Tightbeam.Firehose.Publisher.committed_in_txn(
        txn,
        "session_record_event.created",
        item,
        %{"sessionKey" => session_key}
      )
    end)
  end

  defp append_assignment_marker(txn, assignment, :closed) do
    append_substrate(
      txn,
      assignment.holderKey,
      "[assignment closed: #{assignment.id} — #{assignment.outcome}]"
    )
  end

  defp append_assignment_marker(txn, assignment, :revoked) do
    append_substrate(txn, assignment.holderKey, "[assignment revoked: #{assignment.id}]")
  end

  defp append_assignment_marker(txn, assignment, :reopened, actor, reason) do
    append_substrate(
      txn,
      assignment.holderKey,
      "[assignment reopened: #{assignment.id} by #{actor} — #{reason}]"
    )
  end

  defp append_substrate(txn, session_key, text) do
    best_effort(:append_substrate, fn ->
      Projection.append_substrate_in_txn(txn, session_key, text)
    end)
  end

  defp insert_attest(txn, call, assignment_id, allow_closed \\ false) do
    {by_user, by_session} = opener(call.principal)
    {by_harness, by_provider} = verdict_author_family(txn, call.params.kind, by_session)

    attest =
      insert_attest_row(txn, %{
        assignment_id: assignment_id,
        kind: call.params.kind,
        verdict_kind: call.params[:verdict_kind],
        note: call.params[:note],
        by_session: by_session,
        by_user: by_user,
        producer: nil,
        producer_command: nil,
        by_harness: by_harness,
        by_provider: by_provider,
        commit_refs: call.params[:commit_refs],
        allow_closed: allow_closed,
        artifact_id: call.params[:artifact_id],
        content_sha256: call.params[:content_sha256],
        wait_id: call.params[:wait_id],
        supervision_interval_ms: Map.get(call, :supervision_interval_ms)
      })

    attest =
      case call[:fyi] do
        [_ | _] = fyi ->
          :ok = RecordFyis.put_in_txn(txn, "attest", attest.id, fyi)
          Map.put(attest, :fyi, Enum.uniq(fyi))

        _ ->
          attest
      end

    Tightbeam.RowReactions.attest_in_txn(txn, attest, call.principal)
    attest
  end

  defp insert_attest_row(txn, attrs) do
    id = id("att_")
    ts = now()

    Txn.q(
      txn,
      """
      INSERT INTO attests
        (id, assignmentId, kind, verdictKind, note, bySession, byUser, producer,
         producerCommand, byHarness, byProvider, commitRefs, artifactId, contentSha256, waitId, ts)
      SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16
      WHERE EXISTS (
        SELECT 1 FROM assignments
        WHERE id = ?2 AND (state = 'open' OR ?17 = 1)
      )
      """,
      [
        id,
        attrs.assignment_id,
        attrs.kind,
        attrs.verdict_kind,
        attrs.note,
        attrs.by_session,
        attrs.by_user,
        attrs.producer,
        attrs.producer_command,
        attrs.by_harness,
        attrs.by_provider,
        attrs[:commit_refs] && JSON.encode!(attrs.commit_refs),
        attrs[:artifact_id],
        attrs[:content_sha256],
        attrs[:wait_id],
        ts,
        if(Map.get(attrs, :allow_closed, false), do: 1, else: 0)
      ]
    )

    if Txn.changes(txn) != 1, do: raise(TransitionRace)

    attest([
      id,
      attrs.assignment_id,
      attrs.kind,
      attrs.verdict_kind,
      attrs.note,
      attrs.by_session,
      attrs.by_user,
      attrs.producer,
      attrs.producer_command,
      attrs.by_harness,
      attrs.by_provider,
      attrs[:commit_refs] && JSON.encode!(attrs.commit_refs),
      attrs[:artifact_id],
      attrs[:content_sha256],
      attrs[:wait_id],
      ts
    ])
  end

  defp verdict_author_family(_txn, kind, _by_session) when kind != "verdict", do: {nil, nil}
  defp verdict_author_family(_txn, "verdict", nil), do: {nil, nil}

  defp verdict_author_family(txn, "verdict", by_session) do
    case Txn.q(txn, "SELECT harness, provider FROM sessions WHERE sessionKey = ?1", [by_session]) do
      [[harness, provider]] -> {harness, provider}
    end
  end

  defp idempotency_assignment(txn, owner, key) do
    case Txn.q(
           txn,
           "SELECT sessionKey FROM wire_idempotency WHERE ownerUserId = ?1 AND operation = 'assign' AND idempotencyKey = ?2",
           [owner, key]
         ) do
      [[assignment_id]] -> assignment_id
      [] -> nil
    end
  end

  defp replayed_assignment(_db, %{params: %{idempotency_key: nil}}), do: nil

  defp replayed_assignment(db, call) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT #{columns()} FROM assignments
        WHERE id=(
          SELECT sessionKey FROM wire_idempotency
          WHERE ownerUserId=?1 AND operation='assign' AND idempotencyKey=?2
        )
        """,
        [principal_id(call.principal), call.params[:idempotency_key]]
      )

    case rows do
      [row] ->
        assignment(row)
        |> then(&Mementos.attach(db, "assignment", &1))
        |> then(&RecordFyis.attach(db, "assignment", &1))

      [] ->
        nil
    end
  end

  defp fetch_assignment(txn, id) do
    case Txn.q(txn, "SELECT #{columns()} FROM assignments WHERE id = ?1", [id]) do
      [row] ->
        assignment(row)
        |> then(&Mementos.attach(txn, "assignment", &1))
        |> then(&RecordFyis.attach(txn, "assignment", &1))

      [] ->
        nil
    end
  end

  defp fetch_assignment!(txn, id), do: fetch_assignment(txn, id) || raise("missing assignment")

  defp principal_allowed({:process, _}, _verb), do: :ok

  defp principal_allowed({:remedy, %{action: "assign"}}, "assign"), do: :ok

  defp principal_allowed({:remedy, _}, _verb),
    do: error("process_denied", "remedy principal cannot use this assignment verb")

  defp principal_allowed(nil, _verb),
    do:
      error(
        "principal_required",
        "assignment verbs require an authenticated principal"
      )

  defp principal_allowed({kind, _}, _verb) when kind in [:session, :user], do: :ok

  defp valid_subject(subject) when is_binary(subject) do
    if String.length(subject) in 1..2000 and String.trim(subject) != "",
      do: :ok,
      else: error("invalid_subject", "subject must be 1..2000 non-blank characters")
  end

  defp valid_subject(_),
    do: error("invalid_subject", "subject must be 1..2000 non-blank characters")

  defp valid_effect_kind(nil), do: :ok
  defp valid_effect_kind(kind) when kind in @effect_kinds, do: :ok

  defp valid_effect_kind(_),
    do:
      error("invalid_effect_kind", "effectKind must be one of #{Enum.join(@effect_kinds, ", ")}")

  @doc false
  def effective_effect_kind(reviews_assignment_id, _requested)
      when not is_nil(reviews_assignment_id),
      do: "review"

  def effective_effect_kind(nil, nil), do: "code"
  def effective_effect_kind(nil, requested), do: requested

  defp valid_brief(brief) when is_binary(brief) and brief != "", do: :ok
  defp valid_brief(_), do: error("invalid", "a dispatch must carry a brief")

  defp valid_note(nil), do: :ok

  defp valid_note(note) when is_binary(note) do
    if String.length(String.trim(note)) in 1..2000,
      do: :ok,
      else: error("invalid_note", "note must be 1..2000 non-blank characters")
  end

  defp valid_note(_), do: error("invalid_note", "note must be text")

  defp valid_commit_refs(_db, _kind, nil), do: :ok

  defp valid_commit_refs(_db, "completion", refs) when is_list(refs), do: :ok

  defp valid_commit_refs(_db, "verdict", refs) when is_list(refs), do: :ok

  defp valid_commit_refs(_db, kind, _refs) when kind in ["completion", "verdict"],
    do: error("invalid_commit_refs", "commitRefs must be an array")

  # Refs on another attest kind are recorded as filed; the result states which
  # readers use them (spec row A6). Their shape is still checked below.
  defp valid_commit_refs(_db, _kind, refs) when is_list(refs), do: :ok

  defp valid_commit_refs(_db, _kind, _refs),
    do: error("invalid_commit_refs", "commitRefs must be an array")

  defp prepare_attest_commit_refs(db, call) do
    refs = call.params[:commit_refs]

    case valid_commit_refs(db, call.params[:kind], refs) do
      :ok ->
        case canonical_commit_refs(refs) do
          {:ok, canonical} ->
            call =
              if is_list(refs) and call.params[:kind] not in ["completion", "verdict"],
                do: RecordFyis.note(call, unread_commit_refs_fact(call.params[:kind], false)),
                else: call

            {:ok, put_in(call, [:params, :commit_refs], canonical)}

          :error ->
            if late_ruling_receipt?(call.params) do
              invalid_ruling_consumption_target()
            else
              error("invalid_commit_refs", "commitRefs must be unique full immutable commit refs")
            end
        end

      error ->
        error
    end
  end

  defp commit_ref_filing_allowed(db, call) do
    if late_ruling_receipt?(call.params) do
      {:ok, call}
    else
      commit_ref_filing_allowed_regular(db, call)
    end
  end

  # A holder verification without commit refs is stated as an FYI inside the
  # attest transaction (spec row A5), for every producing card.
  defp commit_ref_filing_allowed_regular(db, call) do
    case {call.params[:kind], call.params[:commit_refs], call.params[:verdict_kind]} do
      {_kind, nil, _verdict_kind} ->
        {:ok, call}

      {kind, _refs, _verdict_kind} when kind in ["completion", "verdict"] ->
        commit_ref_filing_allowed_for_assignment(db, call, kind)

      {_kind, _refs, _verdict_kind} ->
        {:ok, call}
    end
  end

  defp late_ruling_receipt?(params) do
    params[:kind] == "verdict" and
      match?({:ok, _request_id}, late_ruling_receipt_request_id(params[:verdict_kind]))
  end

  defp commit_ref_filing_allowed_for_assignment(db, call, kind) do
    assignment_id = call.params[:assignment_id]

    case DB.query(
           db,
           "SELECT a.holderKey,a.state,a.reviewsAssignmentId,COALESCE(e.effectKind,'code') " <>
             "FROM assignments a LEFT JOIN assignment_effects e ON e.assignmentId=a.id " <>
             "WHERE a.id = ?1",
           [assignment_id]
         ) do
      {:ok, []} ->
        error("unknown_assignment", "unknown assignment: #{assignment_id}")

      {:ok, [[_holder, state, reviews_assignment_id, _effect_kind]]} when kind == "completion" ->
        cond do
          state != "open" ->
            assignment_closed()

          not is_nil(reviews_assignment_id) and is_list(call.params[:commit_refs]) ->
            {:ok, RecordFyis.note(call, unread_commit_refs_fact("completion", true))}

          true ->
            {:ok, call}
        end

      {:ok, [[_holder, state, nil, effect_kind]]} when kind == "verdict" ->
        cond do
          effect_kind == "review" and
              call.params[:verdict_kind] in @review_conclusion_verdict_kinds ->
            if state == "open", do: {:ok, call}, else: assignment_closed()

          state != "open" ->
            assignment_closed()

          call.params[:verdict_kind] not in ["verified", "verification-failed"] and
              is_list(call.params[:commit_refs]) ->
            {:ok,
             RecordFyis.note(
               call,
               unread_commit_refs_fact("#{call.params[:verdict_kind]} verdict", false)
             )}

          true ->
            {:ok, call}
        end

      {:ok, [[_holder, _state, _reviews_assignment_id, _effect_kind]]} ->
        {:ok, call}
    end
  end

  # Spec row A6. Completion and review-coverage checks read refs only from
  # holder verified verdicts and review conclusions; the work item's commit-ref
  # summary reads every attest's refs, and the execution map reads the closing
  # completion's refs.
  defp unread_commit_refs_fact(kind, closing?) do
    readers =
      if closing?,
        do: "the work item's commit refs and this assignment's closing commit refs include them",
        else: "the work item's commit refs include them"

    "commit refs are recorded on this #{kind} attest; Tightbeam's completion and " <>
      "review-coverage checks do not read them, and #{readers}"
  end

  @doc false
  def canonical_commit_refs(nil), do: {:ok, nil}

  def canonical_commit_refs(refs) when is_list(refs) do
    with {:ok, canonical} <-
           Enum.reduce_while(refs, {:ok, []}, fn
             ref, {:ok, acc} when is_map(ref) ->
               ref = normalize_commit_ref(ref)

               case {Map.keys(ref) |> Enum.sort(), ref["repo"], ref["commit"]} do
                 {["commit", "repo"], repo, commit}
                 when is_binary(repo) and is_binary(commit) and
                        byte_size(commit) in [40, 64] ->
                   if Regex.match?(~r/\A[0-9a-fA-F]+\z/u, commit) do
                     {:cont,
                      {:ok, [%{"repo" => repo, "commit" => String.downcase(commit)} | acc]}}
                   else
                     {:halt, :error}
                   end

                 {["commit", "ref", "remote", "repo"], repo, commit}
                 when is_binary(repo) and is_binary(commit) and
                        byte_size(commit) in [40, 64] ->
                   if is_binary(ref["remote"]) and ref["remote"] != "" and
                        is_binary(ref["ref"]) and ref["ref"] != "" and
                        Regex.match?(~r/\A[0-9a-fA-F]+\z/u, commit) do
                     {:cont, {:ok, [Map.put(ref, "commit", String.downcase(commit)) | acc]}}
                   else
                     {:halt, :error}
                   end

                 _ ->
                   {:halt, :error}
               end

             _, _ ->
               {:halt, :error}
           end) do
      canonical = Enum.sort_by(canonical, &{&1["repo"], &1["commit"]})
      if length(canonical) == length(Enum.uniq(canonical)), do: {:ok, canonical}, else: :error
    end
  end

  def canonical_commit_refs(_), do: :error

  defp applicable_code_completion_in_txn(_txn, _assignment, %{params: %{kind: kind}} = call)
       when kind != "completion",
       do: {:ok, call}

  # Spec rows A1 and A2: a code completion without a holder verification, an
  # independent clean review, or review coverage of the verified commits is
  # recorded with one FYI per missing fact.
  defp applicable_code_completion_in_txn(txn, %{effectKind: "code"} = assignment, call) do
    review = latest_review_conclusion_in_txn(txn, assignment.id)
    verification = latest_verification_conclusion_in_txn(txn, assignment.id, assignment.holderKey)

    verification_qualifies? =
      match?(
        %{kind: "verified", holder: holder} when holder == assignment.holderKey,
        verification
      )

    call = note_ignored_review_verdicts_in_txn(txn, assignment, call, verification, review)

    review_pending? = Map.get(call, :review_pending, false)

    independent_clean_review? =
      review_pending? or
        match?(
          %{kind: "reviewed-clean", holder: holder} when holder != assignment.holderKey,
          review
        )

    review_refs =
      if review_pending?,
        do: nil,
        else: completion_review_commit_refs_in_txn(txn, review, assignment.holderKey)

    review_covers_producer_commits? =
      review_pending? or
        review_covers_commit_refs?(
          review_refs,
          verification && verification.commit_refs
        )

    cond do
      verification_qualifies? and independent_clean_review? and
          not review_covers_producer_commits? ->
        uncovered_commits =
          uncovered_producer_commits(
            review_refs,
            verification && verification.commit_refs
          )

        noun = if length(uncovered_commits) == 1, do: "commit", else: "commits"

        {:ok,
         RecordFyis.note(
           call,
           "the latest independent clean review does not list verified #{noun} " <>
             Enum.join(uncovered_commits, ", ")
         )}

      verification_qualifies? and independent_clean_review? ->
        if match?(%{linked?: false}, review) do
          Logger.warning("completion_review_missing_link accepted assignmentId=#{assignment.id}")
        end

        {:ok, call}

      true ->
        call =
          if verification_qualifies?,
            do: call,
            else: RecordFyis.note(call, missing_verification_fact(verification))

        call =
          if independent_clean_review?,
            do: call,
            else: RecordFyis.note(call, missing_review_fact(review))

        {:ok, call}
    end
  end

  defp applicable_code_completion_in_txn(_txn, _assignment, call), do: {:ok, call}

  defp note_ignored_review_verdicts_in_txn(txn, assignment, call, verification, review) do
    ignored =
      Txn.q(
        txn,
        """
        SELECT DISTINCT r.id,v.verdictKind
        FROM attests v
        JOIN assignments r ON r.id=v.assignmentId
        WHERE r.reviewsAssignmentId=?1
          AND v.kind='verdict'
          AND v.bySession=r.holderKey
          AND v.verdictKind NOT IN ('reviewed-clean','changes-requested')
        ORDER BY r.id,v.verdictKind
        """,
        [assignment.id]
      )

    if ignored == [] do
      call
    else
      verification_status = if verification, do: verification.kind, else: "absent"
      review_status = if review, do: review.kind, else: "absent"
      verdicts = Enum.map_join(ignored, ", ", fn [id, kind] -> "#{id}: #{kind}" end)

      RecordFyis.note(
        call,
        "holder verification conclusion: #{verification_status}; " <>
          "counted review conclusion: #{review_status}; " <>
          "linked review verdicts ignored for their kind: #{verdicts}; " <>
          "counted review kinds are reviewed-clean and changes-requested"
      )
    end
  end

  defp missing_verification_fact(%{kind: kind}) when kind != "verified",
    do: "the holder's latest verification verdict on this code assignment is #{kind}"

  defp missing_verification_fact(_verification),
    do: "this code assignment has no verified verdict from its holder"

  defp missing_review_fact(nil), do: "this code assignment has no review conclusion"

  defp missing_review_fact(%{kind: kind, holder: holder}),
    do:
      "the latest review conclusion on this assignment is #{kind} from #{holder}, " <>
        "not an independent reviewed-clean"

  defp latest_review_conclusion_in_txn(txn, assignment_id) do
    case Txn.q(
           txn,
           """
           SELECT v.verdictKind,r.holderKey,v.commitRefs,r.reviewsAssignmentId,r.id,r.state
           FROM attests v
           JOIN assignments r ON r.id=v.assignmentId
           JOIN assignments producer ON producer.id=?1
           LEFT JOIN assignment_effects review_effect ON review_effect.assignmentId=r.id
           WHERE (
               r.reviewsAssignmentId=producer.id
               OR (
                 producer.workItemId IS NOT NULL
                 AND r.id != producer.id
                 AND r.reviewsAssignmentId IS NULL
                 AND r.workItemId=producer.workItemId
                 AND COALESCE(review_effect.effectKind,'code')='review'
               )
             )
             AND v.kind='verdict'
             AND v.bySession=r.holderKey
             AND v.verdictKind IN ('reviewed-clean','changes-requested')
           ORDER BY CASE WHEN r.reviewsAssignmentId=producer.id THEN 0 ELSE 1 END,
             v.ts DESC,v.rowid DESC
           LIMIT 1
           """,
           [assignment_id]
         ) do
      [[kind, holder, encoded_refs, reviews_assignment_id, review_assignment_id, review_state]] ->
        %{
          kind: kind,
          holder: holder,
          commit_refs: if(is_binary(encoded_refs), do: JSON.decode!(encoded_refs), else: nil),
          review_assignment_id: review_assignment_id,
          review_state: review_state,
          linked?: not is_nil(reviews_assignment_id)
        }

      [] ->
        nil
    end
  end

  defp completion_review_commit_refs_in_txn(
         txn,
         %{
           kind: "reviewed-clean",
           review_state: "closed",
           review_assignment_id: review_id,
           commit_refs: nil
         },
         producer_holder
       ) do
    case Txn.q(
           txn,
           """
           SELECT commitRefs
           FROM assignment_commit_ref_corrections
           WHERE assignmentId=?1 AND verifiedAt IS NOT NULL
             AND NOT (actorKind='session' AND actorRef=?2)
           """,
           [review_id, producer_holder]
         ) do
      [[encoded_refs]] -> JSON.decode!(encoded_refs)
      [] -> nil
    end
  end

  defp completion_review_commit_refs_in_txn(_txn, %{commit_refs: review_refs}, _producer_holder),
    do: review_refs

  defp completion_review_commit_refs_in_txn(_txn, _review, _producer_holder), do: nil

  defp review_covers_commit_refs?(_review_refs, nil), do: true
  defp review_covers_commit_refs?(_review_refs, []), do: true

  defp review_covers_commit_refs?(review_refs, producer_refs)
       when is_list(review_refs) and is_list(producer_refs) do
    review_commits =
      review_refs
      |> Enum.flat_map(fn
        %{"commit" => commit} when is_binary(commit) -> [String.downcase(commit)]
        _ -> []
      end)
      |> MapSet.new()

    Enum.all?(producer_refs, fn
      %{"commit" => commit} when is_binary(commit) ->
        MapSet.member?(review_commits, String.downcase(commit))

      _ ->
        false
    end)
  end

  defp review_covers_commit_refs?(_review_refs, _producer_refs), do: false

  defp uncovered_producer_commits(review_refs, producer_refs) when is_list(producer_refs) do
    review_refs = if is_list(review_refs), do: review_refs, else: []

    reviewed_commits =
      review_refs
      |> Enum.flat_map(fn
        %{"commit" => commit} when is_binary(commit) -> [String.downcase(commit)]
        _ -> []
      end)
      |> MapSet.new()

    producer_refs
    |> Enum.flat_map(fn
      %{"commit" => commit} when is_binary(commit) ->
        commit = String.downcase(commit)
        if MapSet.member?(reviewed_commits, commit), do: [], else: [commit]

      _ ->
        []
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp uncovered_producer_commits(_review_refs, _producer_refs), do: []

  defp latest_verification_conclusion_in_txn(txn, assignment_id, holder) do
    case Txn.q(
           txn,
           """
           SELECT verdictKind,bySession,commitRefs
           FROM attests
           WHERE assignmentId=?1
             AND kind='verdict'
             AND bySession=?2
             AND verdictKind IN ('verified','verification-failed')
           ORDER BY ts DESC,rowid DESC
           LIMIT 1
           """,
           [assignment_id, holder]
         ) do
      [[kind, author, encoded_refs]] ->
        %{
          kind: kind,
          holder: author,
          commit_refs: if(is_binary(encoded_refs), do: JSON.decode!(encoded_refs), else: nil)
        }

      [] ->
        nil
    end
  end

  defp valid_kind(kind) when kind in ["progress", "completion", "cannot-proceed"], do: :ok

  defp valid_kind(_),
    do: error("invalid_kind", "kind must be progress, completion, or cannot-proceed")

  defp valid_release_tuple_for_kind(%{kind: "cannot-proceed"} = params),
    do: valid_release_tuple(params)

  defp valid_release_tuple_for_kind(params) do
    if Enum.any?(
         [:release_fact_kind, :release_fact_scope, :release_fact_principal_ref],
         &(not is_nil(params[&1]))
       ),
       do:
         error(
           "invalid_release_tuple",
           "release fact fields are only valid when kind is cannot-proceed"
         ),
       else: :ok
  end

  defp valid_release_tuple(params) do
    values =
      Enum.map(
        [:release_fact_kind, :release_fact_scope, :release_fact_principal_ref],
        &params[&1]
      )

    cond do
      Enum.all?(values, &is_nil/1) ->
        :ok

      Enum.all?(values, &(is_binary(&1) and String.trim(&1) != "")) ->
        :ok

      true ->
        error(
          "invalid_release_tuple",
          "releaseFactKind, releaseFactScope, and releaseFactPrincipalRef must be supplied together"
        )
    end
  end

  defp valid_cannot_proceed_reason(%{kind: "cannot-proceed", note: note})
       when is_binary(note) do
    if String.trim(note) == "",
      do: error("missing_reason", "cannot-proceed requires a non-empty note"),
      else: :ok
  end

  defp valid_cannot_proceed_reason(%{kind: "cannot-proceed"}),
    do: error("missing_reason", "cannot-proceed requires a non-empty note")

  defp valid_cannot_proceed_reason(_params), do: :ok

  defp absent_verdict_kind(nil), do: :ok

  defp absent_verdict_kind(_),
    do: error("invalid_verdict_kind", "verdictKind is only valid when kind is verdict")

  defp valid_verdict_kind(nil),
    do: error("missing_verdict_kind", "verdictKind is required when kind is verdict")

  defp valid_verdict_kind(kind) when is_binary(kind) do
    if String.length(kind) in 1..64 and Regex.match?(~r/^[a-z0-9][a-z0-9-]*$/, kind),
      do: :ok,
      else:
        error(
          "invalid_verdict_kind",
          "verdictKind must be 1..64 lowercase letters, digits, or hyphens"
        )
  end

  defp valid_verdict_kind(_),
    do: error("invalid_verdict_kind", "verdictKind must be text")

  defp valid_state(nil), do: :ok
  defp valid_state(state) when state in ["open", "closed", "all"], do: :ok
  defp valid_state(_), do: error("invalid_state_filter", "state must be open, closed, or all")

  defp valid_idempotency_key(nil), do: :ok

  defp valid_idempotency_key(key) when is_binary(key) do
    if String.trim(key) == "" or String.length(key) > 200,
      do:
        error(
          "invalid_idempotency_key",
          "idempotencyKey must be non-blank and at most 200 characters"
        ),
      else: :ok
  end

  defp valid_idempotency_key(_),
    do: error("invalid_idempotency_key", "idempotencyKey must be text")

  defp valid_files(nil), do: {:ok, []}

  defp valid_files(files) when is_list(files) do
    if Enum.all?(files, fn
         path when is_binary(path) -> String.length(String.trim(path)) in 1..2000
         _ -> false
       end) do
      {:ok, Enum.uniq(files)}
    else
      error("invalid_files", "files must contain non-blank paths of at most 2000 characters")
    end
  end

  defp valid_files(_),
    do: error("invalid_files", "files must be an array of paths")

  defp assignment_files("assign", params), do: valid_files(params[:files])
  defp assignment_files(_verb, _params), do: {:ok, []}

  defp open_assignments_touching_query(paths, exclude_id) do
    placeholders =
      paths
      |> Enum.with_index(1)
      |> Enum.map_join(", ", fn {_path, index} -> "?#{index}" end)

    exclude_clause =
      if exclude_id do
        " AND a.id != ?#{length(paths) + 1}"
      else
        ""
      end

    params = if exclude_id, do: paths ++ [exclude_id], else: paths

    {
      "SELECT DISTINCT a.id FROM assignments AS a JOIN assignment_files AS f ON f.assignmentId = a.id WHERE a.state = 'open' AND f.path IN (#{placeholders})#{exclude_clause} ORDER BY a.id",
      params
    }
  end

  defp principal_id({:process, name}), do: "process:" <> name
  defp principal_id({:user, user}), do: "user:" <> user
  defp principal_id({:session, session}), do: "session:" <> session
  defp principal_id({:remedy, %{owner: owner}}), do: "user:" <> owner

  defp row_commit_principal_id({:remedy, %{statute: statute}}), do: "remedy:" <> statute
  defp row_commit_principal_id(principal), do: principal_id(principal)

  defp disposition_liveness_trigger!(_txn, nil), do: nil

  defp disposition_liveness_trigger!(txn, work_item_id),
    do: optional_liveness_trigger(txn, {:work_item, work_item_id})

  defp optional_liveness_trigger(txn, primary) do
    case Supervision.liveness_trigger_in_txn(txn, primary) do
      {:ok, trigger} when is_map(trigger) -> trigger
      :none -> nil
    end
  end

  defp assignment_disposition_command(assignment_id, requester_id, liveness_trigger) do
    outcome = %{
      kind: "disposition",
      disposition_kind: "assignment_transition",
      disposition_id: assignment_id
    }

    %{
      requester: %{kind: "process", id: requester_id},
      reason_kind: "obligation_disposed",
      causal_source: %{kind: "assignment_transition", id: assignment_id},
      outcome:
        if(is_map(liveness_trigger),
          do: Map.put(outcome, :liveness_trigger, liveness_trigger),
          else: outcome
        )
    }
  end

  defp opener({:process, _}), do: {nil, nil}
  defp opener({:user, user}), do: {user, nil}
  defp opener({:session, session}), do: {nil, session}
  defp opener({:remedy, %{owner: owner}}), do: {owner, nil}

  defp assignment_closed, do: error("assignment_closed", "assignment is already closed")

  defp cannot_proceed_closed(outcome),
    do:
      error(
        "assignment_closed",
        "cannot-proceed is refused because assignment is closed with outcome #{outcome}"
      )

  defp error(code, message), do: %{code: code, message: message}

  defp notify(call, key, first, second) do
    Map.get(call, key, fn _, _ -> :ok end).(first, second)
  end

  defp best_effort(stage, fun) do
    try do
      fun.()
    rescue
      error ->
        Logger.warning(
          "Assignment #{stage} callback failed with exception (#{inspect(error.__struct__)})"
        )

        :ok
    catch
      kind, reason ->
        Logger.warning(
          "Assignment #{stage} callback failed (#{kind}: #{caught_reason_class(kind, reason)})"
        )

        :ok
    end
  end

  defp best_effort_value(stage, fun) do
    try do
      {:ok, fun.()}
    rescue
      error ->
        Logger.warning(
          "Assignment #{stage} lookup failed with exception (#{inspect(error.__struct__)})"
        )

        :error
    catch
      kind, reason ->
        Logger.warning(
          "Assignment #{stage} lookup failed (#{kind}: #{caught_reason_class(kind, reason)})"
        )

        :error
    end
  end

  defp caught_reason_class(:exit, reason), do: exit_class(reason)
  defp caught_reason_class(_kind, reason), do: error_class(reason)

  defp exit_class({reason, {GenServer, :call, _}}), do: exit_class(reason)
  defp exit_class(reason), do: error_class(reason)

  defp error_class(%{__exception__: true} = error), do: inspect(error.__struct__)
  defp error_class(reason) when is_atom(reason), do: reason
  defp error_class({tag, _detail}) when is_atom(tag), do: tag
  defp error_class(_reason), do: :unclassified

  defp opened_assignment_commits(txn, result, call, verb, owner) do
    assignment =
      case result do
        {:created, assignment, _delivery, _effects} -> assignment
        {:accepted_in_txn, _event_id, {:created, assignment, _delivery, _effects}} -> assignment
        _ -> nil
      end

    if assignment do
      [
        assignment_transition(
          txn,
          assignment,
          call,
          verb,
          %{state: %{old: nil, new: "open"}},
          owner
        )
      ]
    else
      []
    end
  end

  defp attest_commits(_txn, %{replayed: true}, _call, _owner), do: []

  defp attest_commits(txn, %{assignment: assignment, attest: attest}, call, owner_in_txn) do
    owner = owner_in_txn.(txn, assignment.id)

    attest_transition = %{
      verb: "attest",
      domain: "attest",
      row_id: attest.id,
      owner_user_id: owner,
      principal: row_commit_principal_id(call.principal),
      bindings: %{
        assignmentId: assignment.id,
        workItemId: assignment.workItemId,
        artifact: revision_binding(call)
      },
      fields: %{
        kind: %{old: nil, new: attest.kind},
        verdictKind: %{old: nil, new: attest.verdictKind}
      }
    }

    if assignment.state == "closed" do
      [
        attest_transition,
        assignment_transition(
          txn,
          assignment,
          call,
          "attest",
          %{state: %{old: "open", new: "closed"}, outcome: %{old: nil, new: assignment.outcome}},
          owner_in_txn
        )
      ]
    else
      [attest_transition]
    end
  end

  defp attest_commits(_txn, _result, _call, _owner), do: []

  defp revocation_commits(_txn, %{revocation_replayed: true}, _call, _owner), do: []

  defp revocation_commits(txn, %{id: _id} = assignment, call, owner) do
    [
      assignment_transition(
        txn,
        assignment,
        call,
        "revoke-assignment",
        %{state: %{old: "open", new: "closed"}, outcome: %{old: nil, new: "revoked"}},
        owner
      )
    ]
  end

  defp revocation_commits(_txn, _result, _call, _owner), do: []

  defp assignment_transition(
         txn,
         assignment,
         call,
         verb,
         fields,
         owner_in_txn \\ &assignment_owner_in_txn/2
       ) do
    %{
      verb: verb,
      domain: "assignment",
      row_id: assignment.id,
      owner_user_id: owner_in_txn.(txn, assignment.id),
      principal: row_commit_principal_id(call.principal),
      bindings: %{assignmentId: assignment.id, workItemId: assignment.workItemId},
      fields: fields
    }
  end

  defp assignment_owner_in_txn(txn, assignment_id) do
    case Txn.q(
           txn,
           "SELECT s.ownerUserId FROM assignments a JOIN sessions s ON s.sessionKey=a.holderKey WHERE a.id=?1",
           [assignment_id]
         ) do
      [[owner]] -> owner
    end
  end

  # Inside the commit, for a follow-up stored as data: a holder that no longer
  # exists defers the owner to replay instead of refusing the command.
  defp owner_or_deferred_in_txn(txn, assignment_id) do
    case Txn.q(
           txn,
           "SELECT s.ownerUserId FROM assignments a JOIN sessions s ON s.sessionKey=a.holderKey WHERE a.id=?1",
           [assignment_id]
         ) do
      [[owner]] -> owner
      [] -> %{deferred: "assignment-holder-owner", assignment_id: assignment_id}
    end
  end

  @doc false
  # The owner a deferred `assignment-holder-owner` names, looked up at replay
  # exactly as the closure looked it up after the commit: it fails while the
  # holder is missing.
  def holder_owner_in_txn(txn, assignment_id), do: assignment_owner_in_txn(txn, assignment_id)

  defp revision_binding(call) do
    case {call.params[:artifact_id], call.params[:content_sha256]} do
      {id, hash} when is_binary(id) and is_binary(hash) -> %{artifactId: id, contentSha256: hash}
      _ -> nil
    end
  end

  # Stored as data, the transitions are built inside the commit, from the
  # same result, instead of after it.
  # `transitions` builds the commit's transitions given an owner lookup. After
  # the commit (the closure) a missing holder fails the lookup, as it always
  # has; inside the commit (data) it defers the owner to replay.
  defp transaction_with_row_commits(db, fun, transitions) do
    case DB.transaction_then(
           db,
           fun,
           fn txn, result ->
             Tightbeam.Wakes.row_commit_in_txn(
               txn,
               transitions.(txn, result, &assignment_owner_in_txn/2)
             )

             result
           end,
           data_kind: "row-commit-effects",
           data_transitions: fn txn, result ->
             {result, transitions.(txn, result, &owner_or_deferred_in_txn/2)}
           end
         ) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  defp transaction(db, fun) do
    case DB.transaction(db, fun) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  defp id(prefix), do: prefix <> Tightbeam.Id.uuid4()

  defp now, do: System.system_time(:millisecond)

  defp retirement_provenance_actor(_txn, "user:" <> user_id, _owner_user_id),
    do: {user_id, nil, nil}

  # This function is reached by the internal retirement transaction, not by
  # public principal decoding. Never put the process identity in a session FK.
  defp retirement_provenance_actor(_txn, "process:tightbeam", _owner_user_id),
    do: {nil, nil, "process:tightbeam"}

  defp retirement_provenance_actor(_txn, "process:" <> _name, _owner_user_id),
    do: {nil, nil, nil}

  defp retirement_provenance_actor(txn, "session:" <> session_key, owner_user_id),
    do: retirement_session_or_owner(txn, session_key, owner_user_id)

  defp retirement_provenance_actor(txn, principal, owner_user_id),
    do: retirement_session_or_owner(txn, principal, owner_user_id)

  defp retirement_session_or_owner(txn, session_key, _owner_user_id) do
    case Txn.q(txn, "SELECT sessionKey FROM sessions WHERE sessionKey=?1", [session_key]) do
      [[^session_key]] ->
        {nil, session_key, nil}

      [] ->
        raise ArgumentError,
              "retirement interruption requires a representable user or session principal; got #{inspect(session_key)}"
    end
  end

  defp valid_reopen_reason(reason) when is_binary(reason) do
    if length(String.to_charlist(reason)) in 1..2000 and String.trim(reason) != "",
      do: :ok,
      else:
        error("invalid_reason", "reason must be 1..2000 non-blank characters naming the repair")
  end

  defp valid_reopen_reason(nil),
    do: error("missing_reason", "reopen requires a reason naming why this card must reopen")

  defp valid_reopen_reason(_), do: error("invalid_reason", "reason must be text")

  defp valid_revocation_reason(reason) when is_binary(reason) do
    # SQLite counts Unicode code points for this CHECK, so the application
    # guard uses the same unit and always returns a named refusal first.
    length_in_code_points = length(String.to_charlist(reason))

    if length_in_code_points in 1..2000 and String.trim(reason) != "",
      do: :ok,
      else:
        error(
          "invalid_reason",
          "reason must be 1..2000 non-blank characters naming the revocation"
        )
  end

  defp valid_revocation_reason(nil),
    do: error("missing_reason", "revocation requires a reason naming why this card is revoked")

  defp valid_revocation_reason(_), do: error("invalid_reason", "reason must be text")

  defp current_reopening_id(txn, assignment_id) do
    case Txn.q(
           txn,
           "SELECT id FROM assignment_reopenings WHERE assignmentId=?1 ORDER BY id DESC LIMIT 1",
           [assignment_id]
         ) do
      [[reopening_id]] -> reopening_id
      [] -> nil
    end
  end

  defp revoked_by?(txn, assignment, {:process, name}) do
    process_event_in_txn(txn, assignment.id, "revoke-assignment")["principal"] ==
      "process:" <> name
  end

  defp revoked_by?(_txn, assignment, {:user, user}), do: assignment.closedByUser == user

  defp revoked_by?(_txn, assignment, {:session, session}),
    do: assignment.closedBySession == session

  defp columns do
    "id, subject, holderKey, holderRole, holderFallback, openedByUser, openedBySession, currentOpenerSessionKey, " <>
      "openedAt, state, outcome, closedAt, closedByUser, closedBySession, closedByProcess, closingAttestId, " <>
      "(SELECT r.reason FROM assignment_revocation_generations g " <>
      "JOIN assignment_revocations r ON r.id = g.revocationId " <>
      "WHERE g.assignmentId = assignments.id AND g.reopeningId IS " <>
      "(SELECT reopening.id FROM assignment_reopenings reopening " <>
      "WHERE reopening.assignmentId = assignments.id ORDER BY reopening.id DESC LIMIT 1))" <>
      ", workItemId, reviewsAssignmentId, holderHarness, holderProvider, parentAssignmentId, " <>
      "COALESCE((SELECT effectKind FROM assignment_effects WHERE assignmentId = assignments.id), " <>
      "CASE WHEN reviewsAssignmentId IS NULL THEN 'code' ELSE 'review' END), " <>
      "COALESCE((SELECT priority FROM assignment_priorities WHERE assignmentId=assignments.id), " <>
      "(SELECT priority FROM work_item_priorities WHERE workItemId=assignments.workItemId), " <>
      "CAST(COALESCE((SELECT value FROM org_settings WHERE key='default-priority'),'4') AS INTEGER))"
  end

  defp assignment([
         id,
         subject,
         holder_key,
         holder_role,
         holder_fallback,
         opened_by_user,
         opened_by_session,
         current_opener_session_key,
         opened_at,
         state,
         outcome,
         closed_at,
         closed_by_user,
         closed_by_session,
         closed_by_process,
         closing_attest_id,
         revocation_reason,
         work_item_id,
         reviews_assignment_id,
         holder_harness,
         holder_provider,
         parent_assignment_id,
         effect_kind,
         priority
       ]) do
    %{
      id: id,
      subject: subject,
      holderKey: holder_key,
      holderRole: holder_role,
      holderFallback: holder_fallback == 1,
      openedByUser: opened_by_user,
      openedBySession: opened_by_session,
      currentOpenerSessionKey: current_opener_session_key,
      openedAt: opened_at,
      state: state,
      outcome: outcome,
      closedAt: closed_at,
      closedByUser: closed_by_user,
      closedBySession: closed_by_session,
      closedByProcess: closed_by_process,
      closingAttestId: closing_attest_id,
      revocationReason: revocation_reason,
      workItemId: work_item_id,
      reviewsAssignmentId: reviews_assignment_id,
      parentAssignmentId: parent_assignment_id,
      holderHarness: holder_harness,
      holderProvider: holder_provider,
      effectKind: effect_kind,
      priority: priority
    }
  end

  defp inherited_priority_in_txn(txn, work_item_id) do
    case Txn.q(
           txn,
           """
           SELECT COALESCE(
             (SELECT priority FROM work_item_priorities WHERE workItemId=?1),
             CAST(COALESCE((SELECT value FROM org_settings WHERE key='default-priority'),'4') AS INTEGER)
           )
           """,
           [work_item_id]
         ) do
      [[priority]] -> priority
    end
  end

  defp attest([
         id,
         assignment_id,
         kind,
         verdict_kind,
         note,
         by_session,
         by_user,
         producer,
         producer_command,
         by_harness,
         by_provider,
         commit_refs,
         artifact_id,
         content_sha256,
         wait_id,
         ts
       ]) do
    %{
      id: id,
      assignmentId: assignment_id,
      kind: kind,
      verdictKind: verdict_kind,
      note: note,
      bySession: by_session,
      byUser: by_user,
      producer: producer,
      producerCommand: producer_command,
      byHarness: by_harness,
      byProvider: by_provider,
      commitRefs: commit_refs && JSON.decode!(commit_refs),
      artifactId: artifact_id,
      contentSha256: content_sha256,
      waitId: wait_id,
      ts: ts
    }
  end

  defp reopening([
         id,
         assignment_id,
         ts,
         reopened_by_user,
         reopened_by_session,
         reason,
         prior_outcome,
         prior_closed_at,
         prior_closed_by_user,
         prior_closed_by_session,
         prior_closed_by_process,
         prior_closing_attest_id
       ]) do
    %{
      id: id,
      assignmentId: assignment_id,
      ts: ts,
      reopenedByUser: reopened_by_user,
      reopenedBySession: reopened_by_session,
      reason: reason,
      priorOutcome: prior_outcome,
      priorClosedAt: prior_closed_at,
      priorClosedByUser: prior_closed_by_user,
      priorClosedBySession: prior_closed_by_session,
      priorClosedByProcess: prior_closed_by_process,
      priorClosingAttestId: prior_closing_attest_id
    }
  end
end
