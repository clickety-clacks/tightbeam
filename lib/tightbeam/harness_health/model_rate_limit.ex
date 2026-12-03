defmodule Tightbeam.HarnessHealth.ModelRateLimit do
  @moduledoc """
  Rate limits that belong to one model, not to the whole harness.

  A provider can refuse one model with a request-rate 429 while every other
  model on the same account keeps answering. Harness health keys its incidents
  and its adapter park fence on harness and host, so feeding such a limit into
  it would stop the working models too. A model-scoped limit is recorded here
  instead, against harness, host and model, and never counts toward a harness
  incident.

  Plan and usage limits ("You've hit your weekly limit", usage limits, quota)
  stay account-wide and keep the harness path. So does a limit on a turn with
  no known model. Several distinct model limits do not imply an account limit.

  A held record is released by the next normal turn on the same harness, host
  and model. The record adds no admission gate: the failed
  turn, its automatic retry and the opener's failed-turn notice are unchanged.
  """

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @ddl """
  CREATE TABLE IF NOT EXISTS harness_model_rate_limits (
    id            TEXT PRIMARY KEY,
    harness       TEXT NOT NULL CHECK(length(trim(harness)) > 0),
    host          TEXT NOT NULL CHECK(length(trim(host)) > 0),
    model         TEXT NOT NULL CHECK(length(trim(model)) > 0),
    sessionKey    TEXT NOT NULL,
    assignmentId  TEXT,
    turnSeq       INTEGER NOT NULL UNIQUE,
    observedAt    INTEGER NOT NULL,
    cause         TEXT NOT NULL,
    principal     TEXT NOT NULL,
    releasedAt    INTEGER,
    releaseCause  TEXT CHECK(releaseCause IN ('normal-turn','escalated')),
    releaseTurnSeq INTEGER,
    CHECK((releasedAt IS NULL AND releaseCause IS NULL) OR
          (releasedAt IS NOT NULL AND releaseCause IS NOT NULL))
  );
  CREATE INDEX IF NOT EXISTS harness_model_rate_limits_held
    ON harness_model_rate_limits(harness,host,model,releasedAt);
  """

  @doc false
  @spec ensure_schema(DB.server()) :: :ok | {:error, term()}
  def ensure_schema(db \\ DB), do: DB.execute(db, @ddl)

  def ensure_account_schema(db) do
    DB.execute(db, """
    CREATE TABLE IF NOT EXISTS harness_model_rate_limit_accounts (
      limitId TEXT PRIMARY KEY REFERENCES harness_model_rate_limits(id) ON DELETE CASCADE,
      accountId TEXT NOT NULL REFERENCES provider_accounts(id)
    );
    """)
  end

  def account_schema?(db) do
    case DB.query(
           db,
           "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='harness_model_rate_limit_accounts'"
         ) do
      {:ok, [[1]]} -> true
      {:ok, []} -> false
    end
  end

  @doc "Record one model-scoped limit."
  @spec record_in_txn(Txn.t(), map()) :: :ok | :recorded | :duplicate
  def record_in_txn(%Txn{} = txn, input) do
    id = "hmrl_" <> Tightbeam.Id.uuid4()

    case Map.fetch(input, :compaction_attempt_key) do
      {:ok, attempt_key} ->
        Txn.q(
          txn,
          """
          INSERT INTO harness_model_rate_limits
            (id,harness,host,model,modelContext,sessionKey,assignmentId,turnSeq,
             compactionAttemptKey,observedAt,cause,principal)
          VALUES (?1,?2,?3,?4,?5,NULL,NULL,NULL,?6,?7,?8,?9)
          ON CONFLICT(compactionAttemptKey) WHERE compactionAttemptKey IS NOT NULL DO NOTHING
          """,
          [
            id,
            input.harness,
            input.host,
            input.model,
            Map.get(input, :model_context),
            attempt_key,
            input.observed_at,
            input.cause,
            input.principal
          ]
        )

        if Txn.changes(txn) == 1 do
          if account_schema?(txn) do
            Txn.q(
              txn,
              """
              INSERT INTO harness_model_rate_limit_accounts(limitId,accountId)
              SELECT ?1,id FROM provider_accounts WHERE id=?2 AND harness=?3 AND host=?4
              """,
              [id, Map.get(input, :account_id), input.harness, input.host]
            )
          end

          Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
          :recorded
        else
          :duplicate
        end

      :error ->
        Txn.q(
          txn,
          """
          INSERT INTO harness_model_rate_limits
            (id,harness,host,model,sessionKey,assignmentId,turnSeq,compactionAttemptKey,
             observedAt,cause,principal)
          VALUES (?1,?2,?3,?4,?5,?6,?7,NULL,?8,?9,?10)
          ON CONFLICT(turnSeq) WHERE turnSeq IS NOT NULL DO NOTHING
          """,
          [
            id,
            input.harness,
            input.host,
            input.model,
            input.session_key,
            input.assignment_id,
            input.turn_seq,
            input.observed_at,
            input.cause,
            input.principal
          ]
        )

        if Txn.changes(txn) == 1 do
          if account_schema?(txn) do
            Txn.q(
              txn,
              """
              INSERT INTO harness_model_rate_limit_accounts(limitId,accountId)
              SELECT ?1,accountId FROM turns WHERE seq=?2 AND accountId IS NOT NULL
              """,
              [id, input.turn_seq]
            )
          end

          Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
        end

        :ok
    end
  end

  @doc "Record a positively model-named compactor limit with its attempt identity."
  def record_compactor_attempt(db \\ DB, input) do
    {:ok, status} =
      DB.transaction(db, fn txn ->
        record_in_txn(txn, input)
      end)

    %{status: Atom.to_string(status), attempt_key: input.compaction_attempt_key}
  end

  @doc "Release every held record for the model a normal turn just answered on."
  @spec release_in_txn(Txn.t(), String.t(), String.t(), integer()) :: non_neg_integer()
  def release_in_txn(%Txn{} = txn, harness, host, turn_seq) do
    if account_schema?(txn) do
      release_scoped_in_txn(txn, harness, host, turn_seq)
    else
      release_legacy_in_txn(txn, harness, host, turn_seq)
    end
  end

  defp release_legacy_in_txn(txn, harness, host, turn_seq) do
    case Txn.q(
           txn,
           """
           SELECT COALESCE(t.model,s.model) FROM turns t
           JOIN sessions s ON s.sessionKey=t.sessionKey WHERE t.seq=?1
           """,
           [turn_seq]
         ) do
      [[model]] when is_binary(model) ->
        Txn.q(
          txn,
          """
          UPDATE harness_model_rate_limits
          SET releasedAt=?4,releaseCause='normal-turn',releaseTurnSeq=?5
          WHERE harness=?1 AND host=?2 AND model=?3 AND releasedAt IS NULL
          """,
          [harness, host, model, System.system_time(:millisecond), turn_seq]
        )

        released = Txn.changes(txn)
        if released > 0, do: Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
        released

      _ ->
        0
    end
  end

  defp release_scoped_in_txn(txn, harness, host, turn_seq) do
    case Txn.q(
           txn,
           """
           SELECT COALESCE(t.model,s.model),t.accountId,t.startedAt FROM turns t
           JOIN sessions s ON s.sessionKey=t.sessionKey WHERE t.seq=?1
           """,
           [turn_seq]
         ) do
      [[model, account_id, started_at]] when is_binary(model) ->
        Txn.q(
          txn,
          """
          UPDATE harness_model_rate_limits AS held
          SET releasedAt=?4,releaseCause='normal-turn',releaseTurnSeq=?5
          WHERE harness=?1 AND host=?2 AND model=?3 AND releasedAt IS NULL
            AND NOT EXISTS (
              SELECT 1 FROM harness_model_rate_limit_accounts scope WHERE scope.limitId=held.id
                AND (scope.accountId IS NOT ?6 OR ?7 IS NULL OR ?7<=held.observedAt)
            )
          """,
          [
            harness,
            host,
            model,
            System.system_time(:millisecond),
            turn_seq,
            account_id,
            started_at
          ]
        )

        released = Txn.changes(txn)
        if released > 0, do: Tightbeam.CoordinatorHoldDecisions.changed_in_txn(txn)
        released

      _ ->
        0
    end
  end

  def account_held?(db, harness, host, model, account_id) when is_binary(account_id) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT 1 FROM harness_model_rate_limits held
        JOIN harness_model_rate_limit_accounts scope ON scope.limitId=held.id
        WHERE held.harness=?1 AND held.host=?2 AND held.model=?3
          AND scope.accountId=?4 AND held.releasedAt IS NULL LIMIT 1
        """,
        [harness, host, model, account_id]
      )

    rows != []
  end

  def account_held?(_db, _harness, _host, _model, _account_id), do: false

  @doc "Held (unreleased) model-scoped records on one harness and host."
  @spec held(DB.server(), String.t(), String.t()) :: [map()]
  def held(db \\ DB, harness, host) do
    {:ok, rows} =
      DB.query(
        db,
        select_sql() <>
          " WHERE harness=?1 AND host=?2 AND releasedAt IS NULL ORDER BY observedAt,turnSeq",
        [harness, host]
      )

    Enum.map(rows, &row/1)
  end

  @doc "Every model-scoped record for one turn, held or released."
  @spec for_turn(DB.server(), integer()) :: map() | nil
  def for_turn(db \\ DB, turn_seq) do
    case DB.query(db, select_sql() <> " WHERE turnSeq=?1", [turn_seq]) do
      {:ok, [row]} -> row(row)
      {:ok, []} -> nil
    end
  end

  defp select_sql do
    """
    SELECT id,harness,host,model,sessionKey,assignmentId,turnSeq,observedAt,cause,principal,
           releasedAt,releaseCause,releaseTurnSeq
    FROM harness_model_rate_limits
    """
  end

  defp row([
         id,
         harness,
         host,
         model,
         session_key,
         assignment_id,
         turn_seq,
         observed_at,
         cause,
         principal,
         released_at,
         release_cause,
         release_turn_seq
       ]) do
    %{
      id: id,
      harness: harness,
      host: host,
      model: model,
      session_key: session_key,
      assignment_id: assignment_id,
      turn_seq: turn_seq,
      observed_at: observed_at,
      cause: cause,
      principal: principal,
      released_at: released_at,
      release_cause: release_cause,
      release_turn_seq: release_turn_seq
    }
  end
end
