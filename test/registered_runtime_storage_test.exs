defmodule Tightbeam.RegisteredRuntimeStorageTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Schema}

  @objects """
  SELECT type, name, tbl_name, sql FROM sqlite_schema
  WHERE tbl_name IN ('command_executions', 'harness_processes', 'harness_park_fences',
                     'harness_park_fence_owners')
  ORDER BY type, name
  """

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
