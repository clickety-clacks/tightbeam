defmodule Tightbeam.Schema.AntigravityProvider do
  @moduledoc false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.Schema.ShapeError

  @table_prefix ~r/\ACREATE TABLE(?: IF NOT EXISTS)?\s+(?:"sessions"|sessions)\s*\(/i
  @harness_check ~r/(CHECK\s*\(\s*harness\s+IN\s*\()([^()]+)(\)\s*\))/i
  @provider_check ~r/(CHECK\s*\(\s*provider\s+IN\s*\()([^()]+)(\)\s*\))/i

  def upgrade(db) do
    {:ok, [[ddl]]} =
      DB.query(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name='sessions'")

    if widen(ddl) == ddl, do: :ok, else: rebuild(db)
  end

  defp rebuild(db) do
    {:ok, [[foreign_keys]]} = DB.query(db, "PRAGMA foreign_keys")
    {:ok, [[legacy_alter]]} = DB.query(db, "PRAGMA legacy_alter_table")
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")
    :ok = DB.execute(db, "PRAGMA legacy_alter_table = ON")

    try do
      case DB.transaction(db, &rebuild_in_txn/1) do
        {:ok, :ok} -> :ok
        {:error, %ShapeError{} = error} -> raise error
        {:error, _reason} -> incompatible!("session table rebuild rolled back")
      end
    after
      :ok = DB.execute(db, "PRAGMA legacy_alter_table = #{legacy_alter}")
      :ok = DB.execute(db, "PRAGMA foreign_keys = #{foreign_keys}")
    end
  end

  defp rebuild_in_txn(txn) do
    [[original]] =
      Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='table' AND name='sessions'")

    case widen(original) do
      ^original -> :ok
      widened -> swap_sessions(txn, widened)
    end
  end

  defp swap_sessions(txn, ddl) do
    unless Regex.match?(@table_prefix, ddl), do: incompatible!("unrecognized session table DDL")
    replacement = Regex.replace(@table_prefix, ddl, "CREATE TABLE sessions_antigravity_v1 (")
    violations_before = Txn.q(txn, "PRAGMA foreign_key_check")
    [[count]] = Txn.q(txn, "SELECT COUNT(*) FROM sessions")

    objects =
      Txn.q(
        txn,
        """
        SELECT sql FROM sqlite_master
        WHERE tbl_name='sessions' AND type IN ('index','trigger') AND sql IS NOT NULL
        ORDER BY rowid
        """
      )

    :ok = Txn.exec(txn, replacement)
    columns = session_columns(txn)

    :ok =
      Txn.exec(
        txn,
        "INSERT INTO sessions_antigravity_v1 (rowid, #{columns}) SELECT rowid, * FROM sessions"
      )

    [[copied]] = Txn.q(txn, "SELECT COUNT(*) FROM sessions_antigravity_v1")
    if copied != count, do: incompatible!("session row count changed")
    verify_equal_rows!(txn, "sessions", "sessions_antigravity_v1")
    verify_equal_rows!(txn, "sessions_antigravity_v1", "sessions")

    :ok = Txn.exec(txn, "DROP TABLE sessions")
    :ok = Txn.exec(txn, "ALTER TABLE sessions_antigravity_v1 RENAME TO sessions")
    Enum.each(objects, fn [sql] -> :ok = Txn.exec(txn, sql) end)

    if (Txn.q(txn, "PRAGMA foreign_key_check") -- violations_before) != [],
      do: incompatible!("new foreign-key violations after rebuilding sessions")

    :ok
  end

  defp session_columns(txn) do
    txn
    |> Txn.q("PRAGMA table_info(sessions)")
    |> Enum.map_join(", ", fn [_cid, name | _] ->
      "\"" <> String.replace(name, "\"", "\"\"") <> "\""
    end)
  end

  defp verify_equal_rows!(txn, left, right) do
    if Txn.q(txn, "SELECT rowid, * FROM #{left} EXCEPT SELECT rowid, * FROM #{right} LIMIT 1") != [],
      do: incompatible!("session rows changed when widening constraints")
  end

  defp widen(ddl) do
    ddl
    |> widen_check(@harness_check, "'claude'")
    |> widen_check(@provider_check, "'anthropic'")
  end

  defp widen_check(ddl, pattern, existing) do
    case Regex.scan(pattern, ddl) do
      [[whole, start, options, stop]] ->
        values = options |> String.split(",") |> Enum.map(&String.trim/1)

        cond do
          existing not in values -> incompatible!("missing existing session constraint value")
          "'antigravity'" in values -> ddl
          true -> String.replace(ddl, whole, start <> options <> ",'antigravity'" <> stop)
        end

      _ ->
        incompatible!("unrecognized session constraint")
    end
  end

  defp incompatible!(detail) do
    raise ShapeError, message: "incompatible Antigravity session constraints: #{detail}"
  end
end
