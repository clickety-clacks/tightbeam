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

  @v1_columns """
  executionId, idempotencyKey, holderSessionKey, assignmentId, turnIntent, turnSeq, host, cwd,
  commandJson, commandSha256, cause, principal, preparedPath, claimPath, launcherIdentityPath,
  startedPath, stdoutPath, stderrPath, notStartedPath, terminalPath, state, osPid,
  processGroupId, preparedAt, startedAt, finishedAt, exitCode, signal, stdoutBytes,
  stdoutSha256, stderrBytes, stderrSha256, lastError
  """

  test "a v1 command table keeps its rows, order and indexes and admits session-only runs" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    assert :ok = Tightbeam.Schema.CommandExecutionStorage.install_v1(db)

    insert = fn id, key, assignment ->
      DB.query(
        db,
        """
        INSERT INTO command_executions
          (executionId, idempotencyKey, holderSessionKey, assignmentId, turnIntent, host, cwd,
           commandJson, commandSha256, cause, principal, preparedPath, claimPath,
           launcherIdentityPath, startedPath, stdoutPath, stderrPath, notStartedPath,
           terminalPath, state, preparedAt)
        VALUES (?1, ?2, 'holder', ?3, 'intent', 'host', '/', '["true"]', 'sha', 'cause',
                'principal', 'p', 'c', 'l', 's', 'o', 'e', 'n', 't', 'finished', 1)
        """,
        [id, key, assignment]
      )
    end

    assert {:error, _} = insert.("v1-null", "k0", nil)
    assert {:ok, _} = insert.("b", "k1", "asg_1")
    assert {:ok, _} = insert.("a", "k2", "asg_2")
    assert {:ok, before} = DB.query(db, "SELECT rowid, * FROM command_executions ORDER BY rowid")

    assert :ok = Schema.ensure_command_execution_storage(db)

    # Every v1 column, in v1 order, so the comparison ignores only the new ones.
    assert {:ok, after_rows} =
             DB.query(db, "SELECT rowid, #{@v1_columns} FROM command_executions ORDER BY rowid")

    assert after_rows == before
    assert {:ok, _} = insert.("session-only", "k3", nil)

    # The existing constructor accepts a run that belongs to its session alone
    # and still replays the identical intent.
    root =
      Path.join(System.tmp_dir!(), "command-storage-v2-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(root) end)

    intent = %{
      idempotency_key: "session-only-intent",
      holder_session_key: "holder",
      assignment_id: nil,
      turn_intent: "intent",
      host: "host",
      cwd: "/",
      command: ["/bin/true"],
      cause: "cause",
      principal: "principal",
      receipt_root: root
    }

    prepared = Tightbeam.CommandExecutions.prepare(db, intent)
    assert prepared.assignment_id == nil
    assert Tightbeam.CommandExecutions.prepare(db, intent).execution_id == prepared.execution_id

    assert {:ok, [["command_executions_assignment"], ["command_executions_holder"]]} =
             DB.query(
               db,
               "SELECT name FROM sqlite_schema WHERE type='index' AND tbl_name='command_executions' AND name NOT LIKE 'sqlite_%' ORDER BY name"
             )

    assert {:ok, version} = DB.query(db, "PRAGMA schema_version")
    assert :ok = Schema.ensure_command_execution_storage(db)
    assert {:ok, ^version} = DB.query(db, "PRAGMA schema_version")
  end
end
