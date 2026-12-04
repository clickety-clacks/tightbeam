defmodule Tightbeam.ArtifactLifecycleFirehoseTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{Artifacts, DB, Model, Org, Placement, Schema, StateResources, WorkspaceCleanup}
  alias Tightbeam.Firehose.Hub

  setup do
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})
    db = :"artifact_al_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('carla',0,1)")

    Org.create(db, %{
      session_key: "al_owner",
      display_name: "AL",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: Placement.local_host_name(),
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    :ok =
      DB.execute(
        db,
        "INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt) VALUES ('wi_al','AL','carla','carla',1)"
      )

    start_supervised!({Hub, name: Hub})
    :ok = Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: false})

    base =
      Path.join(System.tmp_dir!(), "artifact-al-review-#{System.unique_integer([:positive])}")

    config = %{
      db: db,
      base_dir: base,
      workspace_archive_reserve_bytes: 0,
      workspace_archive_reserve_percent: 0,
      workspace_cleanup_runner: &WorkspaceCleanup.system_runner/3
    }

    work = Placement.workdir_path(config, Org.get(db, "al_owner"))
    File.mkdir_p!(work)
    on_exit(fn -> File.rm_rf(base) end)
    %{db: db, work: work, config: config}
  end

  test "AL11 concurrent cleanup kicks commit one custody change", ctx do
    path = Path.join(ctx.work, "result.md")
    File.write!(path, "custody bytes")
    row = record(ctx.db, path)
    assert_receive {:firehose_notice, %{"class" => "artifact.recorded"}}
    :ok = Hub.delivered(Hub, self())

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE artifact_version_floors SET rowVersion=40 WHERE artifactId=?1",
               [row.artifact_id]
             )

    clock_key = {Artifacts, :test_clock}
    assert {:ok, nil} = DB.transaction(ctx.db, fn _ -> Process.put(clock_key, 700) end)

    on_exit(fn ->
      if Process.whereis(ctx.db),
        do: DB.transaction(ctx.db, fn _ -> Process.delete(clock_key) end)
    end)

    retire_artifact_owner(ctx.db)
    worker = start_supervised!({WorkspaceCleanup, config: ctx.config})
    kicks = for _ <- 1..2, do: Task.async(&WorkspaceCleanup.kick/0)
    assert Enum.map(kicks, &Task.await/1) == [:ok, :ok]
    :sys.get_state(worker)
    assert %{cleanup: "completed", attempts: 1} = WorkspaceCleanup.status(ctx.db, "al_owner")

    canonical =
      StateResources.query_artifact(ctx.db, row.artifact_id) |> StateResources.artifact()

    assert canonical["rowVersion"] == 41
    assert canonical["updatedAt"] == 700
    assert canonical["state"] == "archived"
    assert File.read!(canonical["home"]) == "custody bytes"
    assert_receive {:firehose_notice, %{"class" => "artifact.archived", "payload" => ^canonical}}
    :ok = Hub.delivered(Hub, self())
    refute_receive {:firehose_notice, _}
    assert :ok = WorkspaceCleanup.kick()
    :sys.get_state(worker)
    assert %{cleanup: "completed", attempts: 1} = WorkspaceCleanup.status(ctx.db, "al_owner")
    refute File.exists?(ctx.work)

    assert StateResources.artifact(StateResources.query_artifact(ctx.db, row.artifact_id)) ==
             canonical

    assert {:ok, 700} = DB.transaction(ctx.db, fn _ -> Process.put(clock_key, 600) end)
    assert Artifacts.release(ctx.db, row.artifact_id).updated_at == 600
    assert_receive {:firehose_notice, %{"class" => "artifact.released", "payload" => released}}
    assert released["rowVersion"] == 42
    assert released["updatedAt"] == 600
    assert {:ok, 600} = DB.transaction(ctx.db, fn _ -> Process.delete(clock_key) end)
    assert {:ok, nil} = DB.transaction(ctx.db, fn _ -> Process.get(clock_key) end)
  end

  test "test clock is process-local and cleanup restores actual clock fallback", ctx do
    key = {Artifacts, :test_clock}

    tasks =
      for time <- [700, 600] do
        Task.async(fn ->
          Process.put(key, time)

          try do
            row = record(ctx.db, "lab1:/tmp/clock-#{time}")
            assert row.created_at == time
            row
          after
            Process.delete(key)
          end
        end)
      end

    assert tasks |> Enum.map(&Task.await/1) |> Enum.map(& &1.created_at) |> Enum.sort() == [
             600,
             700
           ]

    assert Process.get(key) == nil
    before = System.system_time(:millisecond)
    row = record(ctx.db, "lab1:/tmp/default-clock")
    assert row.created_at >= before
    assert row.created_at <= System.system_time(:millisecond)
    assert {:ok, nil} = DB.transaction(ctx.db, fn _ -> Process.get(key) end)
  end

  test "AL10 final batch failure rolls back prior row and floor writes and all handoffs", ctx do
    files = %{"result.md" => "retained filesystem effect", "second.md" => "second result"}

    rows =
      for {name, bytes} <- files do
        path = Path.join(ctx.work, name)
        File.write!(path, bytes)
        record(ctx.db, path)
      end

    retire_artifact_owner(ctx.db)

    for _ <- rows do
      assert_receive {:firehose_notice, %{"class" => "artifact.recorded"}}
      :ok = Hub.delivered(Hub, self())
    end

    [first_id, second_id] = Enum.map(rows, & &1.artifact_id)
    before = Enum.map(rows, &StateResources.query_artifact(ctx.db, &1.artifact_id))

    :ok =
      DB.execute(
        ctx.db,
        """
        CREATE TRIGGER fail_last_artifact BEFORE UPDATE OF state ON artifacts
        WHEN NEW.artifactId IN ('#{first_id}', '#{second_id}')
          AND NEW.state = 'archived'
          AND EXISTS (
            SELECT 1 FROM artifacts
            WHERE artifactId IN ('#{first_id}', '#{second_id}')
              AND artifactId != NEW.artifactId AND state = 'archived'
          )
        BEGIN
          SELECT RAISE(ABORT, 'final artifact failure');
        END
        """
      )

    assert %{status: "incomplete", blockers: [%{reason: "cleanup_failed", detail: detail}]} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, "al_owner")

    assert detail =~ "final artifact failure"
    assert Enum.map(rows, &StateResources.query_artifact(ctx.db, &1.artifact_id)) == before
    refute_receive {:firehose_notice, _}

    assert %{cleanup: "blocked", archive_path: destination} =
             WorkspaceCleanup.status(ctx.db, "al_owner")

    refute File.exists?(ctx.work)

    for {name, bytes} <- files do
      assert File.read!(Path.join(destination, name)) == bytes
    end

    :ok = DB.execute(ctx.db, "DROP TRIGGER fail_last_artifact")

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, "al_owner")

    for row <- rows do
      name = Path.basename(row.origin_path)
      home = Path.join(destination, name)

      assert %{state: "archived", home: ^home, row_version: 2} =
               StateResources.query_artifact(ctx.db, row.artifact_id)
    end

    archived_ids =
      for _ <- rows do
        assert_receive {:firehose_notice,
                        %{"class" => "artifact.archived", "refs" => %{"artifactId" => id}}}

        :ok = Hub.delivered(Hub, self())
        id
      end

    assert Enum.sort(archived_ids) == Enum.sort([first_id, second_id])
    refute_receive {:firehose_notice, _}
  end

  test "AL11 lost floor compare aborts the real release without changing custody", ctx do
    path = Path.join(ctx.work, "result.md")
    File.write!(path, "retained")
    row = record(ctx.db, path)
    assert_receive {:firehose_notice, _}
    :ok = Hub.delivered(Hub, self())
    retire_artifact_owner(ctx.db)

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, "al_owner")

    assert_receive {:firehose_notice, %{"class" => "artifact.archived"}}
    :ok = Hub.delivered(Hub, self())
    before = StateResources.query_artifact(ctx.db, row.artifact_id)

    :ok =
      DB.execute(
        ctx.db,
        "CREATE TRIGGER lose_artifact_compare BEFORE UPDATE ON artifact_version_floors BEGIN SELECT RAISE(IGNORE); END"
      )

    assert_raise ArgumentError, "artifact_version_compare_failed", fn ->
      Artifacts.release(ctx.db, row.artifact_id)
    end

    assert StateResources.query_artifact(ctx.db, row.artifact_id) == before
    assert File.read!(before.home) == "retained"
    refute_receive {:firehose_notice, _}
  end

  test "AL13 matching subscriptions deliver without a permission lookup", ctx do
    :ok =
      Hub.register(Hub, self(), %{
        mode: :subscribed,
        user_id: "denied"
      })

    :ok =
      Hub.subscribe(Hub, self(), "matching", %{
        "classes" => ["artifact."],
        "workItemId" => "wi_al"
      })

    path = Path.join(ctx.work, "hidden")
    File.write!(path, "hidden")
    row = record(ctx.db, path)
    assert Hub.sequence(Hub, self()) == 1
    assert_receive {:firehose_notice, %{"class" => "artifact.recorded"}}

    :ok = Hub.register(Hub, self(), %{user_id: "carla"})
    :ok = Hub.delivered(Hub, self())
    retire_artifact_owner(ctx.db)

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, "al_owner")

    assert_receive {:firehose_notice, %{"class" => "artifact.archived"}}
    :ok = Hub.delivered(Hub, self())
    assert Artifacts.release(ctx.db, row.artifact_id).state == "released"
    assert_receive {:firehose_notice, %{"class" => "artifact.released"}}
  end

  test "the worker archives outside the DB writer and publishes after custody is recorded", ctx do
    path = Path.join(ctx.work, "slow.md")
    File.write!(path, "custody")
    row = record(ctx.db, path)
    assert_receive {:firehose_notice, %{"class" => "artifact.recorded"}}
    :ok = Hub.delivered(Hub, self())
    retire_artifact_owner(ctx.db)

    parent = self()

    runner = fn invocation, script, manifest ->
      result = WorkspaceCleanup.system_runner(invocation, script, manifest)
      send(parent, {:filesystem_complete, self()})

      receive do
        :record_custody -> result
      end
    end

    config =
      Map.merge(ctx.config, %{
        workspace_cleanup_runner: runner,
        workspace_cleanup_timeout_ms: 30_000
      })

    worker = Task.async(fn -> WorkspaceCleanup.process_session(config, ctx.db, "al_owner") end)
    assert_receive {:filesystem_complete, runner_pid}, 5_000

    assert %{state: "in-workspace", home: nil, row_version: 1} =
             StateResources.query_artifact(ctx.db, row.artifact_id)

    assert {:ok, :writer_available} = DB.transaction(ctx.db, fn _ -> :writer_available end)
    refute File.exists?(ctx.work)

    assert %{cleanup: "queued", archive_path: destination} =
             WorkspaceCleanup.status(ctx.db, "al_owner")

    assert File.read!(Path.join(destination, "slow.md")) == "custody"
    refute_received {:firehose_notice, _}

    send(runner_pid, :record_custody)
    assert %{status: "completed"} = Task.await(worker, 10_000)
    home = Path.join(destination, "slow.md")

    assert %{state: "archived", home: ^home, row_version: 2} =
             StateResources.query_artifact(ctx.db, row.artifact_id)

    assert File.read!(home) == "custody"
    assert_receive {:firehose_notice, %{"class" => "artifact.archived"}}
    :ok = Hub.delivered(Hub, self())
    refute_receive {:firehose_notice, _}
  end

  @tag artifact_history: true
  test "AL14 exact R1 retained rows seed C+1 and reapply preserves 502" do
    db = history_db()
    before = history_rows(db)
    assert :ok = Schema.upgrade_firehose_r1(db)
    assert history_rows(db) == before

    assert {:ok, [[501], [501]]} =
             DB.query(db, "SELECT rowVersion FROM artifact_version_floors ORDER BY artifactId")

    assert :ok = Schema.ensure_all(db)
    assert Artifacts.release(db, "archived").state == "released"
    assert_receive {:firehose_notice, %{"class" => "artifact.released", "payload" => payload}}
    Hub.delivered(Hub, self())
    assert payload["rowVersion"] == 502
    kept = StateResources.query_artifact(db, "archived")
    assert :ok = Schema.ensure_all(db)
    assert Artifacts.release(db, "archived").state == "released"
    assert StateResources.query_artifact(db, "archived") == kept
    refute_receive {:firehose_notice, _}

    assert {:ok, [[~s({"phase":"pending"})]]} =
             DB.query(db, "SELECT reminderState FROM assignments")
  end

  @tag artifact_history: true
  test "AL14 erased or reused historical version900 cannot be certified by retained-row adoption" do
    db = history_db()
    :ok = DB.execute(db, "UPDATE artifacts SET createdAt=900,updatedAt=900")

    assert {:ok, historical} =
             DB.query(db, "SELECT artifactId,createdAt FROM artifacts ORDER BY artifactId")

    :ok =
      DB.execute(
        db,
        "DELETE FROM artifacts WHERE artifactId='released'; UPDATE artifacts SET createdAt=500,updatedAt=500"
      )

    assert :ok = Schema.upgrade_firehose_r1(db)
    assert :ok = Schema.ensure_all(db)
    assert StateResources.query_artifact(db, "released") == nil
    assert StateResources.query_artifact(db, "archived").row_version == 501
    assert {:ok, 1} = DB.transaction(db, &Artifacts.reserve_version_in_txn(&1, "released"))

    for [id, historical_version] <- historical do
      assert {:ok, [[proposed]]} =
               DB.query(
                 db,
                 "SELECT rowVersion FROM artifact_version_floors WHERE artifactId=?1",
                 [id]
               )

      refute proposed > historical_version
    end
  end

  @tag artifact_history: true
  test "AL13 exact fresh-upgrade floor guards match and malformed serialization refuses", ctx do
    db = history_db()
    assert :ok = Schema.upgrade_firehose_r1(db)

    assert {:ok, ddl} =
             DB.query(
               ctx.db,
               "SELECT sql FROM sqlite_master WHERE name='artifact_version_floors'"
             )

    assert {:ok, ^ddl} =
             DB.query(db, "SELECT sql FROM sqlite_master WHERE name='artifact_version_floors'")

    assert :ok = Schema.ensure_all(db)
    raw = StateResources.query_artifact(db, "archived")

    for invalid <- [nil, 0, -1, 1.5] do
      assert_raise ArgumentError, "artifact rowVersion is projection_invalid", fn ->
        StateResources.artifact(Map.put(raw, :row_version, invalid))
      end

      for target <- [ctx.db, db] do
        assert {:error, _} =
                 DB.query(
                   target,
                   "INSERT INTO artifact_version_floors(artifactId,rowVersion) VALUES ('invalid',?1)",
                   [invalid]
                 )
      end
    end
  end

  @tag artifact_history: true
  test "AL14 actual seed interruption rolls back new floor table and retains R1 rows" do
    db = history_db()
    before = history_rows(db)

    assert {:error, %RuntimeError{message: "seed interrupted"}} =
             DB.transaction(db, fn txn ->
               observer = fn {:sql_query, sql, _params} ->
                 if String.contains?(sql, "INSERT INTO artifact_version_floors") do
                   Tightbeam.DB.Txn.q(txn, sql)

                   assert [[2]] =
                            Tightbeam.DB.Txn.q(
                              txn,
                              "SELECT count(*) FROM artifact_version_floors"
                            )

                   raise "seed interrupted"
                 end
               end

               Artifacts.migrate_version_floors_in_txn(
                 Tightbeam.DB.Txn.observe_queries(txn, observer)
               )
             end)

    assert history_rows(db) == before

    assert {:ok, []} =
             DB.query(db, "SELECT name FROM sqlite_master WHERE name='artifact_version_floors'")

    assert {:ok, [["row-driven-r1-v1-019"]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    refute_receive {:firehose_notice, _}
    assert :ok = Schema.upgrade_firehose_r1(db)
    assert history_rows(db) == before
  end

  @tag artifact_remaining: true
  test "artifact floor seeding and final R1 stamp roll back together" do
    db = history_db()
    before = history_rows(db)
    assert {:ok, reminder} = DB.query(db, "SELECT reminderState FROM assignments")

    :ok =
      DB.execute(
        db,
        "CREATE TRIGGER fail_artifact_stamp BEFORE UPDATE ON schema_stamp BEGIN SELECT RAISE(ABORT,'artifact stamp interruption'); END"
      )

    assert_raise Tightbeam.DB.Error, ~r/artifact stamp interruption/, fn ->
      Schema.upgrade_firehose_r1(db)
    end

    assert history_rows(db) == before
    assert {:ok, ^reminder} = DB.query(db, "SELECT reminderState FROM assignments")

    assert {:ok, []} =
             DB.query(db, "SELECT name FROM sqlite_master WHERE name='artifact_version_floors'")

    assert {:ok, [["row-driven-r1-v1-019"]]} = DB.query(db, "SELECT shape FROM schema_stamp")
    :ok = DB.execute(db, "DROP TRIGGER fail_artifact_stamp")
    assert :ok = Schema.upgrade_firehose_r1(db)
    assert :ok = Schema.ensure_all(db)
    assert StateResources.query_artifact(db, "archived").row_version == 501
    assert history_rows(db) == before
    assert {:ok, ^reminder} = DB.query(db, "SELECT reminderState FROM assignments")
  end

  defp history_db do
    db = start_supervised!({DB, path: ":memory:", name: nil}, id: :artifact_history_db)
    sql = File.read!(Path.join(__DIR__, "fixtures/r1_o2_v1.sql"))

    assert Base.encode16(:crypto.hash(:sha256, sql), case: :lower) ==
             "065102fc0394262f6a7f3e71f0a8bc021fe02833875e840739c743f6837797bc"

    :ok = DB.execute(db, sql)

    :ok =
      DB.execute(db, """
      ALTER TABLE assignments ADD COLUMN reminderState TEXT NULL;
      ALTER TABLE condition_facts ADD COLUMN payload TEXT NULL;
      UPDATE schema_stamp SET shape='row-driven-r1-v1-019';
      INSERT INTO users(userId,createdAt) VALUES ('fixture',1);
      INSERT INTO sessions(sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,createdAt,updatedAt)
        VALUES ('holder','holder','fixture','user:fixture','coder','fixture','fixture_provider','fixture-model',1,1);
      INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,reminderState)
        VALUES ('retained','synthetic','holder','fixture',1,'{"phase":"pending"}');
      INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt) VALUES ('work','synthetic','fixture','fixture',1);
      INSERT INTO artifacts(artifactId,kind,title,createdBySession,workItemId,originPath,state,home,createdAt,updatedAt)
        VALUES ('released','report','synthetic','holder','work','synthetic:released','released',NULL,500,600),
               ('archived','report','synthetic','holder','work','synthetic:archived','archived','/synthetic/retained',500,900);
      """)

    :ok =
      Hub.register(Hub, self(), %{mode: :all, db: db, user_id: "synthetic-admin", is_admin: true})

    db
  end

  defp history_rows(db) do
    assert {:ok, rows} =
             DB.query(
               db,
               """
               SELECT artifactId,kind,title,description,createdBySession,workItemId,
                 producedByAssignmentId,parentSession,originPath,contentSha256,recordedMessageId,
                 recordedTurnEvidence,state,home,createdAt,updatedAt
               FROM artifacts ORDER BY artifactId
               """
             )

    rows
  end

  @tag :tmp_dir
  @tag artifact_remaining: true
  test "AL13 guarded restart recovers lost handoff with creator work-owner and admin grants", %{
    tmp_dir: tmp
  } do
    Tightbeam.GuardRuntimeFixture.run!(
      tmp,
      "firehose_artifact_restart.exs",
      "guarded-artifact-lost-handoff: ok"
    )
  end

  defp retire_artifact_owner(db) do
    assert {:ok, _} =
             DB.query(db, "UPDATE sessions SET state='retired' WHERE sessionKey='al_owner'")
  end

  defp record(db, path) do
    Artifacts.record(db, %{
      principal: {:session, "al_owner"},
      session_key: "al_owner",
      params: %{kind: "report", title: "AL", origin_path: path, work_item_id: "wi_al"}
    })
  end
end
