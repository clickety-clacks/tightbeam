defmodule Tightbeam.WakeTriggerStorageTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, NoticeTransition, Schema, Wakes, WakeStore}
  alias Tightbeam.DB.Txn

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    %{db: db}
  end

  @activity_index """
  CREATE INDEX wakes_holder_activity
    ON wakes(sessionKey, assignmentId,
             MAX(createdAt, COALESCE(firedAt,0), COALESCE(canceledAt,0)) DESC)
    WHERE state IN ('fired','canceled') AND consumer='prompt' AND digest=0
  """

  test "boot retires installed holder activity index and does not rebuild it", %{db: db} do
    assert {:ok, [[stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    assert :ok = DB.execute(db, @activity_index)
    assert :ok = Schema.ensure_all(db)

    assert {:ok, []} =
             DB.query(db, "SELECT sql FROM sqlite_schema WHERE name='wakes_holder_activity'")

    assert :ok = Schema.ensure_all(db)

    assert {:ok, []} =
             DB.query(db, "SELECT sql FROM sqlite_schema WHERE name='wakes_holder_activity'")

    assert {:ok, [[^stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    assert :ok = DB.execute(db, "CREATE INDEX wakes_holder_activity ON wakes(sessionKey)")
    assert {:error, %Schema.ShapeError{}} = Schema.retire_wake_holder_activity_v1(db)

    assert {:ok, [[_]]} =
             DB.query(db, "SELECT sql FROM sqlite_schema WHERE name='wakes_holder_activity'")
  end

  test "interrupted index retirement rolls back and can be retried", %{db: db} do
    assert :ok =
             DB.execute(db, """
             DELETE FROM supervision_liveness_migrations WHERE migrationId='wake-holder-activity-retired/v1';
             #{@activity_index};
             CREATE TRIGGER interrupt_activity_retirement BEFORE INSERT ON supervision_liveness_migrations
             WHEN NEW.migrationId='wake-holder-activity-retired/v1'
             BEGIN SELECT RAISE(ABORT,'fixture interrupted'); END;
             """)

    assert {:error, _} = Schema.retire_wake_holder_activity_v1(db)

    assert {:ok, [[_]]} =
             DB.query(db, "SELECT sql FROM sqlite_schema WHERE name='wakes_holder_activity'")

    assert :ok = DB.execute(db, "DROP TRIGGER interrupt_activity_retirement")
    assert :ok = Schema.retire_wake_holder_activity_v1(db)
    assert :ok = Schema.retire_wake_holder_activity_v1(db)

    assert {:ok, []} =
             DB.query(db, "SELECT sql FROM sqlite_schema WHERE name='wakes_holder_activity'")
  end

  test "a partial trigger install rolls back, then boot installs it idempotently", %{db: db} do
    wake =
      Wakes.schedule(db, %{
        session_key: "storage-recipient",
        origin: "user:sender",
        prompt: "Inline trigger fixture",
        due_at: 1,
        condition_kind: "fixture-ready",
        condition_scope: "fixture"
      })

    assert {:ok, [[stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    assert {:ok, [inline]} = DB.query(db, "SELECT * FROM wakes WHERE wakeId=?1", [wake.wake_id])
    assert {:ok, installed} = storage_objects(db)

    assert Enum.map(installed, fn [type, name, _ddl] -> [type, name] end) == [
             ["table", "wake_triggers"],
             ["index", "wake_triggers_condition"],
             ["index", "wake_triggers_due"]
           ]

    assert :ok =
             DB.execute(db, """
             DROP TABLE wake_triggers;
             CREATE TABLE wake_triggers_condition (collision INTEGER);
             """)

    assert {:error, %MatchError{term: {:error, reason}}} = Schema.install_wake_triggers_v1(db)
    assert reason =~ "wake_triggers_condition"
    assert {:ok, [["table", "wake_triggers_condition", _ddl]]} = storage_objects(db)
    assert {:ok, [[^stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    assert {:ok, [^inline]} = DB.query(db, "SELECT * FROM wakes WHERE wakeId=?1", [wake.wake_id])

    assert :ok = DB.execute(db, "DROP TABLE wake_triggers_condition")

    for _ <- 1..2 do
      assert :ok = Schema.ensure_all(db)
      assert {:ok, ^installed} = storage_objects(db)
      assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wake_triggers")
      assert {:ok, [[^stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")

      assert {:ok, [^inline]} =
               DB.query(db, "SELECT * FROM wakes WHERE wakeId=?1", [wake.wake_id])

      assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
    end
  end

  test "an incompatible installed trigger table leaves no new indexes", %{db: db} do
    assert :ok =
             DB.execute(db, """
             DROP TABLE wake_triggers;
             CREATE TABLE wake_triggers (
               wakeId TEXT, dueAt INTEGER, conditionKind TEXT,
               conditionScope TEXT, conditionAfterId INTEGER
             );
             """)

    assert {:ok, [["table", "wake_triggers", _ddl]] = before} = storage_objects(db)

    assert {:error, %Schema.ShapeError{message: message}} = Schema.install_wake_triggers_v1(db)
    assert message == "incompatible_wake_storage: unexpected definition of wake_triggers"
    assert {:ok, ^before} = storage_objects(db)
  end

  test "trigger presence selects all companion fields and preserves inline wakes", %{db: db} do
    attrs = %{
      session_key: "storage-recipient",
      origin: "user:sender",
      prompt: "Wake",
      due_at: 20,
      condition_kind: "inline-fact",
      condition_scope: "inline-scope"
    }

    inline = Wakes.schedule(db, Map.put(attrs, :wake_id, "inline"))
    compact = Wakes.schedule(db, Map.merge(attrs, %{wake_id: "compact", due_at: 30}))

    assert {:ok, [before]} =
             DB.query(db, "SELECT * FROM wakes WHERE wakeId=?1", [compact.wake_id])

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO wake_triggers
                 (wakeId, dueAt, originatingTurnSeq, recognitionAt, recognitionPath,
                  recognitionEvidence, recognitionTransition)
               VALUES (?1, 10, 42, 8, 'after-turn', '{"label":"fixture"}', '{"domain":"turn"}')
               """,
               [compact.wake_id]
             )

    assert %{
             due_at: 10,
             condition_kind: nil,
             condition_scope: nil,
             condition_after_id: nil,
             originating_turn_seq: 42,
             recognition_at: 8,
             recognition_path: "after-turn",
             recognition_evidence: %{"label" => "fixture"},
             recognition_transition: %{"domain" => "turn"}
           } = Wakes.get(db, compact.wake_id)

    assert %{due_at: 20, condition_kind: "inline-fact", condition_scope: "inline-scope"} =
             Wakes.get(db, inline.wake_id)

    assert [{"compact", 10}, {"inline", 20}] =
             Enum.map(Wakes.list_pending(db), &{&1.wake_id, &1.due_at})

    assert {:ok, plan} =
             DB.query(db, "EXPLAIN QUERY PLAN " <> WakeStore.select_sql() <> " WHERE wakeId=?1", [
               compact.wake_id
             ])

    assert Enum.any?(plan, &(List.last(&1) =~ "SEARCH trigger_row USING INDEX"))

    assert {:ok, [^before]} =
             DB.query(db, "SELECT * FROM wakes WHERE wakeId=?1", [compact.wake_id])
  end

  test "mixed condition candidates preserve cursor, filing order and fallback limit", %{db: db} do
    :ok =
      DB.execute(db, """
      INSERT INTO condition_facts(id,ts,kind,scope,origin)
        VALUES (1,0,'ready','fixture','user:sender'),(2,0,'ready','fixture','user:sender');
      INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt,conditionKind,conditionAfterId)
        VALUES ('compact','fixture','user:sender','notice',253402300799000,0,NULL,NULL),
               ('inline','fixture','user:sender','notice',1,0,'ready',0),
               ('overridden','fixture','user:sender','notice',1,0,'ready',0);
      INSERT INTO wake_triggers(wakeId,dueAt,conditionKind,conditionAfterId)
        VALUES ('compact',1,'ready',1),('overridden',1,NULL,NULL);
      """)

    assert {:ok,
            [
              ["C", "inline", 1, "fixture", _],
              ["C", "compact", 2, "fixture", _],
              ["C", "inline", 2, "fixture", _]
            ]} = DB.query(db, WakeStore.fact_matches_sql("f.id>?1 AND f.id<=?2"), [0, 2])

    assert {:ok, [["compact"], ["inline"]]} =
             DB.query(db, WakeStore.fact_matches_sql("f.id=?1", :mixed, :wake_ids), [2])

    assert {:ok, [["F", "compact", nil, nil, _], ["F", "inline", nil, nil, _]]} =
             DB.query(db, WakeStore.fallback_candidates_sql(), [1, 2])

    assert {:ok, [["F", "compact", nil, nil, _]]} =
             DB.query(db, WakeStore.fallback_candidates_sql(), [1, 1])
  end

  test "a differing CHECK literal refuses the install and rolls back its indexes", %{db: db} do
    assert {:ok, [["table", "wake_triggers", canonical] | _]} = storage_objects(db)
    incompatible = String.replace(canonical, "'dependency'", "'DEPENDENCY'")
    refute incompatible == canonical

    assert :ok = DB.execute(db, "DROP TABLE wake_triggers")
    assert :ok = DB.execute(db, incompatible)
    assert {:error, %Schema.ShapeError{message: message}} = Schema.install_wake_triggers_v1(db)
    assert message == "incompatible_wake_storage: unexpected definition of wake_triggers"
    assert {:ok, [["table", "wake_triggers", ^incompatible]]} = storage_objects(db)

    assert :ok = DB.execute(db, "DROP TABLE wake_triggers")
    assert :ok = Schema.install_wake_triggers_v1(db)
    assert {:ok, [["table", "wake_triggers", ^canonical] | indexes]} = storage_objects(db)
    assert length(indexes) == 2
    assert :ok = Schema.install_wake_triggers_v1(db)
    assert {:ok, [["table", "wake_triggers", ^canonical] | ^indexes]} = storage_objects(db)
  end

  test "ready destinations and sources respect effective deadlines and condition gates", %{db: db} do
    :ok =
      DB.execute(db, """
      INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt)
        VALUES ('inline','second','user:sender','notice',2,0),
               ('compact','first','user:sender','notice',253402300799000,0),
               ('same-target','first','user:sender','notice',2,0),
               ('gated','third','user:sender','notice',253402300799000,0),
               ('future','fourth','user:sender','notice',1,0);
      INSERT INTO wake_triggers(wakeId,dueAt,conditionKind)
        VALUES ('compact',1,NULL),('gated',1,'waiting'),('future',3,NULL);
      """)

    assert {:ok, [["first", nil, 1, nil, nil, nil], ["second", nil, 1, nil, nil, nil]]} =
             DB.query(db, Wakes.due_prompt_recipients_sql(), [2])

    assert {:ok, ["inline", "compact", "same-target"]} =
             DB.transaction(db, &WakeStore.ready_source_ids_in_txn(&1, 2, nil))

    assert {:ok, ["compact", "same-target"]} =
             DB.transaction(db, &WakeStore.ready_source_ids_in_txn(&1, 2, "first"))
  end

  test "existing compact triggers keep their layout across guarded edits and restore inline",
       %{db: db} do
    :ok =
      DB.execute(db, """
      INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt)
        VALUES ('compact','fixture','user:sender','notice',253402300799000,0);
      INSERT INTO wake_triggers(wakeId,dueAt,conditionKind,conditionAfterId)
        VALUES ('compact',10,'ready',2);
      """)

    assert {:ok, 1} =
             DB.transaction(db, fn txn ->
               NoticeTransition.apply_in_txn(txn, :reschedule_source, [
                 "compact",
                 "fixture",
                 "Revised",
                 20
               ])

               Txn.changes(txn)
             end)

    assert {:ok, 1} =
             DB.transaction(db, fn txn ->
               NoticeTransition.apply_in_txn(txn, {:recognize_condition, :staged}, [
                 "compact",
                 12,
                 "condition",
                 ~s({"fact":3})
               ])

               Txn.changes(txn)
             end)

    assert {:ok, [[253_402_300_799_000, nil]]} =
             DB.query(db, "SELECT dueAt,recognitionEvidence FROM wakes WHERE wakeId='compact'")

    assert %{due_at: 20, fired_at: 12, recognition_evidence: %{"fact" => 3}} =
             Wakes.get(db, "compact")

    assert {:ok, 0} =
             DB.transaction(db, fn txn ->
               NoticeTransition.apply_in_txn(txn, {:recognize_condition, :staged}, [
                 "compact",
                 13,
                 "condition",
                 ~s({"fact":4})
               ])

               Txn.changes(txn)
             end)

    assert %{recognition_evidence: %{"fact" => 3}} = Wakes.get(db, "compact")

    assert {:ok, []} =
             DB.transaction(db, fn txn ->
               NoticeTransition.apply_in_txn(txn, :restore_source, ["compact", "restored", 25])
             end)

    assert %{due_at: 25, condition_kind: "ready", condition_after_id: 2} =
             Wakes.get(db, "restored")

    assert {:ok, []} = DB.query(db, "SELECT wakeId FROM wake_triggers WHERE wakeId='restored'")
  end

  test "fused keywords and non-SQLite whitespace refuse the install", %{db: db} do
    assert {:ok, [["table", "wake_triggers", canonical] | _]} = storage_objects(db)
    assert :ok = DB.execute(db, "DROP TABLE wake_triggers")

    for type <- ["INTEGERNOT", "INTEGER\u00A0NOT"] do
      incompatible = String.replace(canonical, "dueAt INTEGER NOT NULL", "dueAt #{type} NULL")
      refute incompatible == canonical

      assert :ok = DB.execute(db, incompatible)

      assert {:ok, [[^type, 0]]} =
               DB.query(db, """
               SELECT type, "notnull" FROM pragma_table_info('wake_triggers') WHERE name='dueAt'
               """)

      assert {:error, %Schema.ShapeError{message: message}} = Schema.install_wake_triggers_v1(db)
      assert message == "incompatible_wake_storage: unexpected definition of wake_triggers"
      assert {:ok, [["table", "wake_triggers", ^incompatible]]} = storage_objects(db)
      assert :ok = DB.execute(db, "DROP TABLE wake_triggers")
    end

    assert :ok = Schema.install_wake_triggers_v1(db)
    assert {:ok, [["table", "wake_triggers", ^canonical] | indexes]} = storage_objects(db)
    assert length(indexes) == 2
  end

  defp storage_objects(db) do
    DB.query(db, """
    SELECT type, name, sql FROM sqlite_schema
    WHERE name IN ('wake_triggers', 'wake_triggers_due', 'wake_triggers_condition')
    ORDER BY name
    """)
  end
end
