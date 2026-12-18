defmodule Tightbeam.RecognitionDataFormatTest do
  use Tightbeam.TestCase, async: false
  import ExUnit.CaptureLog
  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.Recognition.{RowCommitEffects, TransitionCodec}
  alias Tightbeam.RecognitionScriptKind, as: Script

  # Refuses the first effect transaction, as if the caller stopped right after
  # the primary commit, and forwards everything else.
  defmodule EffectRefusal do
    use GenServer
    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, %{db: db, refused: false}}

    def handle_call({:transaction_until, _, _}, _from, %{refused: false} = state),
      do: {:reply, {:error, %DB.Overloaded{}}, %{state | refused: true}}

    def handle_call(request, _from, state), do: {:reply, GenServer.call(state.db, request), state}
  end

  @format_1_ddl """
  CREATE TABLE pending_recognition (
    id TEXT PRIMARY KEY,
    version INTEGER NOT NULL CHECK(version = 1),
    payload BLOB NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    nextAt INTEGER NOT NULL,
    flagged INTEGER NOT NULL DEFAULT 0 CHECK(flagged IN (0,1))
  )
  """

  @marker "pending-recognition-data-format/v1"

  @waits_ddl """
  CREATE TABLE pending_recognition_waits (
    recognitionId TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    scope TEXT NOT NULL,
    FOREIGN KEY (recognitionId) REFERENCES pending_recognition(id) ON DELETE CASCADE
  )
  """

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = DB.execute(db, Script.schema())
    %{db: db, retry: :sys.get_state(db).retry}
  end

  describe "transition codec" do
    test "round-trips row-change transitions through JSON" do
      transitions = [
        %{
          verb: "post",
          domain: "queued_turn",
          row_id: 42,
          owner_user_id: nil,
          principal: "agent:someone",
          bindings: %{sessionKey: "agent:holder", assignmentId: nil},
          field: %{name: "status", old: nil, new: "queued"},
          flags: [true, false, 1.5]
        }
      ]

      encoded = transitions |> TransitionCodec.encode!() |> JSON.encode!()
      assert encoded |> JSON.decode!() |> TransitionCodec.decode!() == transitions
    end

    test "refuses values replay could not rebuild" do
      for bad <- [
            %{verb: :post},
            %{"verb" => "post"},
            %{bindings: %{1 => "x"}},
            %{row_id: {1, 2}},
            %{at: self()},
            %{run: fn -> :ok end},
            %{when: ~D[2026-12-02]},
            %{bytes: <<255, 0>>}
          ] do
        assert_raise ArgumentError, fn -> TransitionCodec.encode!([bad]) end
      end
    end

    test "refuses a key this build does not know instead of inventing it" do
      assert_raise ArgumentError, fn ->
        TransitionCodec.decode!([%{"key_unknown_to_any_build_#{Tightbeam.Id.uuid4()}" => 1}])
      end
    end
  end

  describe "data format schema" do
    test "a format-1 table gains the data version and keeps its rows and waits" do
      db =
        start_supervised!(
          Supervisor.child_spec({DB, path: ":memory:", name: :data_format_migration},
            id: :migrated
          )
        )

      :ok = DB.execute(db, "DROP TABLE pending_recognition_waits")
      :ok = DB.execute(db, "DROP TABLE pending_recognition")
      :ok = DB.execute(db, @format_1_ddl)
      :ok = DB.execute(db, @waits_ddl)
      :ok = DB.execute(db, "PRAGMA foreign_keys=ON")

      {:ok, _} =
        DB.query(
          db,
          "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES('old',1,x'00',1)"
        )

      {:ok, _} =
        DB.query(db, "INSERT INTO pending_recognition_waits VALUES('old','fact','scope')")

      assert {:error, _} =
               DB.query(
                 db,
                 "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES('new',2,'{}',1)"
               )

      :ok = Tightbeam.Schema.ensure_all(db)

      assert {:ok, [[sql]]} =
               DB.query(
                 db,
                 "SELECT sql FROM sqlite_master WHERE type='table' AND name='pending_recognition'"
               )

      assert sql =~ "CHECK(version IN (1,2))"

      assert String.replace(sql, "CHECK(version IN (1,2))", "CHECK(version = 1)") ==
               String.trim_trailing(@format_1_ddl)

      assert {:ok, [["old", 1]]} = DB.query(db, "SELECT id,version FROM pending_recognition")

      assert {:ok, _} =
               DB.query(
                 db,
                 "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES('new',2,'{}',1)"
               )

      assert {:error, _} =
               DB.query(
                 db,
                 "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES('bad',3,'{}',1)"
               )

      {:ok, _} = DB.query(db, "DELETE FROM pending_recognition WHERE id='old'")
      assert {:ok, []} = DB.query(db, "SELECT recognitionId FROM pending_recognition_waits")
      assert {:ok, [["ok"]]} = DB.query(db, "PRAGMA integrity_check")

      assert {:ok, [[1]]} =
               DB.query(
                 db,
                 "SELECT COUNT(*) FROM supervision_liveness_migrations WHERE migrationId='pending-recognition-data-format/v1'"
               )

      # A second pass is a no-op.
      :ok = Tightbeam.Schema.ensure_all(db)
    end

    test "any other predecessor definition is refused" do
      db =
        start_supervised!(
          Supervisor.child_spec({DB, path: ":memory:", name: :data_format_refusal}, id: :refused)
        )

      :ok = DB.execute(db, "DROP TABLE pending_recognition_waits")
      :ok = DB.execute(db, "DROP TABLE pending_recognition")

      :ok =
        DB.execute(
          db,
          String.replace(@format_1_ddl, "nextAt INTEGER NOT NULL,", "nextAt INTEGER,")
        )

      :ok = DB.execute(db, @waits_ddl)

      assert_raise Tightbeam.Schema.ShapeError,
                   ~r/incompatible pending_recognition predecessor/,
                   fn -> Tightbeam.Schema.ensure_all(db) end

      assert {:ok, []} =
               DB.query(
                 db,
                 "SELECT 1 FROM supervision_liveness_migrations WHERE migrationId='pending-recognition-data-format/v1'"
               )
    end

    test "a failed attempt rolls back whole, and the next attempt and a second boot succeed" do
      db =
        start_supervised!(
          Supervisor.child_spec({DB, path: ":memory:", name: :data_format_rollback},
            id: :rolled_back
          )
        )

      :ok = Tightbeam.Schema.ensure_all(db)

      # Return this step, and only this step, to its predecessor state.
      {:ok, [[version]]} = DB.query(db, "PRAGMA schema_version")

      :ok =
        DB.execute(db, """
        DELETE FROM supervision_liveness_migrations WHERE migrationId='#{@marker}';
        PRAGMA writable_schema = ON;
        UPDATE sqlite_master SET sql='#{String.trim_trailing(@format_1_ddl)}'
          WHERE type='table' AND name='pending_recognition';
        PRAGMA schema_version = #{version + 1};
        PRAGMA writable_schema = RESET;
        """)

      assert {:error, _} = insert_raw(db, "before", 2)

      # Refuse the marker write, which follows the definition rewrite.
      :ok =
        DB.execute(db, """
        CREATE TEMP TRIGGER refuse_data_format_marker
        BEFORE INSERT ON main.supervision_liveness_migrations
        WHEN NEW.migrationId='#{@marker}'
        BEGIN SELECT RAISE(ABORT, 'injected marker refusal'); END
        """)

      error =
        try do
          Tightbeam.Schema.ensure_all(db)
          :no_error
        rescue
          error -> error
        end

      assert Exception.message(error) =~ "injected marker refusal"
      assert definition(db) == String.trim_trailing(@format_1_ddl)
      assert marker_count(db) == 0
      assert {:error, _} = insert_raw(db, "after-failure", 2)

      :ok = DB.execute(db, "DROP TRIGGER temp.refuse_data_format_marker")
      :ok = Tightbeam.Schema.ensure_all(db)
      assert definition(db) =~ "CHECK(version IN (1,2))"
      assert marker_count(db) == 1
      assert {:ok, _} = insert_raw(db, "after-success", 2)
      assert {:ok, [["ok"]]} = DB.query(db, "PRAGMA integrity_check")
    end

    test "a file database keeps both row formats across a second boot" do
      root = Path.join(System.tmp_dir!(), "recognition-data-boot-#{Tightbeam.Id.uuid4()}")
      prepared = Tightbeam.GuardRuntimeFixture.prepare!(root, "schema_shape_runtime.exs")
      path = Path.join(prepared.base, "state.db")
      on_exit(fn -> File.rm_rf!(root) end)

      boot = fn ->
        DB.start_link(path: path, name: nil, guard_inputs: [], payload_root: prepared.payload)
      end

      {:ok, first} = boot.()
      :ok = Tightbeam.Schema.ensure_all(first)
      assert definition(first) =~ "CHECK(version IN (1,2))"
      :ok = DB.execute(first, Script.schema())
      GenServer.stop(:sys.get_state(first).retry)

      {:ok, _} =
        DB.transaction(first, fn txn ->
          Tightbeam.Recognition.record(txn, Script, %{mark: "boot"}, [], [])
          Tightbeam.Recognition.record(txn, fn _txn, r -> r end, :closure, [], [])
          Txn.q(txn, "UPDATE pending_recognition SET nextAt=0")
        end)

      :ok = GenServer.stop(first)

      {:ok, second} = boot.()
      on_exit(fn -> await_owner_stop(second) end)
      :ok = Tightbeam.Schema.ensure_all(second)
      assert marker_count(second) == 1

      assert {:ok, [[1], [2]]} =
               DB.query(second, "SELECT version FROM pending_recognition ORDER BY version")

      :ok = Tightbeam.Recognition.activate(second)
      # Both rows are already due. A retry pass stops starting rows once its
      # time budget is spent, but always carries out at least one; under load
      # one pass may reach only the first of these two rows. Two passes reach
      # both, without moving any row's due time.
      retry = :sys.get_state(second).retry

      for _pass <- 1..2 do
        send(retry, :retry)
        :sys.get_state(retry, 30_000)
      end

      assert {:ok, [["boot"]]} = DB.query(second, "SELECT mark FROM recognized_marks")
      assert {:ok, []} = DB.query(second, "SELECT id FROM pending_recognition")
    end

    test "an in-memory owner whose bootstrap tables a fixture removed gets usable tables" do
      db =
        start_supervised!(
          Supervisor.child_spec({DB, path: ":memory:", name: :data_format_absent}, id: :absent)
        )

      :ok = DB.execute(db, "DROP TABLE pending_recognition_waits")
      :ok = DB.execute(db, "DROP TABLE pending_recognition")
      :ok = Tightbeam.Schema.ensure_all(db)
      assert marker_count(db) == 1
      assert definition(db) =~ "CHECK(version IN (1,2))"

      # Owed work is written and settled, and parking can record a wait.
      :ok = DB.execute(db, Script.schema())
      assert {:ok, %{mark: "ok"}} = DB.transaction_then(db, fn _ -> %{mark: "ok"} end, Script)
      {:ok, _} = DB.query(db, "UPDATE recognition_script SET outcome='await'")

      assert {:ok, %{mark: "parked"}} =
               DB.transaction_then(db, fn _ -> %{mark: "parked"} end, Script)

      assert {:ok, [["ok"], ["parked"]]} =
               DB.query(db, "SELECT mark FROM recognized_marks ORDER BY mark")

      assert {:ok, [[2]]} = DB.query(db, "SELECT version FROM pending_recognition")

      assert {:ok, [["test-fact", "parked"]]} =
               DB.query(db, "SELECT kind,scope FROM pending_recognition_waits")

      # A closure-format write also works on the recreated table.
      assert {:ok, :closure} = DB.transaction_then(db, fn _ -> :closure end, fn _txn, r -> r end)
      assert {:ok, [["ok"]]} = DB.query(db, "PRAGMA integrity_check")
    end

    test "an in-memory waits table without its parent table is refused" do
      db =
        start_supervised!(
          Supervisor.child_spec({DB, path: ":memory:", name: :data_format_orphan}, id: :orphan)
        )

      :ok = DB.execute(db, "PRAGMA foreign_keys=OFF")
      :ok = DB.execute(db, "DROP TABLE pending_recognition")

      assert_raise Tightbeam.Schema.ShapeError, ~r/waits without table/, fn ->
        Tightbeam.Schema.ensure_all(db)
      end

      assert marker_count(db) == 0
    end

    test "an unmarked current definition on disk is refused and gains no marker" do
      root = Path.join(System.tmp_dir!(), "recognition-data-unmarked-#{Tightbeam.Id.uuid4()}")
      prepared = Tightbeam.GuardRuntimeFixture.prepare!(root, "schema_shape_runtime.exs")
      path = Path.join(prepared.base, "state.db")
      on_exit(fn -> File.rm_rf!(root) end)

      boot = fn ->
        DB.start_link(path: path, name: nil, guard_inputs: [], payload_root: prepared.payload)
      end

      {:ok, first} = boot.()
      :ok = Tightbeam.Schema.ensure_all(first)

      {:ok, _} =
        DB.query(first, "DELETE FROM supervision_liveness_migrations WHERE migrationId=?1", [
          @marker
        ])

      :ok = GenServer.stop(first)

      {:ok, second} = boot.()
      on_exit(fn -> await_owner_stop(second) end)

      assert_raise Tightbeam.Schema.ShapeError,
                   ~r/incompatible pending_recognition predecessor/,
                   fn -> Tightbeam.Schema.ensure_all(second) end

      assert marker_count(second) == 0
    end
  end

  describe "writing" do
    test "stores kind, facts version, source and facts, and names no module or function", %{
      db: db,
      retry: retry
    } do
      GenServer.stop(retry)

      transition = %{
        verb: "post",
        domain: "queued_turn",
        row_id: 42,
        owner_user_id: "owner",
        principal: "agent:someone",
        bindings: %{sessionKey: "agent:holder"}
      }

      {:ok, {:ok, [[version, payload]]}} =
        DB.transaction(db, fn txn ->
          Tightbeam.Recognition.record(txn, RowCommitEffects, :committed, [transition], [])
          {:ok, Txn.q(txn, "SELECT version,payload FROM pending_recognition")}
        end)

      assert version == 2

      assert JSON.decode!(payload) == %{
               "kind" => "row-commit-effects",
               "kindVersion" => 1,
               "source" => "queued_turn:42",
               "facts" => %{"transitions" => TransitionCodec.encode!([transition])}
             }

      refute payload =~ "Elixir."
    end

    test "nothing owed writes no row and returns the committed result", %{db: db} do
      assert {:ok, :committed} = DB.transaction_then(db, fn _ -> :committed end, RowCommitEffects)
      assert {:ok, :nothing_owed} = DB.transaction_then(db, fn _ -> :nothing_owed end, Script)
      assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
    end

    test "an unregistered kind or non-JSON facts roll the commit back", %{db: db} do
      assert {:error, %ArgumentError{}} =
               DB.transaction_then(
                 db,
                 fn txn ->
                   Txn.q(txn, "INSERT INTO recognized_marks VALUES('primary')")
                   %{mark: "x"}
                 end,
                 Tightbeam.RecognitionDataFormatTest
               )

      assert {:error, %ArgumentError{}} =
               DB.transaction_then(
                 db,
                 fn txn ->
                   Txn.q(txn, "INSERT INTO recognized_marks VALUES('primary')")
                   %{mark: :not_json}
                 end,
                 Script
               )

      assert {:error, %ArgumentError{}} =
               DB.transaction_then(
                 db,
                 fn txn ->
                   DB.record_row_commit(txn, %{verb: :post, domain: "queued_turn"})
                   :committed
                 end,
                 RowCommitEffects
               )

      assert {:ok, []} = DB.query(db, "SELECT mark FROM recognized_marks")
      assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
    end
  end

  describe "replay" do
    test "inline replay does the work once and settles the row with it", %{db: db} do
      assert {:ok, %{mark: "a"}} = DB.transaction_then(db, fn _ -> %{mark: "a"} end, Script)
      assert {:ok, [["a"]]} = DB.query(db, "SELECT mark FROM recognized_marks")
      assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
    end

    test "work stopped after commit is done exactly once by the retry", %{db: db, retry: retry} do
      proxy = start_supervised!({EffectRefusal, db})

      capture_log(fn ->
        assert {:ok, %{mark: "b"}} = DB.transaction_then(proxy, fn _ -> %{mark: "b"} end, Script)
      end)

      assert {:ok, []} = DB.query(db, "SELECT mark FROM recognized_marks")

      assert {:ok, [[2, 0, 0]]} =
               DB.query(db, "SELECT version,attempts,flagged FROM pending_recognition")

      retry_now(db, retry)
      retry_now(db, retry)
      assert {:ok, [["b"]]} = DB.query(db, "SELECT mark FROM recognized_marks")
      assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
    end

    test "await_fact parks the row until the fact arrives", %{db: db, retry: retry} do
      {:ok, _} = DB.query(db, "UPDATE recognition_script SET outcome='await'")
      started = System.system_time(:millisecond)
      assert {:ok, %{mark: "c"}} = DB.transaction_then(db, fn _ -> %{mark: "c"} end, Script)

      assert {:ok, [[id, next_at]]} = DB.query(db, "SELECT id,nextAt FROM pending_recognition")
      assert next_at >= started + 3 * 60 * 60_000

      assert {:ok, [[^id, "test-fact", "c"]]} =
               DB.query(db, "SELECT recognitionId,kind,scope FROM pending_recognition_waits")

      {:ok, _} = DB.query(db, "UPDATE recognition_script SET outcome='ok'")

      {:ok, :ok} =
        DB.transaction(db, &Tightbeam.Recognition.fulfill_fact_in_txn(&1, "test-fact", "c"))

      send(retry, :retry)
      :sys.get_state(retry)
      assert {:ok, [["c"], ["c"]]} = DB.query(db, "SELECT mark FROM recognized_marks")
      assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
    end

    test "defer_until moves the row to the requested time", %{db: db} do
      at = System.system_time(:millisecond) + 86_400_000
      {:ok, _} = DB.query(db, "UPDATE recognition_script SET outcome='defer',deferUntil=?1", [at])
      assert {:ok, _} = DB.transaction_then(db, fn _ -> %{mark: "d"} end, Script)
      assert {:ok, [[^at, 0]]} = DB.query(db, "SELECT nextAt,attempts FROM pending_recognition")
    end

    test "a failing replay rolls its work back and spends an attempt", %{db: db, retry: retry} do
      capture_log(fn ->
        for outcome <- ["raise", "unknown"] do
          {:ok, _} = DB.query(db, "UPDATE recognition_script SET outcome=?1", [outcome])
          assert {:ok, _} = DB.transaction_then(db, fn _ -> %{mark: outcome} end, Script)
        end

        {:ok, [[0], [0]]} = DB.query(db, "SELECT attempts FROM pending_recognition")
        retry_now(db, retry)
      end)

      assert {:ok, []} = DB.query(db, "SELECT mark FROM recognized_marks")

      assert {:ok, [[1, 0], [1, 0]]} =
               DB.query(db, "SELECT attempts,flagged FROM pending_recognition ORDER BY id")
    end

    test "malformed data spends attempts and is flagged after five", %{db: db, retry: retry} do
      insert_data_row(db, "malformed", ~s({"kind":"test-script"}))

      capture_log(fn ->
        for _ <- 1..5, do: retry_now(db, retry)
      end)

      assert {:ok, [[5, 1]]} = DB.query(db, "SELECT attempts,flagged FROM pending_recognition")
    end

    test "a kind or facts version from another build is kept without spending attempts", %{
      db: db,
      retry: retry
    } do
      insert_data_row(
        db,
        "unknown-kind",
        JSON.encode!(%{
          "kind" => "later-kind",
          "kindVersion" => 1,
          "source" => "source-a",
          "facts" => %{}
        })
      )

      insert_data_row(
        db,
        "later-version",
        JSON.encode!(%{
          "kind" => "test-script",
          "kindVersion" => 2,
          "source" => "source-b",
          "facts" => %{}
        })
      )

      started = System.system_time(:millisecond)
      before = Tightbeam.SchedulerMisses.health()

      capture_log(fn -> retry_now(db, retry) end)

      # Each deferral is counted where operators read event-path health. It
      # names why the row is kept, a registered kind and the kind version, and
      # refers to the row, an unregistered kind and the source only opaquely.
      health = Tightbeam.SchedulerMisses.health()
      assert health.by_loop.recognition - before.by_loop.recognition == 2

      kept =
        health.recent
        |> Enum.take(2)
        |> Enum.map(& &1.record_id)
        |> Enum.sort_by(&(&1 =~ "unknown-kind"))

      assert kept == [
               "#{digest("ref", "later-version")} kept: code=later-kind-version kind=test-script " <>
                 "kindVersion=2 source=#{digest("src", "source-b")}",
               "#{digest("ref", "unknown-kind")} kept: code=unknown-kind " <>
                 "kind=#{digest("kind", "later-kind")} kindVersion=1 source=#{digest("src", "source-a")}"
             ]

      assert {:ok, rows} =
               DB.query(
                 db,
                 "SELECT id,attempts,flagged,nextAt FROM pending_recognition ORDER BY id"
               )

      assert [["later-version", 0, 0, a], ["unknown-kind", 0, 0, b]] = rows
      assert a >= started + 60 * 60_000 and b >= started + 60 * 60_000
      assert {:ok, []} = DB.query(db, "SELECT mark FROM recognized_marks")
    end

    test "inline parking arms the worker for the new due time", %{db: db, retry: retry} do
      at = System.system_time(:millisecond) + 60_000
      {:ok, _} = DB.query(db, "UPDATE recognition_script SET outcome='defer',deferUntil=?1", [at])
      assert %{due_at: nil} = :sys.get_state(retry)

      assert {:ok, %{mark: "armed"}} =
               DB.transaction_then(db, fn _ -> %{mark: "armed"} end, Script)

      # No manual due time: the production worker scheduled itself from the
      # committed parking result.
      assert %{due_at: ^at, timer: timer} = :sys.get_state(retry)
      assert is_reference(timer)
    end

    test "a duplicate explicit id leaves a parked data row and its wait untouched", %{db: db} do
      {:ok, _} = DB.query(db, "UPDATE recognition_script SET outcome='await'")

      assert {:ok, %{mark: "first"}} =
               DB.transaction_then(db, fn _ -> %{mark: "first"} end, Script, id: "dup")

      {:ok, [[payload, next_at]]} =
        DB.query(db, "SELECT payload,nextAt FROM pending_recognition WHERE id='dup'")

      {:ok, _} = DB.query(db, "UPDATE recognition_script SET outcome='ok'")

      assert {:ok, %{mark: "second"}} =
               DB.transaction_then(db, fn _ -> %{mark: "second"} end, Script, id: "dup")

      assert {:ok, [["first"]]} = DB.query(db, "SELECT mark FROM recognized_marks")

      assert {:ok, [[^payload, ^next_at, 2]]} =
               DB.query(
                 db,
                 "SELECT payload,nextAt,version FROM pending_recognition WHERE id='dup'"
               )

      assert {:ok, [["dup", "test-fact", "first"]]} =
               DB.query(db, "SELECT recognitionId,kind,scope FROM pending_recognition_waits")
    end

    test "a closure submitted under a parked data row's id leaves the row and its wait", %{
      db: db
    } do
      {:ok, _} = DB.query(db, "UPDATE recognition_script SET outcome='await'")

      assert {:ok, %{mark: "data"}} =
               DB.transaction_then(db, fn _ -> %{mark: "data"} end, Script, id: "dup-data")

      {:ok, [[payload, next_at]]} =
        DB.query(db, "SELECT payload,nextAt FROM pending_recognition WHERE id='dup-data'")

      for callback <- [
            fn txn, r ->
              Txn.q(txn, "INSERT INTO recognized_marks VALUES('closure')")
              r
            end,
            fn r ->
              {:ok, _} = DB.query(db, "INSERT INTO recognized_marks VALUES('closure')")
              r
            end
          ] do
        assert {:ok, :closure} =
                 DB.transaction_then(db, fn _ -> :closure end, callback, id: "dup-data")
      end

      assert {:ok, [["data"]]} = DB.query(db, "SELECT mark FROM recognized_marks")

      assert {:ok, [[^payload, ^next_at, 2]]} =
               DB.query(
                 db,
                 "SELECT payload,nextAt,version FROM pending_recognition WHERE id='dup-data'"
               )

      assert {:ok, [["dup-data", "test-fact", "data"]]} =
               DB.query(db, "SELECT recognitionId,kind,scope FROM pending_recognition_waits")
    end

    test "a closure submitted under a pending closure row's id keeps its behaviour", %{db: db} do
      proxy = start_supervised!({EffectRefusal, db})

      capture_log(fn ->
        assert {:ok, :first} =
                 DB.transaction_then(proxy, fn _ -> :first end, fn _txn, r -> r end,
                   id: "dup-legacy"
                 )
      end)

      assert {:ok, :second} =
               DB.transaction_then(
                 db,
                 fn _ -> :second end,
                 fn txn, r ->
                   Txn.q(txn, "INSERT INTO recognized_marks VALUES('second')")
                   r
                 end,
                 id: "dup-legacy"
               )

      assert {:ok, [["second"]]} = DB.query(db, "SELECT mark FROM recognized_marks")
      assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
    end

    test "a duplicate explicit id never replays over a pending closure row", %{db: db} do
      proxy = start_supervised!({EffectRefusal, db})

      capture_log(fn ->
        assert {:ok, :closure} =
                 DB.transaction_then(
                   proxy,
                   fn _ -> :closure end,
                   fn txn, r ->
                     Txn.q(txn, "INSERT INTO recognized_marks VALUES('closure')")
                     r
                   end,
                   id: "dup-closure"
                 )
      end)

      assert {:ok, %{mark: "data"}} =
               DB.transaction_then(db, fn _ -> %{mark: "data"} end, Script, id: "dup-closure")

      assert {:ok, []} = DB.query(db, "SELECT mark FROM recognized_marks")
      assert {:ok, [[1]]} = DB.query(db, "SELECT version FROM pending_recognition")
    end

    test "format-1 rows beside data rows keep their closure behaviour", %{db: db, retry: retry} do
      data_proxy = start_supervised!(Supervisor.child_spec({EffectRefusal, db}, id: :data))
      closure_proxy = start_supervised!(Supervisor.child_spec({EffectRefusal, db}, id: :closure))

      capture_log(fn ->
        assert {:ok, %{mark: "e"}} =
                 DB.transaction_then(data_proxy, fn _ -> %{mark: "e"} end, Script)

        assert {:ok, :one} =
                 DB.transaction_then(closure_proxy, fn _ -> :one end, fn txn, :one ->
                   Txn.q(txn, "INSERT INTO recognized_marks VALUES('closure')")
                   :one
                 end)
      end)

      assert {:ok, [[1], [2]]} =
               DB.query(db, "SELECT version FROM pending_recognition ORDER BY version")

      retry_now(db, retry)

      assert {:ok, [["closure"], ["e"]]} =
               DB.query(db, "SELECT mark FROM recognized_marks ORDER BY mark")

      assert {:ok, []} = DB.query(db, "SELECT id FROM pending_recognition")
    end
  end

  defp definition(db) do
    {:ok, [[sql]]} =
      DB.query(
        db,
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='pending_recognition'"
      )

    sql
  end

  defp marker_count(db) do
    {:ok, [[count]]} =
      DB.query(
        db,
        "SELECT COUNT(*) FROM supervision_liveness_migrations WHERE migrationId=?1",
        [@marker]
      )

    count
  end

  defp insert_raw(db, id, version) do
    DB.query(
      db,
      "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES(?1,?2,'{}',9999999999999)",
      [id, version]
    )
  end

  # An opaque reference as diagnostics write it, computed here rather than by
  # the module under test.
  defp digest(prefix, value),
    do:
      "#{prefix}:" <>
        binary_part(Base.encode16(:crypto.hash(:sha256, value), case: :lower), 0, 16)

  defp insert_data_row(db, id, payload) do
    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES(?1,2,?2,0)",
        [id, {:blob, payload}]
      )
  end

  defp retry_now(db, retry) do
    :ok = DB.execute(db, "UPDATE pending_recognition SET nextAt=0 WHERE flagged=0")
    send(retry, :retry)
    :sys.get_state(retry)
  end

  # The owner is linked to the test process, so the test's exit stops it in
  # order (checkpoint and close). Wait for that stop instead of starting a
  # second one that would race it.
  defp await_owner_stop(owner) do
    ref = Process.monitor(owner)
    assert_receive {:DOWN, ^ref, :process, ^owner, _reason}, 30_000
  end
end
