defmodule Tightbeam.SessionStore do
  @moduledoc false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @current_ddl """
  CREATE TABLE IF NOT EXISTS sessions (
    sessionKey    TEXT PRIMARY KEY,
    displayName   TEXT NOT NULL,
    kind          TEXT NOT NULL DEFAULT 'custom' CHECK (kind IN ('main','dm','custom')),
    orderIndex    INTEGER NOT NULL DEFAULT 0,
    isBuiltIn     INTEGER NOT NULL DEFAULT 0,
    adopted       INTEGER NOT NULL DEFAULT 0,
    ownerUserId   TEXT NOT NULL,
    origin        TEXT NOT NULL,
    spawnedBy     TEXT,
    handle        TEXT UNIQUE,
    archetype     TEXT NOT NULL,
    overrides     TEXT,
    identityName  TEXT,
    identityRevision TEXT,
    identityRenderContract TEXT,
    identityGuidanceDigest TEXT,
    cliToken      TEXT,
    harness       TEXT NOT NULL CHECK (typeof(harness) = 'text' AND trim(harness, char(9,10,11,12,13,32)) <> ''),
    provider      TEXT NOT NULL CHECK (typeof(provider) = 'text' AND trim(provider, char(9,10,11,12,13,32)) <> ''),
    model         TEXT NOT NULL,
    thinkingLevel TEXT,
    modelContext  TEXT,
    host          TEXT NOT NULL DEFAULT 'local',
    clearedThroughSeq INTEGER NOT NULL DEFAULT 0,
    state         TEXT NOT NULL DEFAULT 'active' CHECK (state IN ('active','retired')),
    mechanicalStatus TEXT NOT NULL DEFAULT 'idle'
                     CHECK (mechanicalStatus IN ('idle','running')),
    createdAt     INTEGER NOT NULL,
    updatedAt     INTEGER NOT NULL,
    runningModelId    TEXT,
    runningModelLabel TEXT,
    runningModelHarness TEXT
  );
  CREATE INDEX IF NOT EXISTS sessions_owner ON sessions (ownerUserId, state);
  """

  def current_ddl, do: @current_ddl

  @r1_ddl """
  CREATE TABLE IF NOT EXISTS sessions (
    sessionKey    TEXT PRIMARY KEY,
    displayName   TEXT NOT NULL,
    kind          TEXT NOT NULL DEFAULT 'custom' CHECK (kind IN ('main','dm','custom')),
    orderIndex    INTEGER NOT NULL DEFAULT 0,
    isBuiltIn     INTEGER NOT NULL DEFAULT 0,
    adopted       INTEGER NOT NULL DEFAULT 0,
    ownerUserId   TEXT NOT NULL,
    origin        TEXT NOT NULL,
    spawnedBy     TEXT,
    handle        TEXT UNIQUE,
    archetype     TEXT NOT NULL,
    overrides     TEXT,
    identityName  TEXT,
    identityRevision TEXT,
    identityRenderContract TEXT,
    identityGuidanceDigest TEXT,
    cliToken      TEXT,
    harness       TEXT NOT NULL CHECK (typeof(harness) = 'text' AND trim(harness, char(9,10,11,12,13,32)) <> ''),
    provider      TEXT NOT NULL CHECK (typeof(provider) = 'text' AND trim(provider, char(9,10,11,12,13,32)) <> ''),
    model         TEXT NOT NULL,
    thinkingLevel TEXT,
    modelContext  TEXT,
    host          TEXT NOT NULL DEFAULT 'local',
    clearedThroughSeq INTEGER NOT NULL DEFAULT 0,
    state         TEXT NOT NULL DEFAULT 'active' CHECK (state IN ('active','retired')),
    createdAt     INTEGER NOT NULL,
    updatedAt     INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS sessions_owner ON sessions (ownerUserId, state);
  """

  def r1_ddl, do: @r1_ddl

  @running_model_columns ~w(runningModelId runningModelLabel runningModelHarness)

  # The published running model is additive and nullable, so a database opened
  # from any predecessor gains the columns here without a new schema stamp, as
  # messages.submitter did. Nothing is backfilled: null means "not reported".
  @doc false
  def ensure_running_model_columns(db) do
    {:ok, columns} = DB.query(db, "PRAGMA table_info(sessions)")
    present = MapSet.new(columns, &Enum.at(&1, 1))

    Enum.each(@running_model_columns, fn column ->
      unless MapSet.member?(present, column),
        do: :ok = DB.execute(db, "ALTER TABLE sessions ADD COLUMN #{column} TEXT")
    end)

    :ok
  end

  def ensure_cli_token_index(db) do
    DB.query(db, "CREATE UNIQUE INDEX IF NOT EXISTS sessions_cli_token ON sessions(cliToken)")
  end

  def insert_in_txn(txn, params) do
    Txn.q(
      txn,
      """
      INSERT INTO sessions (sessionKey, displayName, kind, orderIndex, isBuiltIn, adopted,
        ownerUserId, origin, spawnedBy, handle, archetype, overrides, identityName,
        identityRevision, cliToken,
        harness, provider, model, thinkingLevel, modelContext, host, state, createdAt, updatedAt)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14,
        ?15, ?16, ?17, ?18, ?19, ?20, ?21, 'active', ?22, ?22)
      """,
      params
    )
  end

  def swap_model_in_txn(txn, params) do
    Txn.q(
      txn,
      """
      UPDATE sessions SET model=?4, thinkingLevel=?7, modelContext=?8, harness=?5,
        provider=?6, clearedThroughSeq=?11,
        #{running_model_kept_while("harness = ?5")}
      WHERE sessionKey=?1 AND model IS ?2 AND thinkingLevel IS ?9
        AND modelContext IS ?10 AND harness=?3
      """,
      params
    )
  end

  def retire_in_txn(txn, session_key) do
    Txn.q(
      txn,
      """
      UPDATE sessions
      SET state = 'retired',
          mechanicalStatus = CASE WHEN EXISTS (
            SELECT 1 FROM turns
            WHERE turns.sessionKey = sessions.sessionKey
              AND turns.status IN ('queued','running')
          ) THEN 'running' ELSE 'idle' END,
          runningModelId = NULL, runningModelLabel = NULL, runningModelHarness = NULL
      WHERE sessionKey = ?1 AND state = 'active'
      """,
      [session_key]
    )
  end

  def retire_ephemeral_in_txn(txn, session_key, occurred_at) do
    Txn.q(
      txn,
      """
      UPDATE sessions SET state='retired', mechanicalStatus='idle', updatedAt=MAX(updatedAt+1,?2),
        runningModelId=NULL, runningModelLabel=NULL, runningModelHarness=NULL
      WHERE sessionKey=?1 AND state='active'
      """,
      [session_key, occurred_at]
    )
  end

  def repoint_archetype_in_txn(txn, session_key, archetype) do
    Txn.q(
      txn,
      """
      UPDATE sessions
      SET archetype = ?2, overrides = NULL, identityName = ?2,
          identityRevision = NULL, identityRenderContract = NULL,
          identityGuidanceDigest = NULL
      WHERE sessionKey = ?1
      """,
      [session_key, archetype]
    )
  end

  def clear_running_model_in_txn(txn, session_key) do
    Txn.q(
      txn,
      """
      UPDATE sessions
      SET runningModelId=NULL, runningModelLabel=NULL, runningModelHarness=NULL
      WHERE sessionKey=?1
      """,
      [session_key]
    )
  end

  def set_running_model_in_txn(txn, session_key, id, label, harness) do
    Txn.q(
      txn,
      """
      UPDATE sessions
      SET runningModelId=?2, runningModelLabel=?3, runningModelHarness=?4
      WHERE sessionKey=?1
      """,
      [session_key, id, label, harness]
    )
  end

  def update_in_txn(txn, session_key, sets, values) do
    Txn.q(txn, "UPDATE sessions SET #{sets} WHERE sessionKey = ?1", [session_key | values])
  end

  def stamp_in_txn(txn, session_key, next_version) do
    Txn.q(txn, "UPDATE sessions SET updatedAt = ?2 WHERE sessionKey = ?1", [
      session_key,
      next_version
    ])
  end

  # SET-clause fragment for statements that move a session to another harness or
  # host: the reported model survives only when the move leaves that placement as
  # it was (SQLite evaluates the right side against the row before the update), so
  # the new placement and the emptied model commit as one row change.
  def running_model_kept_while(same_placement) do
    Enum.map_join(@running_model_columns, ", ", fn column ->
      "#{column} = CASE WHEN #{same_placement} THEN #{column} ELSE NULL END"
    end)
  end

  def migrate_archetype_in_txn(txn, session_key, archetype) do
    Txn.q(txn, "UPDATE sessions SET archetype=?2 WHERE sessionKey=?1", [session_key, archetype])
  end
end
