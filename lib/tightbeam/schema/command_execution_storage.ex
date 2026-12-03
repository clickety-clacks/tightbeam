defmodule Tightbeam.Schema.CommandExecutionStorage do
  @moduledoc false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @ddl """
  CREATE TABLE IF NOT EXISTS command_executions (
    executionId          TEXT PRIMARY KEY,
    idempotencyKey       TEXT NOT NULL UNIQUE,
    holderSessionKey     TEXT NOT NULL,
    assignmentId         TEXT NOT NULL,
    turnIntent           TEXT NOT NULL,
    turnSeq              INTEGER,
    host                 TEXT NOT NULL,
    cwd                  TEXT NOT NULL,
    commandJson          TEXT NOT NULL,
    commandSha256        TEXT NOT NULL,
    cause                TEXT NOT NULL,
    principal            TEXT NOT NULL,
    preparedPath         TEXT NOT NULL,
    claimPath            TEXT NOT NULL,
    launcherIdentityPath TEXT NOT NULL,
    startedPath          TEXT NOT NULL,
    stdoutPath           TEXT NOT NULL,
    stderrPath           TEXT NOT NULL,
    notStartedPath       TEXT NOT NULL,
    terminalPath         TEXT NOT NULL,
    state                TEXT NOT NULL CHECK (state IN
                         ('prepared','not_started','started','finished','started_unknown')),
    osPid                INTEGER,
    processGroupId       INTEGER,
    preparedAt           INTEGER NOT NULL,
    startedAt            INTEGER,
    finishedAt           INTEGER,
    exitCode             INTEGER,
    signal               INTEGER,
    stdoutBytes          INTEGER,
    stdoutSha256         TEXT,
    stderrBytes          INTEGER,
    stderrSha256         TEXT,
    lastError            TEXT
  );
  CREATE INDEX IF NOT EXISTS command_executions_holder
    ON command_executions (holderSessionKey, preparedAt DESC);
  CREATE INDEX IF NOT EXISTS command_executions_assignment
    ON command_executions (assignmentId, preparedAt DESC);
  """

  def install_v1(db) do
    case DB.transaction(db, fn txn ->
           [[count]] =
             Txn.q(txn, """
             SELECT count(*) FROM sqlite_schema
             WHERE (type='table' AND name='command_executions')
                OR (type='index' AND name IN ('command_executions_holder', 'command_executions_assignment'))
             """)

           if count == 3, do: :ok, else: Txn.exec(txn, @ddl)
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end
end
