defmodule Tightbeam.EffortCheckin do
  @moduledoc """
  The historical effort check-in generation table.

  The table remains so databases that hold its rows keep their schema, but
  current code does not arm, inspect, expire, or otherwise act on its rows.
  """

  alias Tightbeam.DB

  @ddl """
  CREATE TABLE IF NOT EXISTS effort_checkin_generations (
    assignmentId TEXT NOT NULL REFERENCES assignments(id),
    generation INTEGER NOT NULL,
    state TEXT NOT NULL CHECK (state IN ('armed','probed','canceled')),
    baseHorizonMs INTEGER NOT NULL,
    multiplier INTEGER NOT NULL CHECK (multiplier IN (1,2,4)),
    armedAt INTEGER NOT NULL,
    terminalSeqWatermark INTEGER NOT NULL,
    holderKey TEXT NOT NULL,
    host TEXT NOT NULL,
    root TEXT NOT NULL,
    baseline TEXT NOT NULL,
    wakeId TEXT NOT NULL,
    evidence TEXT,
    agentProdded INTEGER NOT NULL DEFAULT 0,
    artifactWatermark INTEGER NOT NULL DEFAULT 0,
    attestWatermark INTEGER NOT NULL DEFAULT 0,
    workItemWatermark INTEGER NOT NULL DEFAULT 0,
    reliefStartedAt INTEGER,
    reliefExcludedMs INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (assignmentId, generation)
  );
  CREATE INDEX IF NOT EXISTS effort_checkin_wake
    ON effort_checkin_generations (wakeId, state);
  """

  @spec ensure_schema(DB.server()) :: :ok | {:error, term()}
  def ensure_schema(db \\ DB) do
    # Keep historical rows intact for upgrade compatibility.
    DB.execute(db, @ddl)
  end
end
