defmodule Tightbeam.SchemaShapeRuntimeFixture do
  @moduledoc false
  import ExUnit.Assertions
  alias Tightbeam.{DB, NoticeBatcher, Schema}
  @shape "decision-request-concise-ask-v1"
  @dated_holder_continuation_clause """
  AND w.prompt IS NOT NULL AND (
    w.waitMode IN ('dependency','after-turn') OR
    (w.waitMode IS NULL AND w.conditionKind IS NULL AND w.targetRole IS NULL
     AND w.creatorSessionKey=a.holderKey AND w.dueAt>w.createdAt)
  )
  """

  def downgrade_concise_ask!(db) do
    {:ok, columns} = DB.query(db, "PRAGMA table_info(decision_requests)")

    if Enum.any?(columns, &(Enum.at(&1, 1) == "conciseAsk")) do
      assert :ok = DB.execute(db, "ALTER TABLE decision_requests DROP COLUMN conciseAsk")
    end
  end

  defp table?(db, name) do
    {:ok, rows} =
      DB.query(db, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1", [name])

    rows == [[1]]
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
    downgrade_concise_ask!(db)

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
    downgrade_concise_ask!(db)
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

  defp table_columns(db, name) do
    {:ok, rows} = DB.query(db, "PRAGMA table_info(#{name})")
    Enum.map(rows, fn [_cid, column | _] -> column end)
  end
end
