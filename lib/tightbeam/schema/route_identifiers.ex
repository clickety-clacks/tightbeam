defmodule Tightbeam.Schema.RouteIdentifiers do
  @moduledoc false

  require Logger

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.Schema
  alias Tightbeam.Schema.ShapeError

  @tables [{"sessions", ~w(harness provider)}, {"subagent_markers", ~w(harness)}]
  @checked_tables Enum.map(@tables, &elem(&1, 0))

  # The rebuild preserves every rowid and column value (verified both ways
  # below), so child rows elsewhere keep their parents. Only foreign keys
  # declared on the rebuilt tables are checked; a database-wide scan would
  # read the whole file inside the writer transaction.
  @doc false
  def checked_tables, do: @checked_tables

  def upgrade(db) do
    if rebuild_required?(db), do: rebuild(db), else: :ok
  end

  @doc false
  def rebuild_required?(db) do
    Enum.any?(@tables, fn {table, columns} ->
      {:ok, [[ddl]]} =
        DB.query(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name=?1", [table])

      open_constraints(ddl, columns) != ddl
    end)
  end

  defp rebuild(db) do
    {:ok, [[foreign_keys]]} = DB.query(db, "PRAGMA foreign_keys")
    {:ok, [[legacy_alter]]} = DB.query(db, "PRAGMA legacy_alter_table")
    :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")
    :ok = DB.execute(db, "PRAGMA legacy_alter_table = ON")

    try do
      case DB.transaction(db, &rebuild_in_txn/1) do
        {:ok, :ok} ->
          :ok

        {:error, %ShapeError{} = error} ->
          raise error

        {:error, reason} ->
          Logger.warning(
            "route identifier table rebuild rolled back: #{failure_class(:error, reason)}"
          )

          incompatible!("table rebuild rolled back")
      end
    catch
      kind, reason ->
        stacktrace = __STACKTRACE__
        restore_pragmas!(db, legacy_alter, foreign_keys, failure_class(kind, reason))
        :erlang.raise(kind, reason, stacktrace)
    else
      :ok -> restore_pragmas!(db, legacy_alter, foreign_keys, nil)
    end
  end

  # A restoration failure still takes precedence, as it did in the after block.
  defp restore_pragmas!(db, legacy_alter, foreign_keys, prior_failure) do
    :ok = DB.execute(db, "PRAGMA legacy_alter_table = #{legacy_alter}")
    :ok = DB.execute(db, "PRAGMA foreign_keys = #{foreign_keys}")
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      prior = if prior_failure, do: " (replaced #{prior_failure})", else: ""

      Logger.warning(
        "route identifier PRAGMA restoration failed: #{failure_class(kind, reason)}#{prior}"
      )

      :erlang.raise(kind, reason, stacktrace)
  end

  defp failure_class(:error, %{__exception__: true, __struct__: class}), do: inspect(class)
  defp failure_class(:error, reason), do: inspect(Exception.normalize(:error, reason).__struct__)
  defp failure_class(kind, _reason), do: Atom.to_string(kind)

  defp rebuild_in_txn(txn) do
    violations = foreign_key_violations(txn)

    Enum.each(@tables, fn {table, columns} ->
      [[ddl]] =
        Txn.q(txn, "SELECT sql FROM sqlite_master WHERE type='table' AND name=?1", [table])

      opened = open_constraints(ddl, columns)
      if opened != ddl, do: swap_table(txn, table, opened)
    end)

    verify_foreign_keys!(txn, violations)
  end

  @doc false
  def foreign_key_violations(txn), do: Schema.migration_foreign_keys_in_txn(txn, @checked_tables)

  # Violations already present before the rebuild are kept as they were;
  # only new ones in the rebuilt tables abort the transaction.
  @doc false
  def verify_foreign_keys!(txn, before) do
    if foreign_key_violations(txn) -- before != [],
      do: incompatible!("rebuild introduced foreign-key violations")

    :ok
  end

  defp swap_table(txn, table, ddl) do
    replacement = table <> "_route_identifiers_v1"

    prefix =
      Regex.compile!(
        ~s/\\ACREATE TABLE(?: IF NOT EXISTS)?\\s+(?:"#{table}"|#{table})\\s*\\(/,
        "i"
      )

    unless Regex.match?(prefix, ddl), do: incompatible!("unrecognized #{table} table DDL")

    objects =
      Txn.q(
        txn,
        """
        SELECT sql FROM sqlite_master
        WHERE tbl_name=?1 AND type IN ('index','trigger') AND sql IS NOT NULL
        ORDER BY rowid
        """,
        [table]
      )

    sequence = Txn.q(txn, "SELECT seq FROM sqlite_sequence WHERE name=?1", [table])
    [[count]] = Txn.q(txn, "SELECT COUNT(*) FROM #{table}")

    create_replacement!(txn, table, Regex.replace(prefix, ddl, "CREATE TABLE #{replacement} ("))
    :ok = Txn.exec(txn, copy_statement(txn, table, replacement))
    [[copied]] = Txn.q(txn, "SELECT COUNT(*) FROM #{replacement}")
    if copied != count, do: incompatible!("#{table} row count changed")
    verify_rows!(txn, table, replacement)
    verify_rows!(txn, replacement, table)

    :ok = Txn.exec(txn, "DROP TABLE #{table}")
    :ok = Txn.exec(txn, "ALTER TABLE #{replacement} RENAME TO #{table}")
    Enum.each(objects, fn [sql] -> :ok = Txn.exec(txn, sql) end)

    case sequence do
      [] ->
        Txn.q(txn, "DELETE FROM sqlite_sequence WHERE name=?1", [table])

      [[value]] ->
        Txn.q(txn, "DELETE FROM sqlite_sequence WHERE name=?1", [table])
        Txn.q(txn, "INSERT INTO sqlite_sequence(name,seq) VALUES (?1,?2)", [table, value])
    end
  end

  defp create_replacement!(txn, table, ddl) do
    :ok = Txn.exec(txn, ddl)
  rescue
    error in [DB.Error, MatchError] ->
      Logger.warning(
        "route identifier replacement creation failed for #{table}: #{failure_class(:error, error)}"
      )

      incompatible!("could not create the #{table} replacement")
  end

  defp copy_statement(txn, "sessions", replacement) do
    columns =
      txn
      |> Txn.q("PRAGMA table_info(sessions)")
      |> Enum.map_join(", ", fn [_cid, name | _] ->
        "\"" <> String.replace(name, "\"", "\"\"") <> "\""
      end)

    "INSERT INTO #{replacement} (rowid, #{columns}) SELECT rowid, * FROM sessions"
  end

  # The subagent marker AUTOINCREMENT id is its rowid.
  defp copy_statement(_txn, "subagent_markers", replacement),
    do: "INSERT INTO #{replacement} SELECT * FROM subagent_markers"

  defp verify_rows!(txn, source, target) do
    if Txn.q(txn, "SELECT rowid, * FROM #{source} EXCEPT SELECT rowid, * FROM #{target} LIMIT 1") !=
         [],
       do: incompatible!("row data changed when rebuilding #{source}")
  end

  defp open_constraints(ddl, columns) do
    Enum.reduce(columns, ddl, fn column, ddl ->
      enumerated =
        Regex.compile!(~S/CHECK\s*\(\s*/ <> column <> ~S/\s+IN\s*\([^()]+\)\s*\)/, "i")

      open =
        "CHECK (typeof(#{column}) = 'text' AND trim(#{column}, char(9,10,11,12,13,32)) <> '')"

      case {Regex.scan(enumerated, ddl), :binary.matches(ddl, open)} do
        {[[match]], []} -> String.replace(ddl, match, open)
        {[], [_]} -> ddl
        _ -> incompatible!("unrecognized #{column} constraint")
      end
    end)
  end

  defp incompatible!(detail) do
    raise ShapeError, message: "incompatible route identifier constraints: #{detail}"
  end
end
