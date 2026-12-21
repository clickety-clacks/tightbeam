defmodule Tightbeam.RecognitionFailureRecordTest do
  # A follow-up attempt that fails keeps its cause: each committed attempt is
  # logged with the row's id, kind, an opaque reference to its source and the
  # attempt number, plus the failure's class and code, and the row's last
  # failure is stored beside it, so a flagged row says why without the logs.
  # Nothing free-form is kept.
  use Tightbeam.TestCase, async: false

  alias Tightbeam.DB
  alias Tightbeam.DB.Txn
  alias Tightbeam.Recognition
  alias Tightbeam.Recognition.Failure
  alias Tightbeam.RecognitionScriptKind, as: Script
  alias Tightbeam.Schema.UpgradePlan

  @secret "secret-token-7f3a9c"

  # Rows are written out of the retry worker's reach. A committed row arms the
  # worker for its due time, so a row written due could be replayed before the
  # test finishes setting it up, or before `retry_now/1` runs the one pass the
  # test asserts on. `retry_now/1` makes every unflagged row due in that pass.
  @parked 9_999_999_999_999

  defmodule LogTap do
    @moduledoc false
    # An Erlang logger handler runs in the process that logs, so a line the
    # retry worker logs has reached the test before the worker's pass ends.
    def log(%{msg: msg}, %{config: %{pid: pid}}), do: send(pid, {:logged, text(msg)})

    defp text({:string, chardata}), do: IO.chardata_to_string(chardata)
    defp text({:report, report}), do: inspect(report)
    defp text({format, args}), do: :io_lib.format(format, args) |> IO.chardata_to_string()
  end

  setup do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = DB.execute(db, Script.schema())
    handler = :"recognition_failure_tap_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(handler, LogTap, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(handler) end)
    %{db: db, retry: :sys.get_state(db).retry}
  end

  test "a data row failing five times keeps the cause of each attempt and the flagging one",
       ctx do
    {:ok, _} = DB.query(ctx.db, "UPDATE recognition_script SET outcome='raise'")
    id = owe_data(ctx, "flagged-data")
    source = Failure.digest("src", ~s(test:"flagged-data"))
    code = Failure.digest("msg", "scripted replay failure")

    for attempt <- 1..5 do
      retry_now(ctx)
      flagged = if attempt == 5, do: 1, else: 0

      assert [[^attempt, ^flagged]] = row(ctx, id)
      assert [[^attempt, "test-script", ^source, "RuntimeError", ^code]] = failure(ctx, id)

      assert_logged(
        "pending recognition failed; id=#{ref(id)} kind=test-script source=#{source} " <>
          "attempt=#{attempt} flagged=#{flagged} class=RuntimeError code=#{code}"
      )
    end
  end

  test "a closure row failing five times keeps the cause of each attempt and the flagging one",
       ctx do
    id = owe_closure(ctx, fn _txn, _result -> exit(:timeout) end)

    for attempt <- 1..5 do
      retry_now(ctx)
      flagged = if attempt == 5, do: 1, else: 0

      assert [[^attempt, ^flagged]] = row(ctx, id)

      assert [
               [
                 ^attempt,
                 "closure:Tightbeam.RecognitionFailureRecordTest",
                 nil,
                 "recognition",
                 "callback-exit:timeout"
               ]
             ] = failure(ctx, id)

      assert_logged(
        "pending recognition failed; id=#{ref(id)} kind=closure:Tightbeam.RecognitionFailureRecordTest " <>
          "source=none attempt=#{attempt} flagged=#{flagged} class=recognition code=callback-exit:timeout"
      )
    end
  end

  test "each cause is told apart", ctx do
    cases = [
      {fn _txn, _result -> raise ArgumentError, "bad" end, "ArgumentError",
       Failure.digest("msg", "bad")},
      {fn _txn, _result -> raise ArgumentError, "worse" end, "ArgumentError",
       Failure.digest("msg", "worse")},
      {fn _txn, _result -> throw(:stop) end, "recognition", "callback-throw:stop"},
      {fn _txn, _result -> {:error, :not_found} end, "recognition", "returned-error:not_found"},
      {fn txn, _result -> Txn.q(txn, "INSERT INTO missing_table VALUES(1)") end, "MatchError",
       "no-such-table"},
      # Refusals without a fixed SQLite phrase stay distinct, by digest.
      {fn _txn, _result -> raise Tightbeam.DB.Error, message: "refusal one" end,
       "Tightbeam.DB.Error", Failure.digest("msg", "refusal one")},
      {fn _txn, _result -> raise Tightbeam.DB.Error, message: "refusal two" end,
       "Tightbeam.DB.Error", Failure.digest("msg", "refusal two")},
      {fn _txn, _result -> {:ok, _} = Enum.random([{:error, "match one"}]) end, "MatchError",
       Failure.digest("msg", Exception.message(%MatchError{term: {:error, "match one"}}))},
      {fn _txn, _result -> {:ok, _} = Enum.random([{:error, "match two"}]) end, "MatchError",
       Failure.digest("msg", Exception.message(%MatchError{term: {:error, "match two"}}))},
      # The fixed causes a filing remedy raises are named, without the
      # request they name.
      {fn _txn, _result ->
         raise "filing remedy review has a settled episode without producer identity"
       end, "RuntimeError", "remedy-settled-without-producer"},
      {fn _txn, _result -> raise "filing remedy review for dr_1 failed: refused" end,
       "RuntimeError", "remedy-dispatch-failed"}
    ]

    for {callback, class, code} <- cases do
      id = owe_closure(ctx, callback)
      retry_now(ctx)
      assert [[1, _kind, nil, ^class, ^code]] = failure(ctx, id)
      {:ok, _} = DB.query(ctx.db, "DELETE FROM pending_recognition WHERE id=?1", [id])
    end

    codes = Enum.map(cases, &elem(&1, 2))
    assert length(Enum.uniq(codes)) == length(codes)
  end

  test "a payload that is not bytes is malformed data and does not stop the pass", ctx do
    # SQLite stores an integer in the payload column as an integer.
    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES('not-bytes',2,42,#{@parked})"
      )

    other = owe_data(ctx, "after-not-bytes")
    started = System.system_time(:millisecond)
    retry_now(ctx)

    assert [[1, nil, nil, "recognition", "malformed-data"]] = failure(ctx, "not-bytes")

    assert {:ok, [[1, 0, next_at]]} =
             DB.query(
               ctx.db,
               "SELECT attempts,flagged,nextAt FROM pending_recognition WHERE id='not-bytes'"
             )

    assert next_at >= started + 1_000

    # The other due row was still carried out in the same pass.
    assert row(ctx, other) == []

    assert {:ok, [["after-not-bytes"]]} =
             DB.query(ctx.db, "SELECT mark FROM recognized_marks")
  end

  # Only a normal exit reaches this report: an abnormal exit of the linked task
  # stops the worker first, as it did before this record existed.
  test "a closure whose process ends normally without replying is not reported as a timeout",
       ctx do
    id = owe_closure(ctx, fn _db, _id, _result -> Process.exit(self(), :normal) end)
    retry_now(ctx)
    assert [[1, _kind, nil, "recognition", "task-exit:normal"]] = failure(ctx, id)
  end

  describe "a handler run outside a transaction" do
    test "ending normally without replying is not reported as a timeout", ctx do
      {:ok, _} = DB.query(ctx.db, "UPDATE recognition_script SET outcome='exit-normal'")
      id = owe_run(ctx, "run-exit")
      source = Failure.digest("src", ~s(test-run:"run-exit"))
      retry_now(ctx)

      assert [[1, "test-script-run", ^source, "recognition", "task-exit:normal"]] =
               failure(ctx, id)

      assert_logged(
        "pending recognition failed; id=#{ref(id)} kind=test-script-run source=#{source} " <>
          "attempt=1 flagged=0 class=recognition code=task-exit:normal"
      )
    end

    test "returning an unexpected outcome keeps its tag and none of its value", ctx do
      secret = @secret
      {:ok, _} = DB.query(ctx.db, "UPDATE recognition_script SET outcome='unknown-facts'")
      id = owe_run(ctx, secret)
      source = Failure.digest("src", ~s(test-run:"#{secret}"))
      retry_now(ctx)

      assert [[1, "test-script-run", ^source, "recognition", "unknown-outcome:error"]] =
               failure(ctx, id)

      log = logged()

      assert log =~
               "pending recognition failed; id=#{ref(id)} kind=test-script-run source=#{source} " <>
                 "attempt=1 flagged=0 class=recognition code=unknown-outcome:error"

      refute log =~ secret
      {:ok, rows} = DB.query(ctx.db, "SELECT * FROM pending_recognition_failures")
      refute inspect(rows) =~ secret
    end

    test "outlasting the deadline is still reported as a deadline", ctx do
      previous = Application.fetch_env(:tightbeam, :db_call_timeout_ms)
      Application.put_env(:tightbeam, :db_call_timeout_ms, 1_000)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:tightbeam, :db_call_timeout_ms, value)
          :error -> Application.delete_env(:tightbeam, :db_call_timeout_ms)
        end
      end)

      {:ok, _} = DB.query(ctx.db, "UPDATE recognition_script SET outcome='hang'")
      id = owe_run(ctx, "run-hang")
      retry_now(ctx)

      assert [[1, "test-script-run", _source, "Tightbeam.DB.DeadlineExceeded", _code]] =
               failure(ctx, id)
    end
  end

  test "a closure from a changed build says so", ctx do
    # The valid closure is immediately due. Stop automatic replay before it
    # exists, so the worker cannot finish it before we install the stale payload.
    :ok = GenServer.stop(ctx.retry)
    parent = self()

    id =
      owe_closure(ctx, fn _txn, result ->
        send(parent, :changed_build_callback_ran)
        result
      end)

    # The stored checksum no longer matches the installed module.
    {:ok, [[payload]]} =
      DB.query(ctx.db, "SELECT payload FROM pending_recognition WHERE id=?1", [id])

    {module, _md5, callback, result, transitions, deliveries?} = :erlang.binary_to_term(payload)
    stale = :erlang.term_to_binary({module, "stale", callback, result, transitions, deliveries?})

    {:ok, _} =
      DB.query(ctx.db, "UPDATE pending_recognition SET payload=?2 WHERE id=?1", [
        id,
        {:blob, stale}
      ])

    assert [[0, 0]] = row(ctx, id)
    assert failure(ctx, id) == []

    assert {:ok, [[1, ^stale, 0]]} =
             DB.query(
               ctx.db,
               "SELECT version,payload,attempts FROM pending_recognition WHERE id=?1",
               [id]
             )

    # Run the actual attempt without the worker's wall-clock pass budget.
    assert {:ok, _} = Tightbeam.RecognitionFailureAttempt.retry_one(ctx.db, id, 1, stale, 0)
    assert [[1, 0]] = row(ctx, id)

    assert [
             [
               1,
               "closure:Tightbeam.RecognitionFailureRecordTest",
               nil,
               "recognition",
               "build-changed"
             ]
           ] =
             failure(ctx, id)

    refute_received :changed_build_callback_ran

    assert_logged(
      "pending recognition failed; id=#{ref(id)} kind=closure:Tightbeam.RecognitionFailureRecordTest " <>
        "source=none attempt=1 flagged=0 class=recognition code=build-changed"
    )
  end

  test "undecodable data is recorded as such, whether its shape or its syntax is wrong", ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES('bad-shape',2,'{\"kind\":1}',#{@parked}), ('bad-syntax',2,'{not json',#{@parked})"
      )

    retry_now(ctx)
    assert [[1, nil, nil, "recognition", "malformed-data"]] = failure(ctx, "bad-shape")
    assert [[1, nil, nil, "recognition", "malformed-data"]] = failure(ctx, "bad-syntax")
  end

  test "a refused failure record leaves the attempt uncounted and claims no flag", ctx do
    {:ok, _} = DB.query(ctx.db, "UPDATE recognition_script SET outcome='raise'")
    id = owe_data(ctx, "unrecorded")
    {:ok, _} = DB.query(ctx.db, "UPDATE pending_recognition SET attempts=4 WHERE id=?1", [id])

    :ok =
      DB.execute(
        ctx.db,
        "CREATE TEMP TRIGGER refuse_record BEFORE INSERT ON pending_recognition_failures " <>
          "BEGIN SELECT RAISE(ABORT, 'refused'); END"
      )

    retry_now(ctx)

    assert [[4, 0]] = row(ctx, id)
    assert failure(ctx, id) == []
    log = logged()

    assert log =~
             "pending recognition failed and the attempt was not recorded; id=#{ref(id)} " <>
               "kind=test-script source=#{Failure.digest("src", ~s(test:"unrecorded"))} attempt=5 " <>
               "class=RuntimeError code=#{Failure.digest("msg", "scripted replay failure")} " <>
               "recordClass=Tightbeam.DB.Error recordCode=msg:"

    refute log =~ "flagged=1"
    refute log =~ "refused"
  end

  test "a failure that carries the row's data keeps none of it", ctx do
    secret = @secret

    closures = [
      fn _txn, _result -> raise "refused #{secret}" end,
      fn _txn, _result -> throw({:refused, secret}) end,
      fn _txn, _result -> exit({:shutdown, secret}) end,
      fn _txn, _result -> exit(String.to_atom(secret)) end,
      fn _txn, _result -> {:error, secret} end
    ]

    ids = Enum.map(closures, &owe_closure(ctx, &1))

    # A row id that is not of a shape this build generates.
    {:ok, %Recognition.Pending{id: odd_id}} =
      DB.transaction(
        ctx.db,
        &Recognition.record(&1, fn _txn, _r -> raise "x" end, :owed, [],
          id: "row-#{secret}",
          next_at: @parked
        )
      )

    # A caller-supplied id shaped like a generated one, with the secret as its
    # prefix.
    {:ok, %Recognition.Pending{id: shaped_id}} =
      DB.transaction(
        ctx.db,
        &Recognition.record(&1, fn _txn, _r -> raise "x" end, :owed, [],
          id: "#{secret}:0123456789abcdef0123456789abcdef",
          next_at: @parked
        )
      )

    # Caller-supplied ids of each shape this build generates itself. A supplied
    # id is not told apart from a generated one by its spelling.
    uuid_id = "0f1e2d3c-4b5a-4968-8776-655443322110"
    remedy_id = "filing-remedy:" <> String.duplicate("0123456789abcdef", 4)

    for id <- [uuid_id, remedy_id] do
      {:ok, %Recognition.Pending{id: ^id}} =
        DB.transaction(
          ctx.db,
          &Recognition.record(&1, fn _txn, _r -> raise "x" end, :owed, [],
            id: id,
            next_at: @parked
          )
        )
    end

    # Data rows whose source and facts both carry the secret.
    data_ids =
      for outcome <- ["raise-facts", "exit-facts"] do
        {:ok, _} = DB.query(ctx.db, "UPDATE recognition_script SET outcome=?1", [outcome])
        id = owe_data(ctx, secret)

        {:ok, [[payload]]} =
          DB.query(ctx.db, "SELECT payload FROM pending_recognition WHERE id=?1", [id])

        assert payload =~ ~s("source":"test:\\"#{secret}\\"")
        retry_now(ctx)
        id
      end

    for id <- ids ++ [odd_id, shaped_id, uuid_id, remedy_id | data_ids],
        do: assert([[_attempt | _]] = failure(ctx, id))

    # Every stored diagnostic column; the row's own id is the key, not a copy.
    assert {:ok, rows} =
             DB.query(
               ctx.db,
               "SELECT attempt,kind,sourceRef,errorClass,errorCode,failedAt FROM pending_recognition_failures"
             )

    assert length(rows) == 11
    refute inspect(rows) =~ secret
    log = logged()

    for id <- [odd_id, shaped_id, uuid_id, remedy_id] do
      assert log =~ "id=#{ref(id)} "
      refute log =~ id
    end

    refute log =~ secret
  end

  describe "row-commit-effects rows that cannot carry out their work" do
    defp insert_row(ctx, id, version, facts) do
      payload =
        JSON.encode!(%{
          "kind" => "row-commit-effects",
          "kindVersion" => version,
          "source" => "fixture",
          "facts" => facts
        })

      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES(?1,2,?2,?3)",
          [id, {:blob, payload}, @parked]
        )
    end

    test "a version-1 row keeps its handler, whatever else its facts carry", ctx do
      insert_row(ctx, "v1-row", 1, %{
        "transitions" => [],
        "unbuildable" => %{"class" => "RuntimeError", "code" => "msg:0"}
      })

      retry_now(ctx)
      assert {:ok, []} = DB.query(ctx.db, "SELECT id FROM pending_recognition")
      assert failure(ctx, "v1-row") == []
    end

    test "a stored cause reaches diagnostics only as words the failure description writes",
         ctx do
      secret = @secret
      digest = "msg:0123456789abcdef"

      for {id, class, code} <- [
            {"unknown-class", "Secret_#{String.replace(secret, "-", "_")}", digest},
            {"unknown-code", "CaseClauseError", secret},
            {"genuine", "CaseClauseError", digest},
            # Known words in a sequence no writer produces.
            {"invalid-sequence", "CaseClauseError", "constraint-unique:timeout:binary"},
            # A fixed code with the tag of its cause, as the worker writes it.
            {"compound", "CaseClauseError", "callback-exit:timeout"}
          ] do
        insert_row(ctx, id, 2, %{"unbuildable" => %{"class" => class, "code" => code}})
      end

      # One pass per row, with only that row due: a row already attempted is
      # never in a later pass.
      for id <- ~w(unknown-class unknown-code genuine invalid-sequence compound),
          do: retry_only(ctx, id)

      codes =
        Map.new(~w(unknown-class unknown-code genuine invalid-sequence compound), fn id ->
          [[1, "row-commit-effects", _source, "recognition", code]] = failure(ctx, id)
          {id, code}
        end)

      assert codes == %{
               "unknown-class" => "unbuildable:unknown:#{digest}",
               "unknown-code" => "unbuildable:CaseClauseError",
               "genuine" => "unbuildable:CaseClauseError:#{digest}",
               "invalid-sequence" => "unbuildable:CaseClauseError",
               "compound" => "unbuildable:CaseClauseError:callback-exit:timeout"
             }

      {:ok, rows} = DB.query(ctx.db, "SELECT * FROM pending_recognition_failures")
      refute inspect(rows) =~ String.replace(secret, "-", "_")
      refute inspect(rows) =~ secret
      log = logged()
      assert log =~ "code=unbuildable:CaseClauseError:callback-exit:timeout"

      assert log =~ "code=unbuildable:CaseClauseError\n" or
               log =~ "code=unbuildable:CaseClauseError "

      refute log =~ "constraint-unique:timeout:binary"
      refute inspect(rows) =~ "constraint-unique:timeout:binary"
      refute log =~ secret
      refute log =~ String.replace(secret, "-", "_")
    end
  end

  test "the failure record goes with its row", ctx do
    {:ok, _} = DB.query(ctx.db, "UPDATE recognition_script SET outcome='raise'")
    id = owe_data(ctx, "deleted")
    retry_now(ctx)
    assert [[1 | _]] = failure(ctx, id)

    # Any build that deletes the row, including one that predates the record.
    {:ok, _} = DB.query(ctx.db, "DELETE FROM pending_recognition WHERE id=?1", [id])
    assert failure(ctx, id) == []
  end

  describe "schema" do
    @marker "pending-recognition-failures/v1"
    @failure_table "SELECT name FROM sqlite_master WHERE name='pending_recognition_failures'"

    test "a database from before the record gains it once, and a second boot keeps it" do
      {root, boot} = file_database("upgrade")
      on_exit(fn -> File.rm_rf!(root) end)

      # The previous release's shape: everything except the failure record.
      {:ok, first} = boot.()
      :ok = Tightbeam.Schema.ensure_all(first)
      :ok = DB.execute(first, "DROP TABLE pending_recognition_failures")

      {:ok, _} =
        DB.query(first, "DELETE FROM supervision_liveness_migrations WHERE migrationId=?1", [
          @marker
        ])

      {:ok, [[stamp]]} = DB.query(first, "SELECT group_concat(shape) FROM schema_stamp")
      :ok = GenServer.stop(first)

      {:ok, second} = boot.()
      :ok = Tightbeam.Schema.ensure_all(second)
      assert marker_count(second) == 1
      assert failure_definition(second) =~ "FOREIGN KEY (recognitionId)"
      # No global admission stamp changes.
      assert {:ok, [[^stamp]]} = DB.query(second, "SELECT group_concat(shape) FROM schema_stamp")
      definition = failure_definition(second)
      :ok = GenServer.stop(second)

      {:ok, third} = boot.()
      on_exit(fn -> await_owner_stop(third) end)
      :ok = Tightbeam.Schema.ensure_all(third)
      assert marker_count(third) == 1
      assert failure_definition(third) == definition
    end

    test "the record is a registered recognition step after the data format" do
      assert [
               %{id: :pending_recognition_data_format},
               %{
                 id: :pending_recognition_failures,
                 domain: :pending_recognition,
                 predecessor: "pending-recognition-data-format/v1",
                 target: @marker
               }
             ] = Tightbeam.Schema.recognition_data_format_upgrades()
    end

    @tag :tmp_dir
    test "the shipped 0.1.17 release database gains the record on upgrade", %{tmp_dir: tmp} do
      db = restore_release(tmp, "0.1.17+5741.sql")
      assert marker_count(db) == 0
      assert {:ok, []} = DB.query(db, @failure_table)

      :ok = Tightbeam.Schema.ensure_all(db)
      assert marker_count(db) == 1
      definition = failure_definition(db)
      assert definition =~ "REFERENCES pending_recognition(id) ON DELETE CASCADE"

      # A failure record on the upgraded release's own recognition table goes
      # with its row.
      {:ok, %Recognition.Pending{id: id}} =
        DB.transaction(db, &Recognition.record(&1, fn _txn, r -> r end, :owed, [], []))

      {:ok, _} =
        DB.query(
          db,
          "INSERT INTO pending_recognition_failures VALUES(?1,1,NULL,NULL,'RuntimeError',NULL,0)",
          [id]
        )

      assert [[1, nil, nil, "RuntimeError", nil]] = failure(%{db: db}, id)
      {:ok, _} = DB.query(db, "DELETE FROM pending_recognition WHERE id=?1", [id])
      assert failure(%{db: db}, id) == []

      # Booting the upgraded database again changes nothing.
      :ok = Tightbeam.Schema.ensure_all(db)
      assert marker_count(db) == 1
      assert failure_definition(db) == definition
    end

    test "a record table without its marker is refused" do
      {root, boot} = file_database("unmarked")
      on_exit(fn -> File.rm_rf!(root) end)

      {:ok, first} = boot.()
      :ok = Tightbeam.Schema.ensure_all(first)

      {:ok, _} =
        DB.query(first, "DELETE FROM supervision_liveness_migrations WHERE migrationId=?1", [
          @marker
        ])

      :ok = GenServer.stop(first)

      {:ok, second} = boot.()
      on_exit(fn -> await_owner_stop(second) end)

      # The read-only plan refuses the same shape boot refuses.
      assert_raise Tightbeam.Schema.ShapeError,
                   ~r/incompatible pending_recognition_failures/,
                   fn -> UpgradePlan.snapshot(second) end

      assert_raise Tightbeam.Schema.ShapeError,
                   ~r/incompatible pending_recognition_failures/,
                   fn -> Tightbeam.Schema.ensure_all(second) end

      assert marker_count(second) == 0
    end

    test "a marker without its record table is refused" do
      {root, boot} = file_database("missing")
      on_exit(fn -> File.rm_rf!(root) end)

      {:ok, first} = boot.()
      :ok = Tightbeam.Schema.ensure_all(first)
      :ok = DB.execute(first, "DROP TABLE pending_recognition_failures")
      :ok = GenServer.stop(first)

      {:ok, second} = boot.()
      on_exit(fn -> await_owner_stop(second) end)

      assert_raise Tightbeam.Schema.ShapeError,
                   ~r/incompatible pending_recognition_failures/,
                   fn -> UpgradePlan.snapshot(second) end

      assert_raise Tightbeam.Schema.ShapeError,
                   ~r/incompatible pending_recognition_failures/,
                   fn -> Tightbeam.Schema.ensure_all(second) end
    end

    # A historical schema loaded into an in-memory database replaces the table
    # its connection created. Upgrading it creates the table, so a copy written
    # to disk afterwards carries the table and its marker together.
    test "an in-memory database without the record or its marker gains both" do
      db = start_supervised!({DB, path: ":memory:", name: nil}, id: :historical_in_memory)
      :ok = Tightbeam.Schema.ensure_all(db)
      definition = failure_definition(db)
      :ok = DB.execute(db, "DROP TABLE pending_recognition_failures")

      {:ok, _} =
        DB.query(db, "DELETE FROM supervision_liveness_migrations WHERE migrationId=?1", [@marker])

      assert {:ok, []} = DB.query(db, @failure_table)
      :ok = Tightbeam.Schema.ensure_all(db)
      assert marker_count(db) == 1
      assert failure_definition(db) == definition
    end
  end

  # A database restored from a shipped release, opened by this build the way
  # an upgrade admits it.
  defp restore_release(tmp, fixture) do
    %{base: base, payload: payload} =
      Tightbeam.GuardRuntimeFixture.prepare!(tmp, "release_upgrade_boot.exs")

    File.mkdir_p!(base)
    path = Path.join(base, "state.db")
    dump = Path.join([__DIR__, "fixtures/releases", fixture])
    assert {"", 0} = System.cmd("sqlite3", ["-batch", "-bail", path, ".read \"#{dump}\""])

    assert {stamp, 0} =
             System.cmd("sqlite3", ["-batch", "-bail", path, "SELECT shape FROM schema_stamp"])

    %{identity: target} =
      Tightbeam.LiveBaseAdmission.prepare!(base <> "-unpopulated", payload_root: payload)

    transition =
      JSON.encode!(%{
        "base" => Tightbeam.LiveBaseAdmission.canonical!(base),
        "source" => "unmarked",
        "target" => target,
        "expectedSchema" => String.trim(stamp)
      })

    start_supervised!(
      {DB, path: path, name: nil, payload_root: payload, guard_inputs: [transition: transition]},
      id: :release_database
    )
  end

  defp file_database(name) do
    root = Path.join(System.tmp_dir!(), "recognition-failures-#{name}-#{Tightbeam.Id.uuid4()}")
    prepared = Tightbeam.GuardRuntimeFixture.prepare!(root, "schema_shape_runtime.exs")
    path = Path.join(prepared.base, "state.db")

    {root,
     fn ->
       DB.start_link(path: path, name: nil, guard_inputs: [], payload_root: prepared.payload)
     end}
  end

  defp owe_data(ctx, mark) do
    {:ok, %Recognition.Pending{id: id}} =
      DB.transaction(ctx.db, fn txn ->
        Recognition.record(txn, Script, %{mark: mark}, [], next_at: @parked)
      end)

    id
  end

  defp owe_run(ctx, mark) do
    {:ok, %Recognition.Pending{id: id}} =
      DB.transaction(ctx.db, fn txn ->
        Recognition.record(txn, Tightbeam.RecognitionScriptRunKind, %{mark: mark}, [],
          next_at: @parked
        )
      end)

    id
  end

  defp owe_closure(ctx, callback) do
    {:ok, %Recognition.Pending{id: id}} =
      DB.transaction(ctx.db, &Recognition.record(&1, callback, :owed, [], next_at: @parked))

    id
  end

  # Run every unflagged row once, in the worker, and wait for the pass to end.
  defp retry_now(ctx) do
    :ok = DB.execute(ctx.db, "UPDATE pending_recognition SET nextAt=0 WHERE flagged=0")
    pass(ctx)
  end

  # Run one row once, then keep it out of every later pass.
  defp retry_only(ctx, id) do
    :ok = DB.execute(ctx.db, "UPDATE pending_recognition SET nextAt=0 WHERE id='#{id}'")
    pass(ctx)
    :ok = DB.execute(ctx.db, "UPDATE pending_recognition SET nextAt=#{@parked} WHERE id='#{id}'")
  end

  # The worker's own retry pass and the disarming of the timer it arms after
  # it (a second away for a first failure), as one step inside the worker. No
  # pass of the worker's own can run in between, however long the test waits
  # before or after.
  defp pass(ctx) do
    :sys.replace_state(
      ctx.retry,
      fn state ->
        {:noreply, %{timer: timer} = state} = Recognition.handle_info(:retry, state)
        if timer, do: Process.cancel_timer(timer)
        %{state | timer: nil, due_at: nil}
      end,
      30_000
    )

    :ok
  end

  # The opaque reference a log line carries for a row id, computed here rather
  # than by the module under test.
  defp ref(id),
    do: "ref:" <> binary_part(Base.encode16(:crypto.hash(:sha256, id), case: :lower), 0, 16)

  defp row(ctx, id) do
    {:ok, rows} =
      DB.query(ctx.db, "SELECT attempts,flagged FROM pending_recognition WHERE id=?1", [id])

    rows
  end

  defp failure(ctx, id) do
    {:ok, rows} =
      DB.query(
        ctx.db,
        "SELECT attempt,kind,sourceRef,errorClass,errorCode FROM pending_recognition_failures WHERE recognitionId=?1",
        [id]
      )

    rows
  end

  defp assert_logged(line) do
    assert logged() =~ line
  end

  defp logged(acc \\ []) do
    receive do
      {:logged, text} -> logged([text | acc])
    after
      0 -> acc |> Enum.reverse() |> Enum.join("\n")
    end
  end

  defp marker_count(db) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM supervision_liveness_migrations WHERE migrationId=?1", [
        @marker
      ])

    count
  end

  defp failure_definition(db) do
    {:ok, [[sql]]} =
      DB.query(
        db,
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='pending_recognition_failures'"
      )

    sql
  end

  # The owner is linked to the test process, so the test's exit stops it in
  # order (checkpoint and close). Wait for that stop instead of starting a
  # second one that would race it.
  defp await_owner_stop(owner) do
    ref = Process.monitor(owner)
    assert_receive {:DOWN, ^ref, :process, ^owner, _reason}, 30_000
  end
end
