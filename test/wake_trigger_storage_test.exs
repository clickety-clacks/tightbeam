defmodule Tightbeam.WakeTriggerStorageTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Schema, Wakes}

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = Schema.ensure_all(db)
    %{db: db}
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
