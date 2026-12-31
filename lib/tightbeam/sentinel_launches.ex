defmodule Tightbeam.SentinelLaunches do
  @moduledoc """
  The gateway's own record of each sentinel launch it supervises, and the link
  from a sentinel post to the launch that made it.

  `Tightbeam.SentinelSupervisor` opens a launch row immediately before it starts
  a child. The row holds the qualified sentinel, the identity revision, the
  SHA-256 of the exact command bytes and the start time. It also holds the
  digest of a fresh random credential, which reaches only that child through
  its environment as `TIGHTBEAM_SENTINEL_LAUNCH`. The supervisor closes the
  row when the child exits or is stopped. When the database is overloaded that
  close is skipped, and the row stays open until the next launch of the same
  sentinel supersedes it or the next supervisor start on the host closes every
  row left open there.

  `tightbeam sentinel post` forwards the credential when its environment
  carries one. The post is bound to its launch only when the credential matches
  an open launch of the sentinel that declares the event and the caller's
  process name is that sentinel's. Then a `condition_fact_sentinel_launch` row
  is written in the same transaction as the fact. Any other post, including
  every post without a credential, files exactly as before and reads back from
  `origin/2` as `:name_only`. A process name the caller selected is never
  evidence of origin.

  `seq` orders launches as the gateway opened them. Opening a launch closes the
  previous open launch of the same sentinel in the same transaction, so a
  higher `seq` is always the later supervision, whatever the clocks said.
  """

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @env "TIGHTBEAM_SENTINEL_LAUNCH"

  @ddl """
  CREATE TABLE IF NOT EXISTS sentinel_launches (
    launchId         TEXT PRIMARY KEY,
    seq              INTEGER NOT NULL UNIQUE,
    host             TEXT NOT NULL,
    sentinel         TEXT NOT NULL,
    revision         TEXT,
    commandSha256    TEXT NOT NULL,
    credentialSha256 TEXT NOT NULL UNIQUE,
    startedAt        INTEGER NOT NULL,
    endedAt          INTEGER,
    endReason        TEXT
  );
  CREATE INDEX IF NOT EXISTS sentinel_launches_open
    ON sentinel_launches (host, sentinel) WHERE endedAt IS NULL;
  CREATE TABLE IF NOT EXISTS condition_fact_sentinel_launch (
    factId   INTEGER PRIMARY KEY REFERENCES condition_facts(id) ON DELETE CASCADE,
    launchId TEXT NOT NULL REFERENCES sentinel_launches(launchId)
  );
  CREATE INDEX IF NOT EXISTS condition_fact_sentinel_launch_by_launch
    ON condition_fact_sentinel_launch (launchId, factId);
  """

  @doc "The environment variable that carries a launch credential to its child."
  @spec env_name() :: String.t()
  def env_name, do: @env

  @doc """
  Create the launch and binding tables, the typed observation index and their
  indexes in one transaction.
  """
  @spec ensure_schema(DB.server()) :: :ok | {:error, term()}
  def ensure_schema(db) do
    case DB.transaction(db, fn txn ->
           :ok = Txn.exec(txn, @ddl)
           Tightbeam.SentinelEvidence.ensure_schema_in_txn(txn)
         end) do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Open a launch for `sentinel` on `host` and return its id and credential. Any
  launch of the same sentinel still open on the host is closed as superseded.
  """
  @spec open(DB.server(), map()) :: {String.t(), String.t()}
  def open(
        db,
        %{host: host, sentinel: sentinel, command_sha256: sha256, started_at: started_at} = launch
      ) do
    launch_id = "sl_" <> Tightbeam.Id.uuid4()
    credential = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        close_open_in_txn(txn, host, sentinel, "superseded", started_at)

        Txn.q(
          txn,
          """
          INSERT INTO sentinel_launches
            (launchId, seq, host, sentinel, revision, commandSha256, credentialSha256, startedAt)
          SELECT ?1, COALESCE(MAX(seq), 0) + 1, ?2, ?3, ?4, ?5, ?6, ?7 FROM sentinel_launches
          """,
          [launch_id, host, sentinel, launch[:revision], sha256, digest(credential), started_at]
        )

        :ok
      end)

    {launch_id, credential}
  end

  @doc "Close one launch with its reason. Closing a closed launch changes nothing."
  @spec close(DB.server(), String.t(), String.t()) :: :ok
  def close(db, launch_id, reason) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        Txn.q(
          txn,
          """
          UPDATE sentinel_launches SET endedAt = ?2, endReason = ?3
          WHERE launchId = ?1 AND endedAt IS NULL
          """,
          [launch_id, now(), reason]
        )

        :ok
      end)

    :ok
  end

  @doc "Close every launch still open on `host`, as a starting supervisor does."
  @spec close_host(DB.server(), String.t(), String.t()) :: :ok
  def close_host(db, host, reason) do
    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        Txn.q(
          txn,
          """
          UPDATE sentinel_launches SET endedAt = ?2, endReason = ?3
          WHERE host = ?1 AND endedAt IS NULL
          """,
          [host, now(), reason]
        )

        :ok
      end)

    :ok
  end

  @doc """
  The open launch a post's credential proves, or nil when it proves none:
  unknown, closed, another sentinel's, or presented under another process name.
  """
  @spec resolve_in_txn(Txn.t(), term(), term(), String.t()) :: String.t() | nil
  def resolve_in_txn(%Txn{} = txn, credential, {:process, process}, event)
      when is_binary(credential) and credential != "" and is_binary(event) do
    case Txn.q(
           txn,
           """
           SELECT launchId, sentinel FROM sentinel_launches
           WHERE credentialSha256 = ?1 AND endedAt IS NULL
           """,
           [digest(credential)]
         ) do
      [[launch_id, sentinel]] ->
        if process == "sentinel:" <> sentinel and String.starts_with?(event, sentinel <> "/"),
          do: launch_id

      [] ->
        nil
    end
  end

  def resolve_in_txn(%Txn{}, _credential, _principal, _event), do: nil

  @doc "Bind a newly filed fact to the launch `resolve_in_txn/4` proved."
  @spec bind_in_txn(Txn.t(), pos_integer(), String.t()) :: :ok
  def bind_in_txn(%Txn{} = txn, fact_id, launch_id) when is_binary(launch_id) do
    Txn.q(
      txn,
      "INSERT INTO condition_fact_sentinel_launch (factId, launchId) VALUES (?1, ?2)",
      [fact_id, launch_id]
    )

    :ok
  end

  @doc """
  The gateway-owned origin of a fact: the launch that posted it, or
  `:name_only` when no launch was proved.
  """
  @spec origin(Txn.t() | DB.server(), pos_integer()) :: map() | :name_only
  def origin(source, fact_id) when is_integer(fact_id) do
    sql = """
    SELECT l.launchId, l.seq, l.host, l.sentinel, l.revision, l.commandSha256, l.startedAt,
           l.endedAt, l.endReason
    FROM condition_fact_sentinel_launch b
    JOIN sentinel_launches l ON l.launchId = b.launchId
    WHERE b.factId = ?1
    """

    case rows(source, sql, [fact_id]) do
      [row] -> launch(row)
      [] -> :name_only
    end
  end

  @doc "One launch by id, or nil."
  @spec get(Txn.t() | DB.server(), String.t()) :: map() | nil
  def get(source, launch_id) when is_binary(launch_id) do
    sql = """
    SELECT launchId, seq, host, sentinel, revision, commandSha256, startedAt, endedAt, endReason
    FROM sentinel_launches WHERE launchId = ?1
    """

    case rows(source, sql, [launch_id]) do
      [row] -> launch(row)
      [] -> nil
    end
  end

  defp launch([
         launch_id,
         seq,
         host,
         sentinel,
         revision,
         sha256,
         started_at,
         ended_at,
         end_reason
       ]) do
    %{
      launch_id: launch_id,
      seq: seq,
      host: host,
      sentinel: sentinel,
      revision: revision,
      command_sha256: sha256,
      started_at: started_at,
      ended_at: ended_at,
      end_reason: end_reason
    }
  end

  defp close_open_in_txn(txn, host, sentinel, reason, at) do
    Txn.q(
      txn,
      """
      UPDATE sentinel_launches SET endedAt = ?3, endReason = ?4
      WHERE host = ?1 AND sentinel = ?2 AND endedAt IS NULL
      """,
      [host, sentinel, at, reason]
    )
  end

  defp rows(%Txn{} = txn, sql, params), do: Txn.q(txn, sql, params)

  defp rows(db, sql, params) do
    {:ok, rows} = DB.query(db, sql, params)
    rows
  end

  defp digest(credential), do: :crypto.hash(:sha256, credential) |> Base.encode16(case: :lower)

  defp now, do: System.system_time(:millisecond)
end
