defmodule Tightbeam.ColdHistoryFixture do
  @moduledoc """
  TEST ONLY. Produces the on-disk and in-database state a future archiver
  stage would leave for one retired session, so the reader stage can be
  tested without any archive writer in the product: a provisioned root
  marker and binding, one segment file, catalog and membership rows, and
  placeholder values in the live columns.
  """

  alias Exqlite.Sqlite3
  alias Tightbeam.{ColdHistory, DB}

  @families [
    {"messages", "id", ["content"], "SELECT id, content FROM messages WHERE sessionKey=?1"},
    {"turns", "seq", ["prompt"],
     "SELECT seq, prompt FROM turns WHERE sessionKey=?1 AND status IN ('delivered','canceled','failed')"},
    {"tool_calls", "id", ["rawInput", "rawOutput", "content"], nil},
    {"turn_events", "id", ["content", "toolCall"], nil}
  ]

  @doc "Write a root marker and binding at the configured root (idempotent)."
  def provision!(db) do
    root = ColdHistory.root()

    case DB.query(db, "SELECT markerId FROM cold_history_root WHERE id=0") do
      {:ok, [[id]]} ->
        id

      {:ok, []} ->
        id = "cr_" <> hex(:crypto.strong_rand_bytes(16))
        File.mkdir_p!(Path.join(root, "v1"))

        File.write!(
          Path.join(root, ColdHistory.marker_file()),
          JSON.encode!(%{format: "tbcold-root-v1", markerId: id})
        )

        now = System.system_time(:millisecond)

        {:ok, _} =
          DB.query(db, "INSERT INTO cold_history_root VALUES (0, ?1, ?2, ?3, ?3)", [id, root, now])

        id
    end
  end

  @doc "Archive every eligible payload of `session_key` the way the archiver stage would."
  def archive!(db, session_key) do
    marker = provision!(db)
    segment = "cs_" <> hex(:crypto.strong_rand_bytes(16))
    items = items(db, session_key)
    path = Path.join([ColdHistory.root(), "v1", segment <> ".tbcold"])
    {:ok, conn} = Sqlite3.open(path)

    :ok =
      Sqlite3.execute(conn, """
      CREATE TABLE manifest (k TEXT PRIMARY KEY, v TEXT NOT NULL);
      CREATE TABLE payloads (tbl TEXT NOT NULL, rowKey TEXT NOT NULL, col TEXT NOT NULL,
        sha256 TEXT NOT NULL, rawBytes INTEGER NOT NULL, data BLOB NOT NULL);
      CREATE UNIQUE INDEX payloads_key ON payloads (tbl, rowKey, col);
      BEGIN;
      """)

    {:ok, stmt} = Sqlite3.prepare(conn, "INSERT INTO payloads VALUES (?1,?2,?3,?4,?5,?6)")

    for {t, k, c, v} <- items do
      :ok =
        Sqlite3.bind(stmt, [
          t,
          k,
          c,
          hex(:crypto.hash(:sha256, v)),
          byte_size(v),
          {:blob, :zlib.gzip(v)}
        ])

      :done = Sqlite3.step(conn, stmt)
      :ok = Sqlite3.reset(stmt)
    end

    :ok = Sqlite3.release(conn, stmt)

    for {k, v} <- [
          {"format", "tbcold-v1"},
          {"segmentId", segment},
          {"sessionKey", session_key},
          {"markerId", marker}
        ] do
      {:ok, s} = Sqlite3.prepare(conn, "INSERT INTO manifest VALUES (?1, ?2)")
      :ok = Sqlite3.bind(s, [k, v])
      :done = Sqlite3.step(conn, s)
      :ok = Sqlite3.release(conn, s)
    end

    :ok = Sqlite3.execute(conn, "COMMIT")
    :ok = Sqlite3.close(conn)
    sha = hex(:crypto.hash(:sha256, File.read!(path)))
    now = System.system_time(:millisecond)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO cold_history_segments (segmentId, sessionKey, format, state, itemCount, fileSha256, createdAt, trimmedAt) VALUES (?1, ?2, 'tbcold-v1', 'trimmed', ?3, ?4, ?5, ?5)",
        [segment, session_key, length(items), sha, now]
      )

    # Placeholders in the live columns (the turn-event append-only guard is
    # suspended for this fixture write only).
    {:ok, [[guard]]} =
      DB.query(
        db,
        "SELECT sql FROM sqlite_master WHERE type='trigger' AND name='turn_events_no_update'"
      )

    :ok = DB.execute(db, "DROP TRIGGER turn_events_no_update")

    try do
      for {t, k, c, _v} <- items do
        {:ok, _} =
          DB.query(db, "INSERT INTO cold_history_members VALUES (?1, ?2, ?3, ?4)", [
            t,
            k,
            c,
            segment
          ])

        {_t, key_col, _cols, _} = Enum.find(@families, &(elem(&1, 0) == t))
        key = if t == "turns", do: String.to_integer(k), else: k

        {:ok, _} =
          DB.query(db, "UPDATE #{t} SET #{c}=?2 WHERE #{key_col}=?1", [
            key,
            placeholder(db, segment, t, k, c)
          ])
      end
    after
      :ok = DB.execute(db, guard)
    end

    ColdHistory.drop_cache()
    segment
  end

  defp items(db, session_key) do
    for {table, key_col, cols, sql} <- @families,
        col <- cols,
        [key, value] <- rows(db, table, key_col, col, sql, session_key),
        is_binary(value),
        do: {table, to_string(key), col, value}
  end

  defp rows(db, _table, _key_col, _col, sql, session_key) when is_binary(sql) do
    {:ok, rows} = DB.query(db, sql, [session_key])
    rows
  end

  defp rows(db, table, key_col, col, nil, session_key) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT x.#{key_col}, x.#{col} FROM #{table} x JOIN turns t ON t.seq=x.turnSeq WHERE x.sessionKey=?1 AND t.status IN ('delivered','canceled','failed')",
        [session_key]
      )

    rows
  end

  defp placeholder(db, segment, "turn_events", k, "toolCall") do
    {:ok, [[sk, ts, tc]]} =
      DB.query(db, "SELECT sessionKey, turnSeq, toolCallId FROM turn_events WHERE id=?1", [k])

    ~s({"tbCold":"v1","seg":"#{segment}","id":#{JSON.encode!(tc)},"sessionKey":#{JSON.encode!(sk)},"turnSeq":#{ts}})
  end

  defp placeholder(_db, segment, _t, _k, _c), do: ~s({"tbCold":"v1","seg":"#{segment}"})

  defp hex(b), do: Base.encode16(b, case: :lower)
end
