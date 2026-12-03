defmodule Tightbeam.HarnessHealth.CompactionObservation do
  @moduledoc false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.HarnessHealth.ModelRateLimit

  @ddl """
  CREATE TABLE IF NOT EXISTS harness_compaction_observations (
    attemptKey TEXT PRIMARY KEY,
    harness TEXT NOT NULL,
    host TEXT NOT NULL,
    model TEXT NOT NULL,
    failureClass TEXT NOT NULL,
    observedAt INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS harness_compaction_observations_route
    ON harness_compaction_observations(harness,host,observedAt DESC);
  """

  def ensure_schema(db), do: DB.execute(db, @ddl)

  def record(db, attempt, harness, host, model, failure, observed_at) do
    {:ok, status} =
      DB.transaction(db, fn txn ->
        case Txn.q(
               txn,
               """
               INSERT INTO harness_compaction_observations
                 (attemptKey,harness,host,model,failureClass,observedAt)
               VALUES (?1,?2,?3,?4,?5,?6)
               ON CONFLICT(attemptKey) DO NOTHING
               RETURNING attemptKey
               """,
               [attempt, harness, host, model, failure, observed_at]
             ) do
          [[^attempt]] -> "recorded"
          [] -> "duplicate"
        end
      end)

    %{status: status, attempt_key: attempt, failure_class: failure}
  end

  def recent(db, harness, host, earliest, account_id \\ nil) do
    {joins, filter, args} =
      if ModelRateLimit.account_schema?(db) do
        {
          """
          LEFT JOIN harness_model_rate_limits held ON held.compactionAttemptKey=observation.attemptKey
          LEFT JOIN harness_model_rate_limit_accounts scope ON scope.limitId=held.id
          """,
          "AND (scope.accountId IS NULL OR scope.accountId=?4)",
          [harness, host, earliest, account_id]
        }
      else
        {"", "", [harness, host, earliest]}
      end

    case DB.query(
           db,
           """
           SELECT observation.attemptKey,observation.model,observation.failureClass,observation.observedAt
           FROM harness_compaction_observations observation
           #{joins}
           WHERE observation.harness=?1 AND observation.host=?2 AND observation.observedAt>=?3
           #{filter}
           ORDER BY observation.observedAt DESC,observation.attemptKey DESC LIMIT 1
           """,
           args
         ) do
      {:ok, [[attempt, model, failure, observed_at]]} ->
        %{
          type: "recent_compactor_failure",
          attempt_key: attempt,
          model: model,
          failure_class: failure,
          since: observed_at
        }

      {:ok, []} ->
        nil
    end
  end
end
