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

  # v2: a run may belong to a session alone, so assignmentId becomes
  # nullable, and witnessed runs keep the caller's request and the
  # supervisor's measurement in two JSON columns. SQLite cannot relax NOT NULL
  # in place, so the table is rebuilt once with every row, its rowid and both
  # indexes. Rows without a witness request keep their previous meaning.
  @v2_ddl """
  CREATE TABLE command_executions_v2 (
    executionId          TEXT PRIMARY KEY,
    idempotencyKey       TEXT NOT NULL UNIQUE,
    holderSessionKey     TEXT NOT NULL,
    assignmentId         TEXT,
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
    lastError            TEXT,
    witnessRequest       TEXT CHECK (witnessRequest IS NULL OR json_valid(witnessRequest)),
    witnessMeasurement   TEXT CHECK (witnessMeasurement IS NULL OR json_valid(witnessMeasurement))
  )
  """

  @v1_columns """
  executionId, idempotencyKey, holderSessionKey, assignmentId, turnIntent, turnSeq, host, cwd,
  commandJson, commandSha256, cause, principal, preparedPath, claimPath, launcherIdentityPath,
  startedPath, stdoutPath, stderrPath, notStartedPath, terminalPath, state, osPid,
  processGroupId, preparedAt, startedAt, finishedAt, exitCode, signal, stdoutBytes,
  stdoutSha256, stderrBytes, stderrSha256, lastError
  """

  @doc false
  # The upgrade plan reads the stored shape with the same test install_v2
  # makes. Boot installs v1 storage on a database without the table first.
  def upgrade_shape(txn) do
    case columns(txn) do
      columns when columns == %{} ->
        :absent

      columns ->
        if v2?(columns),
          do: :command_execution_storage_v2,
          else: :command_execution_storage_v1
    end
  end

  defp columns(txn) do
    Txn.q(txn, "SELECT name, \"notnull\" FROM pragma_table_info('command_executions')")
    |> Map.new(fn [name, notnull] -> {name, notnull} end)
  end

  defp v2?(columns),
    do: columns["assignmentId"] == 0 and Map.has_key?(columns, "witnessMeasurement")

  def install_v2(db) do
    case DB.migration_transaction(db, :command_execution_storage_v2, [], [], fn txn ->
           if v2?(columns(txn)) do
             :ok
           else
             :ok = Txn.exec(txn, @v2_ddl)

             :ok =
               Txn.exec(
                 txn,
                 "INSERT INTO command_executions_v2 (rowid, #{@v1_columns}) SELECT rowid, #{@v1_columns} FROM command_executions"
               )

             :ok = Txn.exec(txn, "DROP TABLE command_executions")
             :ok = Txn.exec(txn, "ALTER TABLE command_executions_v2 RENAME TO command_executions")

             :ok =
               Txn.exec(txn, """
               CREATE INDEX command_executions_holder
                 ON command_executions (holderSessionKey, preparedAt DESC);
               CREATE INDEX command_executions_assignment
                 ON command_executions (assignmentId, preparedAt DESC);
               """)
           end
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end
end
