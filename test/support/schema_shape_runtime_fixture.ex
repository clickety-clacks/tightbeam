defmodule Tightbeam.SchemaShapeRuntimeFixture do
  @moduledoc false
  import ExUnit.Assertions
  alias Tightbeam.{DB, NoticeBatcher, Schema}
  @shape "holder-role-provenance-v1-0118"
  @row_driven_rules_shape "row-driven-rules-v1-019"
  @identity_render_stamp_previous_shape "effort-request-exit-v1-019"
  @effort_request_exit_previous_shape "notice-batching-v1-019"
  @notice_batching_pre_liveness_shape "notice-batching-pre-liveness-v1-019"
  @terminal_decision_shape "terminal-operator-decision-parity-v1"
  @operator_decision_shape "operator-decision-requests-v1"
  @model_identity_shape "model-identity-v1"
  @be61_shape "model-identity-message-envelope-v2"
  @batch_delivery_guard_names [
    "supervision_lineage_fire_requires_sidecar",
    "supervision_fired_lineage_sidecar_required_delete",
    "supervision_fired_lineage_sidecar_identity_immutable"
  ]
  @dated_holder_continuation_clause """
  AND w.prompt IS NOT NULL AND (
    w.waitMode IN ('dependency','after-turn') OR
    (w.waitMode IS NULL AND w.conditionKind IS NULL AND w.targetRole IS NULL
     AND w.creatorSessionKey=a.holderKey AND w.dueAt>w.createdAt)
  )
  """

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

  @model_identity_messages_ddl """
  CREATE TABLE messages (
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
    attentionTier          INTEGER NOT NULL DEFAULT 0
  )
  """

  # Exact pre-A-R4 tables. Migration fixtures begin from a current in-memory
  # database, so they must remove the current nullable columns before assigning
  # an older shape stamp. The stamp remains the production migration authority.
  @pre_row_driven_artifacts_ddl """
  CREATE TABLE artifacts (
    artifactId TEXT PRIMARY KEY,
    kind TEXT NOT NULL CHECK (kind IN ('spec','report','doc','data','other')),
    title TEXT NOT NULL,
    description TEXT,
    createdBySession TEXT NOT NULL REFERENCES sessions(sessionKey),
    workItemId TEXT NOT NULL REFERENCES work_items(id),
    parentSession TEXT REFERENCES sessions(sessionKey),
    originPath TEXT NOT NULL,
    contentSha256 TEXT,
    recordedMessageId TEXT REFERENCES messages(id),
    recordedTurnEvidence TEXT NOT NULL DEFAULT 'none'
      CHECK (recordedTurnEvidence IN ('tool-call-observed','session-concurrent','none')),
    state TEXT NOT NULL DEFAULT 'in-workspace'
      CHECK (state IN ('in-workspace','archived','released')),
    home TEXT,
    createdAt INTEGER NOT NULL,
    updatedAt INTEGER NOT NULL,
    CHECK ((state = 'archived') = (home IS NOT NULL))
  )
  """

  @pre_row_driven_attests_ddl """
  CREATE TABLE attests (
    id TEXT PRIMARY KEY,
    assignmentId TEXT NOT NULL REFERENCES assignments(id),
    kind TEXT NOT NULL CHECK(kind IN ('progress', 'completion', 'surrender', 'verdict')),
    verdictKind TEXT NULL,
    note TEXT NULL CHECK(note IS NULL OR length(trim(note)) BETWEEN 1 AND 2000),
    bySession TEXT NULL REFERENCES sessions(sessionKey),
    byUser TEXT NULL REFERENCES users(userId),
    producer TEXT NULL,
    producerCommand TEXT NULL,
    byHarness TEXT NULL,
    byProvider TEXT NULL,
    commitRefs TEXT NULL,
    ts INTEGER NOT NULL,
    CHECK(
      (kind IN ('progress', 'completion', 'surrender') AND bySession IS NOT NULL AND
       byUser IS NULL AND verdictKind IS NULL)
      OR
      (kind = 'verdict' AND verdictKind IS NOT NULL AND
       ((bySession IS NOT NULL) != (byUser IS NOT NULL)))
    ),
    CHECK(producer IS NULL OR kind = 'verdict'),
    CHECK(producerCommand IS NULL OR producer IS NOT NULL),
    CHECK(byHarness IS NULL OR kind = 'verdict'),
    CHECK(byProvider IS NULL OR kind = 'verdict')
  )
  """

  # Historical tests start from captured pre-O2 bytes, not a relabeled current bootstrap.
  defp load_admission_fixture(db) do
    fixture = File.read!(Path.join(Path.expand("..", __DIR__), "fixtures/o2_admission_v1.sql"))

    assert Base.encode16(:crypto.hash(:sha256, fixture), case: :lower) ==
             "ad7de70a2a921045e5cb78075e3e87d08e821929b86b81b8ef5c479b3292af1e"

    :ok = DB.execute(db, fixture)
    :ok = DB.execute(db, "PRAGMA foreign_keys=ON")

    assert {:ok, [["row-driven-admission-v1-019"]]} =
             DB.query(db, "SELECT shape FROM schema_stamp")

    refute "noticeState" in table_columns(db, "rail_remedy_episodes")
    :ok
  end

  def run!(proof, opts) do
    tmp = Path.join(System.tmp_dir!(), "schema-shape-cold-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    tmp = Tightbeam.LiveBaseAdmission.canonical!(tmp)
    prepared = Tightbeam.GuardRuntimeFixture.prepare!(tmp, "schema_shape_runtime.exs")

    try do
      {output, status} =
        System.cmd(prepared.executable, prepared.args ++ [proof, JSON.encode!(opts)],
          env: prepared.env,
          stderr_to_stdout: true
        )

      File.write!(Path.join(tmp, "runtime.log"), output)
      assert status == 0, output
      assert output =~ "schema-shape-cold: ok", output
    after
      :ok
    end
  end

  @doc false
  def seed_operator_predecessor!(path, payload_root \\ Application.app_dir(:tightbeam)) do
    base = Path.dirname(path)
    File.mkdir_p!(base)

    {:ok, db} =
      DB.start_link(
        path: path,
        name: nil,
        guard_inputs: [],
        payload_root: payload_root
      )

    :ok = load_admission_fixture(db)
    downgrade_row_driven_rules(db)

    :ok =
      DB.execute(db, """
      DROP TRIGGER decision_requests_terminal_insert_guard;
      DROP TRIGGER decision_requests_terminal_update_guard;
      DROP TABLE decision_request_integrity_evidence;
      DROP TABLE decision_request_terminal_epoch;
      ALTER TABLE decision_requests DROP COLUMN ruledViaPrincipal;
      ALTER TABLE decision_requests DROP COLUMN ruledViaSessionState;
      ALTER TABLE sessions DROP COLUMN identityGuidanceDigest;
      ALTER TABLE sessions DROP COLUMN identityRenderContract;
      UPDATE schema_stamp SET shape = '#{@operator_decision_shape}', stampedAt = 1;
      """)

    :ok = GenServer.stop(db)
  end

  def proof!("activation", base, opts) do
    activated = opts.activated
    boundary = opts.boundary
    unique = System.unique_integer([:positive])
    path = Path.join(base, "state.db")
    first = :"activation_before_#{unique}"
    second = :"activation_after_#{unique}"

    {:ok, first_pid} = start_db!(path, first)
    assert :ok = load_admission_fixture(first)
    downgrade_row_driven_rules(first)
    unless activated, do: drop_liveness_activation(first)
    assert :ok = DB.execute(first, "ALTER TABLE sessions DROP COLUMN identityGuidanceDigest")
    assert :ok = DB.execute(first, "ALTER TABLE sessions DROP COLUMN identityRenderContract")

    predecessor =
      if activated,
        do: @identity_render_stamp_previous_shape,
        else: @notice_batching_pre_liveness_shape

    assert {:ok, _} = DB.query(first, "UPDATE schema_stamp SET shape=?1", [predecessor])

    {:ok, interposer} =
      Tightbeam.SchemaShapeTest.FailingDb.start_link(
        db: first,
        fragment: "SELECT shape FROM schema_stamp",
        skip: boundary + 1
      )

    assert_raise CaseClauseError, fn -> Schema.ensure_all(interposer) end

    expected =
      Enum.at(
        if(activated,
          do: [
            "identity-universal-root-render-v1-019",
            "row-driven-rules-v1-019",
            "row-driven-waits-v1-019"
          ],
          else: [
            "identity-universal-root-render-pre-liveness-v1-019",
            "row-driven-rules-pre-liveness-v1-019",
            "row-driven-waits-pre-liveness-v1-019"
          ]
        ),
        boundary - 1
      )

    assert {:ok, [[^expected]]} = DB.query(first, "SELECT shape FROM schema_stamp")
    assert table?(first, "supervision_liveness_sidecar") == activated
    :ok = GenServer.stop(interposer)
    :ok = stop_db!(first_pid)

    {:ok, second_pid} = start_db!(path, second)
    assert :ok = Schema.ensure_all(second)
    assert {:ok, [[@shape]]} = DB.query(second, "SELECT shape FROM schema_stamp")
    assert table?(second, "supervision_liveness_sidecar")
    assert {:ok, []} = DB.query(second, "PRAGMA foreign_key_check")
    assert :ok = Schema.ensure_all(second)
    :ok = stop_db!(second_pid)
  end

  def proof!("operator", base, opts) do
    unique = System.unique_integer([:positive])
    path = Path.join(base, "state.db")
    first = :"terminal_parity_before_#{unique}"
    second = :"terminal_parity_after_#{unique}"

    {:ok, first_pid} = start_db!(path, first)
    assert :ok = load_admission_fixture(first)
    downgrade_row_driven_rules(first)

    :ok =
      DB.execute(first, """
      DROP TRIGGER decision_requests_terminal_insert_guard;
      DROP TRIGGER decision_requests_terminal_update_guard;
      DROP TABLE decision_request_integrity_evidence;
      DROP TABLE decision_request_terminal_epoch;
      ALTER TABLE decision_requests DROP COLUMN ruledViaPrincipal;
      ALTER TABLE decision_requests DROP COLUMN ruledViaSessionState;
      ALTER TABLE sessions DROP COLUMN identityGuidanceDigest;
      ALTER TABLE sessions DROP COLUMN identityRenderContract;
      UPDATE schema_stamp SET shape = '#{@operator_decision_shape}', stampedAt = 1;
      """)

    :ok = stop_db!(first_pid)

    {:ok, second_pid} = start_db!(path, second)
    assert :ok = Schema.ensure_all(second)
    assert {:ok, [[@shape]]} = DB.query(second, "SELECT shape FROM schema_stamp")

    assert {:ok, [[@terminal_decision_shape, 0]]} =
             DB.query(
               second,
               "SELECT schemaVersion, legacyRulingFactMaxId FROM decision_request_terminal_epoch WHERE id=0"
             )

    assert_batch_delivery_guards!(second)

    :ok = stop_db!(second_pid)
  end

  def proof!("d483", base, opts) do
    unique = System.unique_integer([:positive])
    path = Path.join(base, "state.db")
    first = :"d483_terminal_liveness_before_#{unique}"
    second = :"d483_terminal_liveness_after_#{unique}"

    fixture =
      Path.expand("..", __DIR__)
      |> Path.join("fixtures/d483a9c8_terminal_liveness.sqlite3.gz.b64")
      |> File.read!()
      |> String.replace(~r/\s+/u, "")
      |> Base.decode64!()
      |> :zlib.gunzip()

    assert Base.encode16(:crypto.hash(:sha256, fixture), case: :lower) ==
             "593308eb122ea1140a592b667afea41c501f99003949025ad29fea407d74eeb0"

    File.mkdir_p!(base)
    Process.put(:expected_schema, @terminal_decision_shape)
    File.write!(path, fixture)

    {:ok, first_pid} = start_db!(path, first)
    assert {:ok, [[@terminal_decision_shape]]} = DB.query(first, "SELECT shape FROM schema_stamp")
    assert table?(first, "wake_cancellations")

    {:ok, interposer} =
      Tightbeam.SchemaShapeTest.FailingDb.start_link(
        db: first,
        fragment: "SELECT shape FROM schema_stamp",
        skip: 2
      )

    assert_raise CaseClauseError, fn -> Schema.ensure_all(interposer) end

    assert {:ok, [[@effort_request_exit_previous_shape]]} =
             DB.query(first, "SELECT shape FROM schema_stamp")

    refute "waitMode" in table_columns(first, "wakes")

    assert {:ok, []} =
             DB.query(
               first,
               "SELECT name FROM sqlite_master WHERE name='supervision_liveness_sidecar_insert_coherent'"
             )

    refute table?(first, "notice_batches")

    Enum.each(@batch_delivery_guard_names, fn name ->
      refute object_sql(first, "trigger", name) =~ "notice_batches"
    end)

    :ok = GenServer.stop(interposer)
    :ok = stop_db!(first_pid)

    {:ok, second_pid} = start_db!(path, second)
    assert :ok = Schema.ensure_all(second)
    assert {:ok, [[@shape]]} = DB.query(second, "SELECT shape FROM schema_stamp")
    assert "identityGuidanceDigest" in table_columns(second, "sessions")
    assert "waitMode" in table_columns(second, "wakes")

    assert object_sql(second, "trigger", "supervision_liveness_sidecar_insert_coherent") =~
             "coherentpendingwake"

    assert object_sql(second, "trigger", "wakes_typed_cancellation_required") =~
             "pendingwakecancellationrequirestypedprovenance"

    assert_batch_delivery_guards!(second)

    :ok = stop_db!(second_pid)
  end

  def proof!("coverage", base, opts) do
    activated = opts.activated
    unique = System.unique_integer([:positive])
    path = Path.join(base, "state.db")
    first = :"admission_before_#{unique}"
    second = :"admission_after_#{unique}"
    {:ok, first_pid} = start_db!(path, first)
    assert :ok = load_admission_fixture(first)

    # Exact trigger SQL from accepted G-C 32911d0c; only heredoc indentation removed.
    prior =
      File.read!(
        Path.join(Path.expand("..", __DIR__), "fixtures/row_wakes/admission-trigger-32911d0c.sql")
      )

    assert Base.encode16(:crypto.hash(:sha256, prior), case: :lower) ==
             "1b87873ea6360d8954d27f1b6c7a79815a9e617d80b4e4ed62d4f6dfef68c6a0"

    assert :ok = DB.execute(first, "DROP TRIGGER supervision_liveness_sidecar_insert_coherent")
    assert :ok = DB.execute(first, prior)

    assert object_sql(first, "trigger", "supervision_liveness_sidecar_insert_coherent") =~
             "w.creatorsessionkey=a.holderkey"

    unless activated, do: drop_liveness_activation(first)

    predecessor =
      if activated,
        do: "row-driven-coverage-v1-019",
        else: "row-driven-coverage-pre-liveness-v1-019"

    assert {:ok, _} = DB.query(first, "UPDATE schema_stamp SET shape=?1", [predecessor])
    :ok = stop_db!(first_pid)

    {:ok, second_pid} = start_db!(path, second)
    assert :ok = Schema.ensure_all(second)
    assert {:ok, [[@shape]]} = DB.query(second, "SELECT shape FROM schema_stamp")
    trigger = object_sql(second, "trigger", "supervision_liveness_sidecar_insert_coherent")
    refute trigger =~ "creator.owneruserid=w.owneruserid"
    assert_timed_holder_continuation_guard!(trigger)
    assert trigger =~ "t.sessionkey=w.creatorsessionkey"
    assert :ok = Schema.ensure_all(second)

    assert object_sql(second, "trigger", "supervision_liveness_sidecar_insert_coherent") ==
             trigger

    :ok = stop_db!(second_pid)
  end

  defp start_db!(path, name) do
    base = Path.dirname(path)
    inputs = []

    inputs =
      if File.exists?(path) and not File.exists?(Path.join(base, "build-owner.json")) do
        manifest =
          File.read!(Path.join(Application.app_dir(:tightbeam), "build-manifest.json"))
          |> JSON.decode!()

        transition =
          JSON.encode!(%{
            "base" => base,
            "source" => "unmarked",
            "target" => manifest["buildIdentity"],
            "expectedSchema" => Process.get(:expected_schema)
          })

        Keyword.put(inputs, :transition, transition)
      else
        inputs
      end

    DB.start_link(path: path, name: name, guard_inputs: inputs)
  end

  defp stop_db!(pid) do
    {:ok, [[shape]]} = DB.query(pid, "SELECT shape FROM schema_stamp")
    Process.put(:expected_schema, shape)
    GenServer.stop(pid)
  end

  defp table?(db, name) do
    {:ok, rows} =
      DB.query(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1", [name])

    rows == [[1]]
  end

  defp downgrade_decision_requests_to_model_identity(db) do
    downgrade_row_driven_rules(db)

    :ok =
      DB.execute(db, """
      DROP INDEX decision_requests_owner;
      DROP INDEX decision_requests_key;
      DROP INDEX decision_requests_one_open;
      DROP INDEX decision_requests_effort_generation;
      DROP INDEX decision_requests_operator_open;
      DROP TABLE decision_requests;
      #{@be61_decision_requests_ddl};
      CREATE INDEX decision_requests_owner
        ON decision_requests (ownerUserId, status);
      CREATE INDEX decision_requests_key
        ON decision_requests (raiserId, statuteName, actionKey);
      CREATE UNIQUE INDEX decision_requests_one_open
        ON decision_requests (raiserId, statuteName, actionKey)
        WHERE kind = 'statute' AND status = 'open';
      CREATE UNIQUE INDEX decision_requests_effort_generation
        ON decision_requests (assignmentId, effortGeneration) WHERE kind = 'effort';
      DROP INDEX messages_session;
      DROP INDEX messages_client_dedupe;
      DROP TABLE messages;
      #{@model_identity_messages_ddl};
      CREATE INDEX messages_session ON messages (sessionKey, seq);
      CREATE UNIQUE INDEX messages_client_dedupe
        ON messages (sessionKey, deviceId, clientMessageId)
        WHERE clientMessageId IS NOT NULL AND deviceId IS NOT NULL;
      ALTER TABLE sessions DROP COLUMN identityGuidanceDigest;
      ALTER TABLE sessions DROP COLUMN identityRenderContract;
      UPDATE schema_stamp SET shape = '#{@model_identity_shape}', stampedAt = 1;
      """)

    :ok
  end

  defp downgrade_row_driven_rules(db) do
    downgrade_row_driven_waits(db)
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

    try do
      :ok =
        DB.execute(db, """
        DROP TABLE attests;
        DROP INDEX artifacts_producer;
        DROP INDEX artifacts_work_item;
        DROP INDEX artifacts_created_by_session;
        DROP INDEX artifacts_recorded_message;
        DROP TABLE artifacts;
        #{@pre_row_driven_artifacts_ddl};
        CREATE INDEX artifacts_work_item ON artifacts (workItemId);
        CREATE INDEX artifacts_created_by_session ON artifacts (createdBySession);
        CREATE INDEX artifacts_recorded_message ON artifacts (recordedMessageId);
        #{@pre_row_driven_attests_ddl};
        """)
    after
      :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
    end
  end

  defp downgrade_row_driven_waits(db) do
    downgrade_assignment_source_replacement_cancellation!(db)
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

    try do
      # Captured verbatim from the reviewed G-B source, schema.ex:292 and :688.
      prior_sidecar =
        File.read!(
          Path.join(Path.expand("..", __DIR__), "fixtures/row_wakes/sidecar-40bd6fc1.sql")
        )

      :ok =
        DB.execute(db, """
        CREATE TEMP TABLE gc_sidecar_rows AS SELECT * FROM supervision_liveness_sidecar;
        DROP TABLE supervision_liveness_sidecar;
        #{prior_sidecar}
        DROP TRIGGER supervision_liveness_sidecar_insert_coherent;
        INSERT INTO supervision_liveness_sidecar SELECT * FROM gc_sidecar_rows;
        DROP TABLE gc_sidecar_rows;
        """)

      :ok =
        DB.execute(db, """
        ALTER TABLE effort_checkin_generations DROP COLUMN reliefStartedAt;
        ALTER TABLE effort_checkin_generations DROP COLUMN reliefExcludedMs;
        DROP INDEX wakes_wait_recognition;
        DROP INDEX IF EXISTS wakes_delivered_obligation;
        DROP INDEX condition_facts_owner_match;
        ALTER TABLE condition_facts DROP COLUMN ownerUserId;
        ALTER TABLE wakes DROP COLUMN ownerUserId;
        ALTER TABLE wakes DROP COLUMN obligationRef;
        ALTER TABLE wakes DROP COLUMN waitMode;
        ALTER TABLE wakes DROP COLUMN predicate;
        ALTER TABLE wakes DROP COLUMN resolverKind;
        ALTER TABLE wakes DROP COLUMN resolverId;
        ALTER TABLE wakes DROP COLUMN resolverHolder;
        ALTER TABLE wakes DROP COLUMN resolverAddressee;
        ALTER TABLE wakes DROP COLUMN necessity;
        ALTER TABLE wakes DROP COLUMN verificationAssignmentId;
        ALTER TABLE wakes DROP COLUMN verificationHolderKey;
        ALTER TABLE wakes DROP COLUMN selectedPolicyName;
        ALTER TABLE wakes DROP COLUMN verificationState;
        ALTER TABLE wakes DROP COLUMN verificationAttestId;
        ALTER TABLE wakes DROP COLUMN verificationNoticeWakeId;
        ALTER TABLE wakes DROP COLUMN originatingTurnSeq;
        ALTER TABLE wakes DROP COLUMN recognitionAt;
        ALTER TABLE wakes DROP COLUMN recognitionPath;
        ALTER TABLE wakes DROP COLUMN recognitionReason;
        ALTER TABLE wakes DROP COLUMN recognitionEvidence;
        ALTER TABLE wakes DROP COLUMN recognitionDisposition;
        ALTER TABLE wakes DROP COLUMN recognitionTransition;
        ALTER TABLE attests DROP COLUMN waitId;
        UPDATE schema_stamp SET shape='#{@row_driven_rules_shape}', stampedAt=1;
        """)
    after
      :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
    end
  end

  def downgrade_effort_holder_activity_cancellation!(db) do
    if table?(db, "effort_holder_activity_cancellation_epoch") do
      predecessor_ddl = Schema.assignment_source_replacement_cancellation_ddl()

      {:ok, columns} = DB.query(db, "PRAGMA table_info(wake_cancellations)")
      column_names = Enum.map_join(columns, ",", &Enum.at(&1, 1))

      {:ok, trigger_rows} =
        DB.query(
          db,
          "SELECT sql FROM sqlite_master WHERE type='trigger' AND name IN ('wake_cancellations_pending_insert','wakes_typed_cancellation_required') ORDER BY name"
        )

      assert length(trigger_rows) == 2
      trigger_ddls = Enum.map_join(trigger_rows, ";\n", &hd/1)
      {:ok, [[foreign_keys]]} = DB.query(db, "PRAGMA foreign_keys")
      {:ok, [[legacy_alter_table]]} = DB.query(db, "PRAGMA legacy_alter_table")

      assert :ok = DB.execute(db, "PRAGMA foreign_keys=OFF")
      assert :ok = DB.execute(db, "PRAGMA legacy_alter_table=ON")

      try do
        assert :ok =
                 DB.execute(db, """
                 DROP TRIGGER wake_cancellations_pending_insert;
                 DROP TRIGGER wakes_typed_cancellation_required;
                 DROP TABLE effort_holder_activity_cancellation_epoch;
                 DELETE FROM supervision_liveness_migrations WHERE migrationId IN ('row-reaction-cancellation/v1','retirement-continuation-cancellation/v1');
                 ALTER TABLE wake_cancellations RENAME TO wake_cancellations_effort_activity_current;
                 #{predecessor_ddl};
                 INSERT INTO wake_cancellations (#{column_names})
                   SELECT #{column_names} FROM wake_cancellations_effort_activity_current;
                 DROP TABLE wake_cancellations_effort_activity_current;
                 #{trigger_ddls};
                 """)
      after
        assert :ok = DB.execute(db, "PRAGMA legacy_alter_table=#{legacy_alter_table}")
        assert :ok = DB.execute(db, "PRAGMA foreign_keys=#{foreign_keys}")
      end

      assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
    end

    :ok
  end

  def downgrade_assignment_source_replacement_cancellation!(db) do
    if DB.query(db, "SELECT shape FROM schema_stamp") == {:ok, [[@shape]]},
      do: downgrade_custody!(db)

    downgrade_effort_holder_activity_cancellation!(db)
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
      :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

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
        :ok = DB.execute(db, "PRAGMA foreign_keys = #{foreign_keys}")
      end
    end
  end

  def downgrade_supervision_recorded_state!(db) do
    if DB.query(db, "SELECT 1 FROM sqlite_master WHERE name='supervision_state_migration'") ==
         {:ok, [[1]]} do
      :ok =
        DB.execute(db, """
        DROP TRIGGER supervision_record_controller_end;
        DROP TRIGGER supervision_forget_settled_controller;
        DROP TRIGGER patrol_terminal_checkpoint_rewind;
        DROP TRIGGER patrol_terminal_checkpoint_insert;
        DROP INDEX supervision_liveness_ended_controller;
        DROP INDEX idle_cleanup_pending_group;
        DROP TABLE supervision_ended_controllers;
        ALTER TABLE patrol_failure_boundary DROP COLUMN lastTurnSeq;
        ALTER TABLE sessions DROP COLUMN idleCleanupObservedWake;
        ALTER TABLE sessions DROP COLUMN idleCleanupPreviousWake;
        ALTER TABLE wakes DROP COLUMN idleCleanupObserved;
        ALTER TABLE wakes DROP COLUMN idleCleanupGroup;
        ALTER TABLE wakes DROP COLUMN idleCleanupRecorded;
        DROP TABLE idle_cleanup_state;
        DROP TABLE supervision_state_migration;
        """)
    end

    :ok
  end

  def downgrade_ephemeral!(db) do
    assert :ok =
             DB.execute(db, """
             DROP TABLE IF EXISTS ephemeral_sessions;
             DROP TABLE IF EXISTS ephemeral_migration;
             """)
  end

  # A synthetic predecessor must remove the current custody additions before
  # assigning an older stamp. Historical rows and origin fields are retained.
  def downgrade_attest_lifecycle!(db) do
    assert {:ok, :ok} =
             DB.migration_transaction(db, :test_attest_lifecycle_predecessor, [], [], fn txn ->
               [[sql]] = DB.Txn.q(txn, "SELECT sql FROM sqlite_master WHERE name='attests'")

               old =
                 String.replace(
                   sql,
                   "verdictKind IS NULL AND (bySession IS NULL OR byUser IS NULL)",
                   "bySession IS NOT NULL AND byUser IS NULL AND verdictKind IS NULL"
                 )

               assert old != sql
               [[version]] = DB.Txn.q(txn, "PRAGMA schema_version")
               :ok = DB.Txn.exec(txn, "PRAGMA writable_schema = ON")
               DB.Txn.q(txn, "UPDATE sqlite_master SET sql=?1 WHERE name='attests'", [old])
               :ok = DB.Txn.exec(txn, "PRAGMA schema_version = #{version + 1}")
               :ok = DB.Txn.exec(txn, "PRAGMA writable_schema = RESET")
               :ok
             end)
  end

  def downgrade_custody!(db) do
    downgrade_attest_lifecycle!(db)
    assert {:ok, [[@shape]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM wire_idempotency WHERE operation='session-custody-transfer'"
             )

    assert :ok = DB.execute(db, "DROP INDEX IF EXISTS decision_requests_wait_raiser")

    for {table, column} <- [
          {"assignments", "currentOpenerSessionKey"},
          {"decision_requests", "currentRaiserSessionKey"},
          {"decision_requests", "currentExpecterSessionKey"},
          {"harklight_wake_deliveries", "currentRecipientSessionKey"},
          {"harklight_wake_handles", "currentReceiverSessionKey"},
          {"harklight_send_operations", "currentReceiverSessionKey"}
        ] do
      assert {:ok, [[0]]} =
               DB.query(db, "SELECT COUNT(*) FROM #{table} WHERE #{column} IS NOT NULL")

      assert :ok = DB.execute(db, "ALTER TABLE #{table} DROP COLUMN #{column}")
    end

    assert {:ok, :ok} =
             DB.migration_transaction(
               db,
               :schema_shape_custody_predecessor,
               [],
               ["PRAGMA writable_schema = OFF"],
               fn txn ->
                 expected_reparent_sql = Tightbeam.SessionReparent.multi_table_sql()

                 assert [[^expected_reparent_sql]] =
                          Tightbeam.DB.Txn.q(
                            txn,
                            "SELECT sql FROM sqlite_master WHERE type='table' AND name='session_reparent_events'"
                          )

                 [[wire_sql]] =
                   Tightbeam.DB.Txn.q(
                     txn,
                     "SELECT sql FROM sqlite_master WHERE type='table' AND name='wire_idempotency'"
                   )

                 assert String.contains?(wire_sql, "'session-custody-transfer'")
                 previous_wire_sql = String.replace(wire_sql, ",'session-custody-transfer'", "")
                 [[version]] = Tightbeam.DB.Txn.q(txn, "PRAGMA schema_version")
                 :ok = Tightbeam.DB.Txn.exec(txn, "PRAGMA writable_schema = ON")

                 Tightbeam.DB.Txn.q(
                   txn,
                   "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='session_reparent_events'",
                   [Tightbeam.SessionReparent.predecessor_table_sql()]
                 )

                 assert Tightbeam.DB.Txn.changes(txn) == 1

                 Tightbeam.DB.Txn.q(
                   txn,
                   "UPDATE sqlite_master SET sql=?1 WHERE type='table' AND name='wire_idempotency'",
                   [previous_wire_sql]
                 )

                 assert Tightbeam.DB.Txn.changes(txn) == 1

                 :ok = Tightbeam.DB.Txn.exec(txn, "PRAGMA schema_version = #{version + 1}")
                 :ok = Tightbeam.DB.Txn.exec(txn, "PRAGMA writable_schema = RESET")
                 :ok
               end
             )
  end

  def downgrade_notice_source_storage!(db) do
    downgrade_ephemeral!(db)
    downgrade_supervision_recorded_state!(db)

    case DB.query(db, "SELECT shape FROM schema_stamp") do
      {:ok, [[@shape]]} ->
        # Reconstruct the known predecessor representation, including source
        # notices emitted while seeding association history; never erase them.
        assert {:ok, [[0]]} =
                 DB.query(
                   db,
                   "SELECT COUNT(*) FROM wakes WHERE sourceClientIdentity IS NOT NULL OR sourceAttachments IS NOT NULL"
                 )

        assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM notice_batch_members")
        downgrade_continuation_retry_guard!(db)

        :ok =
          DB.execute(
            db,
            "DROP INDEX IF EXISTS holder_prod_wake_delivery; DROP INDEX IF EXISTS holder_prod_pending; DROP INDEX IF EXISTS holder_prod_quiet_wake; DROP INDEX wakes_delivered_turn; DROP INDEX IF EXISTS wakes_delivered_obligation; ALTER TABLE wakes DROP COLUMN deliveredTurnSeq; DROP TABLE wake_delivery_backfill"
          )

        assert {:ok, source_before} =
                 DB.query(
                   db,
                   "SELECT wakeId,sessionKey,origin,prompt,dueAt,state,createdAt FROM wakes ORDER BY wakeId"
                 )

        for {_name, ddl} <- NoticeBatcher.previous_source_payload_objects(),
            do: assert(:ok = DB.execute(db, ddl))

        assert {:ok, scopes} =
                 DB.query(
                   db,
                   "SELECT sourceAddress,sourceVisibilityScope FROM wakes WHERE sourceVisibilityScope IS NOT NULL ORDER BY wakeId"
                 )

        assert {:ok, _} =
                 DB.query(
                   db,
                   """
                   INSERT INTO notice_delivery_policies(policyRef,sourceWakeId,recipientAddress,sessionKey,targetRole,visibilityScope,policyRevision,deadlineAt,enabled,createdAt)
                   SELECT 'notice-policy:' || wakeId,wakeId,sourceAddress,sessionKey,targetRole,sourceVisibilityScope,?1,dueAt,1,createdAt
                   FROM wakes WHERE sourceVisibilityScope IS NOT NULL
                   """,
                   [NoticeBatcher.policy_revision()]
                 )

        assert {:ok, ^scopes} =
                 DB.query(
                   db,
                   "SELECT recipientAddress,visibilityScope FROM notice_delivery_policies ORDER BY sourceWakeId"
                 )

        assert :ok =
                 DB.execute(
                   db,
                   "DROP INDEX notice_source_client_identity; ALTER TABLE wakes DROP COLUMN sourceClientIdentity; ALTER TABLE wakes DROP COLUMN sourceAttachments; ALTER TABLE wakes DROP COLUMN sourceVisibilityScope; ALTER TABLE wakes DROP COLUMN sourceAddress"
                 )

        assert :ok =
                 DB.execute(db, """
                 DROP TRIGGER decision_requests_row_schema_revision_insert_guard;
                 DROP TRIGGER decision_requests_row_schema_revision_update_guard;
                 ALTER TABLE decision_requests DROP COLUMN rowSchemaRevision;
                 """)

        assert {:ok, ^source_before} =
                 DB.query(
                   db,
                   "SELECT wakeId,sessionKey,origin,prompt,dueAt,state,createdAt FROM wakes ORDER BY wakeId"
                 )

        assert {:ok, :ok} =
                 DB.migration_transaction(
                   db,
                   :schema_shape_source_predecessor,
                   ["PRAGMA foreign_keys=OFF", "PRAGMA legacy_alter_table=ON"],
                   ["PRAGMA legacy_alter_table=OFF", "PRAGMA foreign_keys=ON"],
                   fn txn ->
                     :ok = Tightbeam.DB.Txn.exec(txn, "DROP TABLE notice_batch_members")
                     :ok = Tightbeam.DB.Txn.exec(txn, NoticeBatcher.previous_source_member_ddl())

                     :ok =
                       Tightbeam.DB.Txn.exec(
                         txn,
                         "CREATE INDEX notice_batch_members_batch ON notice_batch_members(batchId,publicationSeq)"
                       )
                   end
                 )

      {:ok, [[_fixture_predecessor]]} ->
        refute "sourceAddress" in table_columns(db, "wakes")
    end
  end

  # Recreating an older stamp also retires the source-bound retry trigger,
  # before that fixture removes any lifecycle or batch tables it references.
  # Neither unknown DDL nor current restored-continuation data is relabeled.
  defp downgrade_continuation_retry_guard!(db) do
    previous = previous_continuation_guard!()
    current = current_continuation_guard!()

    assert {:ok, [[sql]]} =
             DB.query(
               db,
               "SELECT sql FROM sqlite_master WHERE name='supervision_liveness_sidecar_insert_coherent'"
             )

    assert normalize_guard(sql) in [
             normalize_guard(previous),
             normalize_guard(current),
             normalize_guard(historical_continuation_guard!()),
             normalize_guard(owner_scoped_continuation_guard!())
           ]

    assert {:ok, [[0]]} =
             DB.query(db, """
             SELECT count(*) FROM supervision_liveness_sidecar sidecar
             JOIN wake_retry_attempts retry ON retry.wakeId=sidecar.wakeId
             WHERE sidecar.controllerOrigin='holder_continuation' AND retry.predecessorWakeId IS NOT NULL
             """)

    assert {:ok, before} =
             DB.query(db, "SELECT rowid,* FROM supervision_liveness_sidecar ORDER BY rowid")

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               :ok = DB.Txn.exec(txn, "DROP TRIGGER supervision_liveness_sidecar_insert_coherent")

               :ok = DB.Txn.exec(txn, previous)

               # This rewind creates a pre-retirement schema. The parent-move
               # table and its trigger are one migration state, so neither may
               # remain alone.
               case DB.Txn.q(
                      txn,
                      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1",
                      ["session_retirement_parent_moves"]
                    ) do
                 [] ->
                   :ok

                 [[1]] ->
                   [[0]] =
                     DB.Txn.q(txn, "SELECT COUNT(*) FROM session_retirement_parent_moves")

                   DB.Txn.exec(txn, "DROP TABLE session_retirement_parent_moves")
               end
             end)

    assert {:ok, ^before} =
             DB.query(db, "SELECT rowid,* FROM supervision_liveness_sidecar ORDER BY rowid")
  end

  def continuation_retry_predecessor_guard!(sql) do
    reparented =
      substitute_parent_resolver(sql, &Tightbeam.Org.current_parent_reparent_sql/1)

    assert normalize_guard(reparented) == normalize_guard(previous_continuation_guard!())

    substitute_parent_resolver(sql, &Tightbeam.Org.current_parent_sql/1)
  end

  def continuation_retry_successor_guard!(sql) do
    _predecessor = continuation_retry_predecessor_guard!(sql)

    current_continuation_guard!()
    |> substitute_parent_resolver(&Tightbeam.Org.current_parent_sql/1)
    |> String.trim()
  end

  defp substitute_parent_resolver(sql, parent_resolver) do
    sql
    |> String.replace(
      "SELECT sessionKey,spawnedBy FROM sessions",
      "SELECT sessionKey,#{parent_resolver.("sessions")} FROM sessions"
    )
    |> String.replace(
      "SELECT ancestor.sessionKey,ancestor.spawnedBy",
      "SELECT ancestor.sessionKey,#{parent_resolver.("ancestor")}"
    )
    |> String.replace(
      Tightbeam.Org.current_parent_reparent_sql("sessions"),
      parent_resolver.("sessions")
    )
    |> String.replace(
      Tightbeam.Org.current_parent_reparent_sql("ancestor"),
      parent_resolver.("ancestor")
    )
  end

  def assert_timed_holder_continuation_guard!(sql) do
    assert normalize_guard(sql) =~ normalize_guard(@dated_holder_continuation_clause)
    :ok
  end

  defp previous_continuation_guard!(),
    do:
      continuation_guard_fixture!(
        "prewrite-continuation-21a4cb0e.sql",
        "6a0ae873164c029d98345843c7bdf744adcf5c512eefd910f1a456dec9df3313"
      )

  defp current_continuation_guard!() do
    recorded = recorded_continuation_guard!()

    ancestry =
      ~r/AND EXISTS \(\s*WITH RECURSIVE lineage\(sessionKey,spawnedBy\) AS \(.*?SELECT 1 FROM lineage WHERE sessionKey=w.creatorSessionKey\s*\)/s

    assert Regex.match?(ancestry, recorded)

    cross_owner = Regex.replace(ancestry, recorded, "")
    wait_mode = "AND w.waitMode IN ('dependency','after-turn') AND w.prompt IS NOT NULL"
    assert [before, after_clause] = String.split(cross_owner, wait_mode)

    current = before <> @dated_holder_continuation_clause <> after_clause
    assert_timed_holder_continuation_guard!(current)
    current
  end

  # The prior released form retained the creator-owner restriction.
  defp owner_scoped_continuation_guard!() do
    recorded = recorded_continuation_guard!()

    ancestry =
      ~r/AND EXISTS \(\s*WITH RECURSIVE lineage\(sessionKey,spawnedBy\) AS \(.*?SELECT 1 FROM lineage WHERE sessionKey=w.creatorSessionKey\s*\)/s

    assert Regex.match?(ancestry, recorded)

    Regex.replace(ancestry, recorded, """
    AND EXISTS (
      SELECT 1 FROM sessions creator
      WHERE creator.sessionKey=w.creatorSessionKey AND creator.ownerUserId=w.ownerUserId
    )
    """)
  end

  defp recorded_continuation_guard!() do
    Regex.replace(
      ~r/AND EXISTS \(SELECT 1 FROM \(SELECT t.seq AS turnSeq.*?delivery.assignmentId=w.assignmentId\)/s,
      historical_continuation_guard!(),
      "AND old.deliveredTurnSeq=failed.seq"
    )
  end

  defp historical_continuation_guard!(),
    do:
      continuation_guard_fixture!(
        "prewrite-continuation-b7a97f5c.sql",
        "ad15e01ed001f6b6cb694f0ac085bcc0724db140e7e193e92052197be1843fc3"
      )

  defp continuation_guard_fixture!(name, expected) do
    sql = File.read!(Path.join(Path.expand("..", __DIR__), "fixtures/row_wakes/#{name}"))
    assert Base.encode16(:crypto.hash(:sha256, sql), case: :lower) == expected
    sql
  end

  defp normalize_guard(sql),
    do:
      sql
      |> String.downcase()
      |> String.replace(~r/\bif\s+not\s+exists\b/u, "")
      |> String.replace(~r/\s+/u, "")
      |> String.trim_trailing(";")

  defp downgrade_wakes_to_terminal_decision(db) do
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

    try do
      :ok =
        DB.execute(db, """
        DROP TABLE notice_batch_members;
        DROP TABLE notice_batches;
        DROP TABLE IF EXISTS notice_delivery_policies;
        DROP TABLE IF EXISTS notice_batching_lane_policies;
        DROP TABLE IF EXISTS staged_message_dedupes;
        DROP TABLE IF EXISTS notice_batch_source_attachments;
        DROP TABLE admin_projection_versions;
        DROP INDEX wakes_due;
        DROP INDEX wakes_delivery;
        DROP INDEX wakes_condition;
        DROP TABLE wakes;
        CREATE TABLE wakes (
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
          CHECK (consumer != 'prompt' OR prompt IS NOT NULL)
        );
        CREATE INDEX wakes_due ON wakes (state, dueAt);
        CREATE INDEX wakes_condition ON wakes (state, conditionKind, conditionScope);
        ALTER TABLE sessions DROP COLUMN identityGuidanceDigest;
        ALTER TABLE sessions DROP COLUMN identityRenderContract;
        UPDATE schema_stamp SET shape = '#{@terminal_decision_shape}', stampedAt = 1;
        """)
    after
      :ok = DB.execute(db, "PRAGMA foreign_keys = ON")
    end
  end

  defp legacy_wake_columns do
    """
    wakeId, sessionKey, targetRole, origin, prompt, consumer, dueAt, state,
    createdAt, firedAt, reresolve, reresolveSeed, reresolveRung,
    conditionKind, conditionScope, conditionAfterId, firedBy,
    creatorSessionKey, rumination, work_item_id, assignmentId, canceledAt,
    targetGate
    """
  end

  defp model_identity_request_columns do
    """
    id, kind, raiserId, raiserSessionKey, ownerUserId, assignmentId,
    expecterSessionKey, expecterUserId, lineageRung, effortGeneration,
    deadlineWakeId, raisedAt, deadlineAt, statuteName, actionKey, question,
    options, context, status, decision, rationale, ruledBy, ruledAt,
    rulingFactId, consumedAt, parkWakeId, withdrawnBy, withdrawnReason, withdrawnAt
    """
  end

  defp model_identity_message_columns do
    """
    seq, id, sessionKey, role, content, timestamp, sender, deviceId,
    clientMessageId, replyToMessageId, replyToClientMessageId,
    llmVisibleMessageId, attachments, attentionTier
    """
  end

  defp table_names(db, name) do
    DB.query(db, "SELECT name FROM sqlite_master WHERE type='table' AND name=?1", [name])
  end

  defp index_count(db, name) do
    DB.query(db, "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name=?1", [name])
  end

  defp object_sql(db, type, name) do
    {:ok, [[sql]]} =
      DB.query(db, "SELECT sql FROM sqlite_master WHERE type=?1 AND name=?2", [type, name])

    sql
    |> String.downcase()
    |> String.replace("\"", "")
    |> String.replace(~r/\s+/u, "")
  end

  defp assert_batch_delivery_guards!(db) do
    Enum.each(@batch_delivery_guard_names, fn name ->
      assert object_sql(db, "trigger", name) =~ "notice_batches"
    end)
  end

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
    downgrade_supervision_recorded_state!(db)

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
      """)
  end
end
