defmodule Tightbeam.RegisteredRuntimeStorageTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{CommandExecutions, DB, Schema}

  @objects """
  SELECT type, name, tbl_name, sql FROM sqlite_schema
  WHERE tbl_name IN ('command_executions', 'harness_processes', 'harness_park_fences',
                     'harness_park_fence_owners')
  ORDER BY type, name
  """

  test "migration creates runtime storage on an in-memory boot and leaves it intact on the next boot" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    assert {:ok, []} = DB.query(db, @objects)

    assert :ok = Schema.ensure_all(db)
    assert {:ok, [_ | _] = objects} = DB.query(db, @objects)

    names = Enum.map(objects, fn [_type, name, _table, _sql] -> name end)
    assert "harness_processes_adapter_launch_sequence" in names
    assert "harness_park_fence_owners" in names
    assert "command_executions_holder" in names
    assert "command_executions_assignment" in names
    assert CommandExecutions.list(db) == []

    assert :ok = Schema.ensure_all(db)
    assert {:ok, ^objects} = DB.query(db, @objects)
  end

  test "the registered command storage phase fills in a missing index and does no DDL once complete" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    assert :ok = Schema.ensure_command_execution_storage(db)
    assert {:ok, objects} = DB.query(db, @objects)

    assert :ok = DB.execute(db, "DROP INDEX command_executions_assignment")
    assert :ok = Schema.ensure_command_execution_storage(db)
    assert {:ok, ^objects} = DB.query(db, @objects)

    assert {:ok, version} = DB.query(db, "PRAGMA schema_version")
    assert :ok = Schema.ensure_command_execution_storage(db)
    assert {:ok, ^version} = DB.query(db, "PRAGMA schema_version")
  end
end
