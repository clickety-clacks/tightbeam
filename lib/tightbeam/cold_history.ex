defmodule Tightbeam.ColdHistory do
  @moduledoc """
  Cold-history archive, reader stage.

  A later archiver stage may move old payload columns of retired sessions
  (`messages.content`, `turns.prompt`, tool-call and turn-event bodies) into
  immutable segment files under a configurable archive root, keeping every
  row, id and edge in the live database. This module is the read side only:
  it creates the empty catalog, membership and guard schema, and resolves an
  archived column when a row's membership says so. It never moves, trims or
  deletes anything, and with no archive present every read is unchanged.

  ## How a read resolves

  Each hooked SELECT returns, in the same statement as the row, a string
  `"col=segmentId,...#markerId@path"`: the row's archived columns and the
  recorded archive-root binding (`members_sql/2`). The row decoder passes it to
  `resolve/5`:

    * no membership: the stored value is returned unchanged, whatever it
      looks like;
    * membership: the original bytes are read from `<root>/v1/<segment>.tbcold`
      and checked against their SHA-256. The configured root must equal the
      recorded path and carry the recorded marker id. Anything else raises
      `Unavailable`, mapped on the wire to `history_archive_unavailable`.

  ## Archive root

  `root/0` is the `:cold_history_root` setting (`TIGHTBEAM_COLD_HISTORY_ROOT`),
  defaulting to `<base>/cold-history`. It may be another filesystem, such as
  an external drive, that can be absent, read-only, slow or a different disk
  at the same path. Reads go through one supervised reader process
  (`Tightbeam.ColdHistory.Reader`) with a call timeout, a short "degraded"
  fast-fail window after a timeout, and a marker recheck at most once per
  second, so an absent drive gives a clear error and recovers by itself.
  """

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn

  @marker_file "tightbeam-cold-history.json"
  @shape "cold-history-reader-v1"

  defmodule Unavailable do
    @moduledoc "Archived history cannot be read now; carries the segment and reason."
    defexception [:segment, :reason]

    @impl true
    def message(%{segment: s, reason: r}),
      do: "archived history unavailable: segment #{s} (#{inspect(r)})"
  end

  defmodule Deferred do
    @moduledoc false
    defstruct [:table, :key, :col, :segment, :binding, :json?]
  end

  ## Configuration

  @doc "The archive root (see moduledoc)."
  def root do
    Application.get_env(:tightbeam, :cold_history_root) ||
      Path.join(
        Application.get_env(:tightbeam, :base_dir) || Tightbeam.BaseDir.resolve(),
        "cold-history"
      )
  end

  @doc "Segment path for `segment` under the configured root."
  def segment_path(segment), do: Path.join([root(), "v1", segment <> ".tbcold"])

  @doc "Read the root marker id at `root`."
  def read_marker(root) do
    with {:ok, body} <- File.read(Path.join(root, @marker_file)),
         {:ok, %{"format" => "tbcold-root-v1", "markerId" => id}} when is_binary(id) <-
           JSON.decode(body) do
      {:ok, id}
    else
      {:error, :enoent} -> {:error, :archive_root_unavailable}
      {:error, :enotdir} -> {:error, :archive_root_unavailable}
      _ -> {:error, :archive_root_marker_invalid}
    end
  end

  @doc false
  def marker_file, do: @marker_file

  ## Schema (reader stage: empty unless a later archiver writes)

  @tables_ddl """
  CREATE TABLE IF NOT EXISTS cold_history_root (
    id        INTEGER PRIMARY KEY CHECK (id = 0),
    markerId  TEXT NOT NULL,
    path      TEXT NOT NULL,
    createdAt INTEGER NOT NULL,
    updatedAt INTEGER NOT NULL
  );
  CREATE TABLE IF NOT EXISTS cold_history_segments (
    segmentId      TEXT PRIMARY KEY,
    sessionKey     TEXT NOT NULL,
    format         TEXT NOT NULL,
    state          TEXT NOT NULL CHECK (state IN
                     ('staged','published','verified','trimming','trimmed','restoring','restored')),
    itemCount      INTEGER,
    rawBytes       INTEGER,
    fileBytes      INTEGER,
    fileSha256     TEXT,
    manifestSha256 TEXT,
    trimBatch      INTEGER,
    restoreBatch   INTEGER,
    createdAt      INTEGER NOT NULL,
    publishedAt    INTEGER,
    verifiedAt     INTEGER,
    trimmedAt      INTEGER,
    restoredAt     INTEGER,
    failure        TEXT
  );
  CREATE INDEX IF NOT EXISTS cold_history_segments_session ON cold_history_segments (sessionKey, state);
  CREATE TABLE IF NOT EXISTS cold_history_members (
    tbl       TEXT NOT NULL,
    rowKey    TEXT NOT NULL,
    col       TEXT NOT NULL,
    segmentId TEXT NOT NULL,
    PRIMARY KEY (tbl, rowKey, col)
  ) WITHOUT ROWID;
  CREATE INDEX IF NOT EXISTS cold_history_members_segment ON cold_history_members (segmentId);
  CREATE TABLE IF NOT EXISTS cold_history_batches (
    segmentId   TEXT NOT NULL,
    op          TEXT NOT NULL CHECK (op IN ('trim','restore')),
    batchNo     INTEGER NOT NULL,
    itemCount   INTEGER NOT NULL,
    itemsSha256 TEXT NOT NULL,
    committedAt INTEGER NOT NULL,
    PRIMARY KEY (segmentId, op, batchNo)
  );
  CREATE TABLE IF NOT EXISTS cold_history_grant (
    id INTEGER PRIMARY KEY CHECK (id = 0),
    segmentId TEXT NOT NULL
  );
  """

  @archived_session "SELECT 1 FROM cold_history_segments s WHERE s.sessionKey=NEW.sessionKey AND s.state IN ('trimming','trimmed','restoring')"

  # While a session may have archived payloads (including part-way through a
  # trim or restore) it cannot become active and cannot receive a new turn or
  # runtime change; raw history readers never see placeholders.
  @guards [
    {"cold_history_no_turn_for_archived",
     "CREATE TRIGGER cold_history_no_turn_for_archived BEFORE INSERT ON turns WHEN EXISTS (#{@archived_session}) BEGIN SELECT RAISE(ABORT, 'cold history: restore archived payloads before new turns'); END"},
    {"cold_history_no_reactivation",
     "CREATE TRIGGER cold_history_no_reactivation BEFORE UPDATE OF state ON sessions WHEN OLD.state = 'retired' AND NEW.state <> 'retired' AND EXISTS (#{@archived_session}) BEGIN SELECT RAISE(ABORT, 'cold history: restore archived payloads before reactivation'); END"},
    {"cold_history_no_runtime_change_for_archived",
     "CREATE TRIGGER cold_history_no_runtime_change_for_archived BEFORE INSERT ON runtime_changes WHEN EXISTS (#{@archived_session}) BEGIN SELECT RAISE(ABORT, 'cold history: restore archived payloads before runtime changes'); END"}
  ]

  @stamp_ddl """
  CREATE TABLE cold_history_reader_migration (
    id        INTEGER PRIMARY KEY CHECK (id = 0),
    shape     TEXT NOT NULL CHECK (shape = '#{@shape}'),
    appliedAt INTEGER NOT NULL CHECK (appliedAt >= 0)
  )
  """

  @doc """
  Create the empty tables. Idempotent; called by `Projection.ensure_schema/1`
  because the message reads join `cold_history_members`.
  """
  def ensure_tables(db), do: DB.execute(db, @tables_ddl)

  @doc """
  Stamped reader-stage schema step, run by `Schema.ensure_all/1` after the
  tables it guards exist. Applies the guard triggers once and stamps the
  shape; on later boots validates the stamp and the exact guard SQL.
  """
  def ensure_schema(db) do
    case DB.migration_transaction(db, :cold_history_reader, [], [], &migrate_in_txn/1) do
      {:ok, _} -> :ok
      {:error, error} -> raise error
    end
  end

  defp migrate_in_txn(%Txn{} = txn) do
    case Txn.q(
           txn,
           "SELECT sql FROM sqlite_master WHERE type='table' AND name='cold_history_reader_migration'"
         ) do
      [] ->
        :ok = Txn.exec(txn, @tables_ddl)
        Enum.each(@guards, fn {_name, sql} -> :ok = Txn.exec(txn, sql) end)
        :ok = Txn.exec(txn, @stamp_ddl)

        Txn.q(
          txn,
          "INSERT INTO cold_history_reader_migration (id, shape, appliedAt) VALUES (0, ?1, ?2)",
          [
            @shape,
            System.system_time(:millisecond)
          ]
        )

        validate_applied!(txn)
        :applied

      [[_sql]] ->
        case Txn.q(txn, "SELECT id, shape FROM cold_history_reader_migration") do
          [[0, @shape]] ->
            validate_applied!(txn)
            :already_applied

          rows ->
            raise Tightbeam.Schema.ShapeError,
              message: "incompatible_cold_history_reader_stamp: #{inspect(rows)}"
        end
    end
  end

  defp validate_applied!(txn) do
    Enum.each(@guards, fn {name, expected} ->
      case Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='trigger' AND name=?1", [name]) do
        [[sql]] ->
          unless normalize(sql) == normalize(expected),
            do:
              raise(Tightbeam.Schema.ShapeError,
                message: "incompatible_cold_history_guard: #{name}"
              )

        _ ->
          raise Tightbeam.Schema.ShapeError, message: "missing_cold_history_guard: #{name}"
      end
    end)

    for t <-
          ~w(cold_history_root cold_history_segments cold_history_members cold_history_batches cold_history_grant),
        Txn.q(txn, "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1", [t]) == [],
        do: raise(Tightbeam.Schema.ShapeError, message: "missing_cold_history_table: #{t}")

    :ok
  end

  defp normalize(sql), do: sql |> String.replace(~r/\s+/, " ") |> String.trim()

  @doc """
  The archiver stage's scoped turn-event update guard. The reader stage
  accepts it at startup (`TurnEvents` shape check) so that rolling back from
  an archiver release to a reader release still boots. An update is allowed
  only inside a cold-history batch, only for a member row of the granted
  segment, and only if every non-payload column is unchanged.
  """
  def turn_event_update_guard_sql do
    "CREATE TRIGGER turn_events_no_update BEFORE UPDATE ON turn_events " <>
      "WHEN NOT (EXISTS (SELECT 1 FROM cold_history_grant g JOIN cold_history_members m " <>
      "ON m.segmentId = g.segmentId AND m.tbl = 'turn_events' AND m.rowKey = OLD.id) " <>
      "AND NEW.id IS OLD.id AND NEW.sessionKey IS OLD.sessionKey AND NEW.turnSeq IS OLD.turnSeq " <>
      "AND NEW.turnEventSeq IS OLD.turnEventSeq AND NEW.kind IS OLD.kind " <>
      "AND NEW.messageId IS OLD.messageId AND NEW.toolCallId IS OLD.toolCallId " <>
      "AND NEW.rowVersion IS OLD.rowVersion) " <>
      "BEGIN SELECT RAISE(ABORT, 'turn events are immutable'); END"
  end

  @doc """
  SQL expression for a hooked SELECT: the row's archived columns and the
  recorded root binding, or NULL when the row has no archived column.
  `key_sql` is the row-key expression (TEXT).
  """
  def members_sql(table, key_sql) do
    "((SELECT group_concat(cm.col || '=' || cm.segmentId) FROM cold_history_members AS cm " <>
      "WHERE cm.tbl='#{table}' AND cm.rowKey=#{key_sql}) || '#' || " <>
      "COALESCE((SELECT markerId || '@' || path FROM cold_history_root WHERE id=0), ''))"
  end

  @doc "Raise `Unavailable` unless every payload of `session_key` is live."
  def require_live_payloads!(db, session_key) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT segmentId FROM cold_history_segments WHERE sessionKey=?1 AND state IN ('trimming','trimmed','restoring') LIMIT 1",
        [session_key]
      )

    case rows do
      [] -> :ok
      [[segment]] -> raise Unavailable, segment: segment, reason: :restore_required
    end
  end

  ## Read side

  @defer_key {__MODULE__, :defer}

  @doc """
  Return the stored value, or the archived original when `members` (from
  `members_sql/2`) lists `col`.
  """
  def resolve(_table, _key, _col, value, nil), do: value

  def resolve(table, key, col, value, members) when is_binary(members) do
    {list, binding} =
      case String.split(members, "#", parts: 2) do
        [list, b] -> {list, parse_binding(b)}
        [list] -> {list, nil}
      end

    case member_segment(list, col) do
      nil ->
        value

      segment ->
        deferred = %Deferred{
          table: table,
          key: to_string(key),
          col: col,
          segment: segment,
          binding: binding,
          json?: false
        }

        if Process.get(@defer_key), do: deferred, else: fetch!(deferred)
    end
  end

  @doc "Run `fun` with archived values left unresolved (resolve later with `force/1`)."
  def with_deferred(fun) do
    previous = Process.put(@defer_key, true)

    try do
      fun.()
    after
      if previous, do: Process.put(@defer_key, previous), else: Process.delete(@defer_key)
    end
  end

  @doc "Resolve every deferred archived value inside `term`."
  def force(%Deferred{} = d) do
    original = fetch!(d)
    if d.json?, do: JSON.decode!(original), else: original
  end

  def force(%_{} = struct), do: struct
  def force(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, force(v)} end)
  def force(list) when is_list(list), do: Enum.map(list, &force/1)
  def force(other), do: other

  @doc "JSON-decode a stored value, keeping a deferred archive reference deferred."
  def decode_json(%Deferred{} = d), do: %{d | json?: true}
  def decode_json(nil), do: nil
  def decode_json(value), do: JSON.decode!(value)

  defp parse_binding(b) do
    case String.split(b, "@", parts: 2) do
      [marker, path] when marker != "" -> {marker, path}
      _ -> nil
    end
  end

  defp member_segment(list, col) do
    list
    |> String.split(",")
    |> Enum.find_value(fn pair ->
      case String.split(pair, "=", parts: 2) do
        [^col, segment] -> segment
        _ -> nil
      end
    end)
  end

  defp fetch!(%Deferred{binding: nil, segment: s}),
    do: raise(Unavailable, segment: s, reason: :archive_root_not_bound)

  defp fetch!(%Deferred{} = d) do
    case lookup(d.segment, d.table, d.key, d.col, d.binding) do
      {:ok, original} ->
        original

      :absent ->
        raise Unavailable, segment: d.segment, reason: {:item_missing, d.table, d.key, d.col}
    end
  end

  @gen_key {__MODULE__, :generation}
  @degraded_key {__MODULE__, :degraded_until}

  @doc false
  def lookup(segment, table, key, col, {marker, path}) do
    unless root() == path,
      do: raise(Unavailable, segment: segment, reason: :archive_root_not_bound_here)

    if degraded?(), do: raise(Unavailable, segment: segment, reason: :archive_root_degraded)
    timeout = Application.get_env(:tightbeam, :cold_history_read_timeout_ms, 2_000)
    gen = :persistent_term.get(@gen_key, 0)

    reply =
      try do
        GenServer.call(reader(), {:lookup, gen, path, marker, segment, table, key, col}, timeout)
      catch
        :exit, {:timeout, _} ->
          window = Application.get_env(:tightbeam, :cold_history_degraded_ms, 5_000)
          :persistent_term.put(@degraded_key, System.monotonic_time(:millisecond) + window)
          raise Unavailable, segment: segment, reason: :read_timeout

        :exit, reason ->
          raise Unavailable, segment: segment, reason: {:reader_exit, reason}
      end

    case reply do
      {:ok, sha, data} ->
        original =
          try do
            :zlib.gunzip(data)
          rescue
            _ -> raise Unavailable, segment: segment, reason: :payload_undecodable
          end

        if Base.encode16(:crypto.hash(:sha256, original), case: :lower) == sha,
          do: {:ok, original},
          else: raise(Unavailable, segment: segment, reason: :payload_digest_mismatch)

      :absent ->
        :absent

      {:error, reason} ->
        raise Unavailable, segment: segment, reason: reason
    end
  end

  defp degraded? do
    case :persistent_term.get(@degraded_key, nil) do
      nil -> false
      until -> System.monotonic_time(:millisecond) < until
    end
  end

  @doc "Invalidate cached segment handles, the root check and any degraded mark."
  def drop_cache do
    :persistent_term.put(@gen_key, :persistent_term.get(@gen_key, 0) + 1)
    :persistent_term.erase(@degraded_key)
    :ok
  end

  # The application supervises the reader; outside the application (scripts,
  # isolated tests) it is started on first use.
  defp reader do
    case Process.whereis(Tightbeam.ColdHistory.Reader) do
      pid when is_pid(pid) ->
        pid

      nil ->
        case GenServer.start(Tightbeam.ColdHistory.Reader, [], name: Tightbeam.ColdHistory.Reader) do
          {:ok, pid} -> pid
          {:error, {:already_started, pid}} -> pid
        end
    end
  end

  ## Portable restore: binding a restored or remounted archive root

  @doc """
  Segments that must be present: catalog state `published` through
  `restoring`, or any segment that still has membership rows.
  """
  def required_segments(db) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT segmentId, fileSha256 FROM cold_history_segments WHERE state IN ('published','verified','trimming','trimmed','restoring') " <>
          "OR segmentId IN (SELECT DISTINCT segmentId FROM cold_history_members) ORDER BY segmentId"
      )

    rows
  end

  @doc """
  Accept a changed `:cold_history_root` whose directory carries the RECORDED
  marker (the same disk mounted elsewhere, or a restored backup set) after
  every required segment's SHA-256 verifies there; then record the new path.
  Changes nothing on failure. With no archive provisioned there is nothing to
  bind.
  """
  def rebind_root(db) do
    r = root()

    case DB.query(db, "SELECT markerId FROM cold_history_root WHERE id=0") do
      {:ok, []} ->
        {:error, :archive_root_not_provisioned}

      {:ok, [[id]]} ->
        bad =
          for [segment, sha] <- required_segments(db),
              file_sha(Path.join([r, "v1", segment <> ".tbcold"])) != sha,
              do: segment

        case {read_marker(r), bad} do
          {{:ok, ^id}, []} ->
            {:ok, _} =
              DB.query(db, "UPDATE cold_history_root SET path=?1, updatedAt=?2 WHERE id=0", [
                r,
                System.system_time(:millisecond)
              ])

            drop_cache()
            :ok

          {{:ok, ^id}, bad} ->
            {:error, {:segments_unverified, bad}}

          {{:ok, _other}, _} ->
            {:error, :archive_root_mismatch}

          {error, _} ->
            error
        end
    end
  end

  defp file_sha(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          io
          |> IO.binstream(1_048_576)
          |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
          |> :crypto.hash_final()
          |> Base.encode16(case: :lower)
        after
          File.close(io)
        end

      {:error, _} ->
        nil
    end
  end
end
