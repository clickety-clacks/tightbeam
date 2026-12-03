defmodule Tightbeam.Schema.RouteIdentifiersScopeTest do
  use ExUnit.Case, async: true

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.Schema.RouteIdentifiers
  alias Tightbeam.Schema.ShapeError

  # The upgrade runs inside one writer transaction at boot. A database-wide
  # foreign_key_check would read every child table of a large live database;
  # the rebuild keeps rowids and values, so only the rebuilt tables are checked.
  test "the route identifier rebuild checks foreign keys only on the rebuilt tables" do
    assert RouteIdentifiers.checked_tables() == ~w(sessions subagent_markers)

    source = File.read!(Path.join(File.cwd!(), "lib/tightbeam/schema/route_identifiers.ex"))
    refute source =~ "PRAGMA foreign_key_check"
  end

  test "replacement creation failure records its class while keeping the refusal and rows" do
    db = route_rebuild_database()
    assert :ok = DB.execute(db, "CREATE TABLE sessions_route_identifiers_v1 (collision TEXT)")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert_raise ShapeError, ~r/could not create the sessions replacement/, fn ->
          RouteIdentifiers.upgrade(db)
        end
      end)

    assert log =~ "route identifier replacement creation failed for sessions: MatchError"
    refute log =~ "fixture-secret-913221"
    assert {:ok, [["fixture-secret-913221"]]} = DB.query(db, "SELECT sessionKey FROM sessions")
    assert {:ok, [[0]]} = DB.query(db, "PRAGMA legacy_alter_table")
    assert {:ok, [[1]]} = DB.query(db, "PRAGMA foreign_keys")
  end

  test "an unexpected rebuild error records its class without changing the refusal" do
    db = route_rebuild_database(", computed TEXT GENERATED ALWAYS AS (sessionKey) VIRTUAL")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert_raise ShapeError, ~r/table rebuild rolled back/, fn ->
          RouteIdentifiers.upgrade(db)
        end
      end)

    assert log =~ "route identifier table rebuild rolled back: MatchError"
    refute log =~ "fixture-secret-913221"
    assert {:ok, [["fixture-secret-913221"]]} = DB.query(db, "SELECT sessionKey FROM sessions")
    assert {:ok, [[0]]} = DB.query(db, "PRAGMA legacy_alter_table")
    assert {:ok, [[1]]} = DB.query(db, "PRAGMA foreign_keys")
  end

  test "unrelated violations do not block and new rebuilt-table violations roll back" do
    {:ok, db} = DB.start_link(path: ":memory:", name: nil, guard_inputs: [])

    try do
      :ok = DB.execute(db, "PRAGMA foreign_keys = OFF")

      :ok =
        DB.execute(db, """
        CREATE TABLE sessions (sessionKey TEXT PRIMARY KEY, harness TEXT NOT NULL);
        CREATE TABLE subagent_markers (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          principal TEXT NOT NULL REFERENCES sessions(sessionKey)
        );
        CREATE TABLE unrelated_children (
          id INTEGER PRIMARY KEY,
          sessionKey TEXT NOT NULL REFERENCES sessions(sessionKey)
        );
        INSERT INTO sessions VALUES ('agent:fixture:holder', 'claude');
        INSERT INTO subagent_markers (principal) VALUES ('agent:fixture:holder');
        INSERT INTO unrelated_children VALUES (1, 'agent:fixture:missing');
        """)

      assert {:ok, :ok} =
               DB.transaction(db, fn txn ->
                 before = RouteIdentifiers.foreign_key_violations(txn)
                 assert before == []
                 RouteIdentifiers.verify_foreign_keys!(txn, before)
               end)

      assert {:error, %ShapeError{message: message}} =
               DB.transaction(db, fn txn ->
                 before = RouteIdentifiers.foreign_key_violations(txn)

                 :ok =
                   Txn.exec(
                     txn,
                     "INSERT INTO subagent_markers (principal) VALUES ('agent:fixture:missing')"
                   )

                 RouteIdentifiers.verify_foreign_keys!(txn, before)
               end)

      assert message =~ "rebuild introduced foreign-key violations"
      assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM subagent_markers")
      assert {:ok, [[1]]} = DB.query(db, "SELECT count(*) FROM unrelated_children")
    after
      GenServer.stop(db)
    end
  end

  defp route_rebuild_database(extra_column \\ "") do
    db = start_supervised!({DB, path: ":memory:", name: nil, guard_inputs: []})

    assert :ok =
             DB.execute(db, """
             PRAGMA foreign_keys = ON;
             CREATE TABLE sessions (
               sessionKey TEXT PRIMARY KEY,
               harness TEXT CHECK(harness IN ('fixture')),
               provider TEXT CHECK(provider IN ('fixture'))
               #{extra_column}
             );
             CREATE TABLE subagent_markers (
               id INTEGER PRIMARY KEY AUTOINCREMENT,
               harness TEXT CHECK(harness IN ('fixture'))
             );
             INSERT INTO sessions (sessionKey, harness, provider)
             VALUES ('fixture-secret-913221', 'fixture', 'fixture');
             """)

    db
  end
end
