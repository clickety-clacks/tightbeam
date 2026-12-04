defmodule Tightbeam.WakeMessageStorageTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, GuardRuntimeFixture, Schema, Wakes}

  @tag :tmp_dir
  test "a failed wake message install rolls back and can retry without touching inline wakes",
       %{tmp_dir: tmp_dir} do
    prepared = GuardRuntimeFixture.prepare!(tmp_dir, "schema_shape_runtime.exs")

    db =
      start_supervised!(
        {DB,
         name: :wake_message_storage_test_db,
         path: Path.join(prepared.base, "state.db"),
         guard_inputs: [],
         payload_root: prepared.payload}
      )

    assert :ok = Schema.ensure_all(db)
    assert {:ok, [[stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    wake =
      Wakes.schedule(db, %{
        session_key: "storage-recipient",
        origin: "user:sender",
        prompt: "Inline payload",
        due_at: 0
      })

    persisted = Wakes.get(db, wake.wake_id)

    assert :ok =
             DB.execute(db, """
             DROP TABLE wake_message_links;
             DROP TABLE wake_messages;
             CREATE VIEW wake_message_links AS SELECT 1 AS messageId;
             """)

    failure = assert_raise MatchError, fn -> Schema.ensure_all(db) end
    assert {:error, %MatchError{term: {:error, message}}} = failure.term
    assert message =~ "views may not be indexed"
    assert {:ok, [["view", "wake_message_links"]]} = storage_objects(db)
    assert Wakes.get(db, wake.wake_id) == persisted
    assert {:ok, [[^stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")

    assert :ok = DB.execute(db, "DROP VIEW wake_message_links")

    for _ <- 1..2 do
      assert :ok = Schema.ensure_all(db)

      assert {:ok,
              [
                ["table", "wake_message_links"],
                ["index", "wake_message_links_message"],
                ["table", "wake_messages"]
              ]} = storage_objects(db)

      assert {:ok, [[0, 0]]} =
               DB.query(db, """
               SELECT (SELECT count(*) FROM wake_messages),
                      (SELECT count(*) FROM wake_message_links)
               """)

      assert Wakes.get(db, wake.wake_id) == persisted
      assert {:ok, [[^stamp]]} = DB.query(db, "SELECT shape FROM schema_stamp")
      assert {:ok, []} = DB.query(db, "PRAGMA foreign_key_check")
    end
  end

  defp storage_objects(db) do
    DB.query(db, """
    SELECT type, name FROM sqlite_schema
    WHERE name IN ('wake_messages', 'wake_message_links', 'wake_message_links_message')
    ORDER BY name
    """)
  end
end
