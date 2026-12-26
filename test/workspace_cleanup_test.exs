defmodule Tightbeam.WorkspaceCleanupTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{Artifacts, DB, Gateway, Model, Org, Placement, Schema, WorkspaceCleanup}

  setup tags do
    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})
    name = :"cleanup_#{System.unique_integer([:positive])}"

    # A file database reads SELECTs on separate connections, as production
    # does; tag a test :file_db when that matters.
    db_opts =
      if tags[:file_db] do
        dir =
          Path.join(
            System.tmp_dir!(),
            "workspace-cleanup-db-#{System.unique_integer([:positive])}"
          )

        on_exit(fn -> File.rm_rf!(dir) end)
        prepared = Tightbeam.GuardRuntimeFixture.prepare!(dir, "schema_shape_runtime.exs")

        [
          path: Path.join(prepared.base, "state.db"),
          name: name,
          guard_inputs: [],
          payload_root: prepared.payload
        ]
      else
        [path: ":memory:", name: name]
      end

    db = start_supervised!({DB, db_opts})

    :ok = Schema.ensure_all(db)
    base = Path.join(System.tmp_dir!(), "workspace-cleanup-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt) VALUES('cleanup-work','Cleanup','owner','owner',1)"
      )

    session =
      Org.create(db, %{
        session_key: "cleanup-example",
        display_name: "Example",
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "claude",
        provider: "anthropic",
        model: Model.new("example")
      })

    config = %{
      db: db,
      base_dir: base,
      wake_tick_ms: 1_000,
      workspace_archive_reserve_bytes: 0,
      workspace_archive_reserve_percent: 0,
      workspace_cleanup_runner: &WorkspaceCleanup.system_runner/3
    }

    workspace = Placement.workdir_path(config, session)
    File.mkdir_p!(workspace)
    %{db: db, base: base, config: config, session: session, workspace: workspace}
  end

  test "archive projection logs its failure class and preserves the unavailable result", ctx do
    private_value = "private-workspace-projection"

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert WorkspaceCleanup.projected_archive(%{private: private_value}, ctx.db, ctx.session) ==
                 nil
      end)

    assert log =~ "Workspace archive projection failed (KeyError)"
    refute log =~ private_value
    refute log =~ ctx.base
  end

  test "a cleanup exception keeps its report detail and logs only the cause class", ctx do
    retire(ctx)
    key = ctx.session.session_key
    private_value = "private-cleanup-configuration"
    config = ctx.config |> Map.delete(:base_dir) |> Map.put(:private, private_value)
    error = assert_raise KeyError, fn -> config.base_dir end
    detail = Exception.message(error)
    assert detail =~ private_value

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{
                 status: "incomplete",
                 blockers: [%{reason: "cleanup_failed", detail: ^detail}],
                 result_confirmed: false
               } = WorkspaceCleanup.process_session(config, ctx.db, key)
      end)

    assert log =~ "workspace cleanup incomplete (KeyError)"
    refute log =~ private_value
    refute log =~ key
    assert File.dir?(ctx.workspace)

    assert {:ok, [[stored]]} =
             DB.query(
               ctx.db,
               "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1",
               [
                 key
               ]
             )

    assert %{"blocker_details" => [%{"reason" => "cleanup_failed", "detail" => ^detail}]} =
             JSON.decode!(stored)
  end

  test "a cleanup plan query failure keeps its detail out of the warning", ctx do
    retire(ctx)
    key = ctx.session.session_key

    assert :ok =
             DB.execute(
               ctx.db,
               "ALTER TABLE artifacts RENAME COLUMN originWorkspace TO origin_fixture"
             )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{
                 status: "incomplete",
                 blockers: [%{reason: "cleanup_plan_failed", detail: detail}],
                 result_confirmed: false
               } = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

        assert detail =~ "originWorkspace"
      end)

    assert log =~ "workspace cleanup planning failed (sqlite_error)"
    refute log =~ "originWorkspace"
    refute log =~ key
    assert File.dir?(ctx.workspace)
  end

  test "failed runner manifest removal retains the command result", ctx do
    original = System.get_env("TMPDIR")
    System.put_env("TMPDIR", ctx.base)

    script = """
    for entry in "$1"/tightbeam-cleanup-*; do
      rm "$entry" && mkdir "$entry" || exit 1
    done
    printf 'complete'
    """

    log =
      try do
        ExUnit.CaptureLog.capture_log(fn ->
          assert WorkspaceCleanup.system_runner(
                   ["sh", "-c", script, "fixture", ctx.base],
                   "",
                   "private-manifest-content"
                 ) == {"complete", 0}
        end)
      after
        if original, do: System.put_env("TMPDIR", original), else: System.delete_env("TMPDIR")
      end

    assert log =~ ~r/Workspace cleanup manifest removal failed \((eisdir|eperm)\)/
    refute log =~ ctx.base
    refute log =~ "private-manifest-content"
  end

  test "unreadable cleanup reports keep the empty fallback and retain safe causes", ctx do
    retire(ctx)
    private_report = "private-cleanup-report-marker"

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE retired_workspace_cleanup SET report=?1 WHERE sessionKey=?2",
               [~s({"private":"#{private_report}"), ctx.session.session_key]
             )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert WorkspaceCleanup.held_losses(ctx.db, ctx.session.session_key) == []
      end)

    assert log =~ "Workspace cleanup report decoding failed (unexpected_end)"
    refute log =~ private_report
    refute log =~ ctx.session.session_key

    unopened_schema =
      start_supervised!(
        {DB, path: ":memory:", name: :"empty_cleanup_#{System.unique_integer([:positive])}"},
        id: :empty_cleanup
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert WorkspaceCleanup.held_losses(unopened_schema, ctx.session.session_key) == []
      end)

    assert log =~ "Workspace cleanup report lookup failed ("
    assert log =~ "no such table"
    refute log =~ "no such table:"
    refute log =~ "SELECT"
    refute log =~ ctx.session.session_key
  end

  test "a runner failure keeps the retry report and only logs a safe blocker", ctx do
    retire(ctx)
    key = ctx.session.session_key
    detail = "private-runner-exception under #{ctx.workspace}"
    config = Map.put(ctx.config, :workspace_cleanup_runner, fn _, _, _ -> raise detail end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{
                 status: "incomplete",
                 blockers: [%{reason: "cleanup_runner_failed", detail: ^detail}],
                 result_confirmed: false
               } = WorkspaceCleanup.process_session(config, ctx.db, key)
      end)

    assert log =~ "Workspace cleanup runner failed (RuntimeError)"
    assert log =~ "workspace cleanup incomplete (cleanup_runner_failed)"
    refute log =~ "private-runner-exception"
    refute log =~ ctx.workspace
    refute log =~ key

    assert {:ok, [[1, stored]]} =
             DB.query(
               ctx.db,
               "SELECT attempts,report FROM retired_workspace_cleanup WHERE sessionKey=?1",
               [key]
             )

    assert %{"blocker_details" => [%{"reason" => "cleanup_runner_failed", "detail" => ^detail}]} =
             JSON.decode!(stored)
  end

  test "retirement records pending cleanup without waiting for filesystem work", ctx do
    parent = self()

    config =
      ctx.config
      |> Map.put(:workspace_cleanup_timeout_ms, 60_000)
      |> Map.put(:workspace_cleanup_runner, fn _, _, _ ->
        send(parent, {:runner_started, self()})

        receive do
          :release -> {"DONE\t0\n", 0}
        end
      end)

    worker = start_supervised!({WorkspaceCleanup, config: config})

    request =
      Task.async(fn ->
        Gateway.handlers(config)["retire"].(%{
          origin: "user:owner",
          principal: {:user, "owner"},
          session_key: ctx.session.session_key,
          params: %{}
        })
      end)

    assert_receive {:runner_started, runner}, 5_000
    result = Task.yield(request, 1_000)
    if is_nil(result), do: Task.shutdown(request, :brutal_kill)
    send(runner, :release)
    assert {:ok, %{retired_session_keys: [key]}} = result
    assert key == ctx.session.session_key
    assert Org.get(ctx.db, key).state == "retired"
    :sys.get_state(worker)
  end

  test "a workspace with unrecorded work is archived and completed work is not queued again",
       ctx do
    File.write!(Path.join(ctx.workspace, "scratch"), "discard")
    retire(ctx)

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

    refute File.exists?(ctx.workspace)

    assert %{cleanup: "completed", archive_path: archive} =
             WorkspaceCleanup.status(ctx.db, ctx.session.session_key)

    assert File.read!(Path.join(archive, "scratch")) == "discard"
    assert WorkspaceCleanup.health(ctx.db).count == 0
    assert :ok = Schema.ensure_all(ctx.db)
    assert WorkspaceCleanup.health(ctx.db).count == 0
  end

  test "cleanup archives unrecorded and declared files without following unrelated references",
       ctx do
    kept = Path.join(ctx.workspace, "reports/kept.md")
    File.mkdir_p!(Path.dirname(kept))
    File.write!(kept, "preserve")
    File.write!(Path.join(ctx.workspace, "scratch"), "discard")
    artifact = artifact(ctx, kept)
    artifact(ctx, "https://example.com/report")
    artifact(ctx, "/elsewhere/report")
    legacy_name = "legacy-reference"
    File.write!(Path.join(ctx.workspace, legacy_name), "same-spelled workspace file")
    legacy = artifact(ctx, legacy_name, base_dir: ctx.config.base_dir)
    :ok = DB.execute(ctx.db, "DROP TRIGGER artifacts_origin_immutable")

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE artifacts SET originHost=NULL,originWorkspace=NULL WHERE artifactId=?1",
        [legacy.artifact_id]
      )

    retire(ctx)

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

    refute File.exists?(ctx.workspace)
    archived = Artifacts.get(ctx.db, artifact.artifact_id)
    assert archived.state == "archived"
    assert File.read!(archived.home) == "preserve"
    assert File.ls!(Path.dirname(archived.home)) == ["kept.md"]

    assert File.read!(Path.join(Path.dirname(Path.dirname(archived.home)), "scratch")) ==
             "discard"

    assert File.read!(Path.join(Path.dirname(Path.dirname(archived.home)), legacy_name)) ==
             "same-spelled workspace file"

    assert %{state: "in-workspace", home: nil} = Artifacts.get(ctx.db, legacy.artifact_id)
  end

  test "archives the exact artifact home and release clears custody location", ctx do
    relative = "reports/result.md"
    original = Path.join(ctx.workspace, relative)
    File.mkdir_p!(Path.dirname(original))
    File.write!(original, "durable result")
    row = artifact(ctx, relative, base_dir: ctx.config.base_dir)
    key = ctx.session.session_key

    assert %{retired_session_keys: [^key]} = retire_call(ctx, key, %{})
    assert %{status: "completed"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

    assert %{cleanup: "completed", archive_path: destination} =
             WorkspaceCleanup.status(ctx.db, key)

    archived = Artifacts.get(ctx.db, row.artifact_id)
    assert archived.state == "archived"
    assert archived.home == Path.join(destination, relative)
    assert File.read!(archived.home) == "durable result"
    refute File.exists?(ctx.workspace)

    released = Artifacts.release(ctx.db, row.artifact_id)
    assert released.state == "released"
    assert released.home == nil
    assert released.artifact_id == row.artifact_id
  end

  test "missing workspace preserves in-workspace truth without inventing custody", ctx do
    path = "data.json"
    row = artifact(ctx, Path.join(ctx.workspace, path))
    key = ctx.session.session_key
    File.rmdir!(ctx.workspace)

    assert %{retired_session_keys: [^key]} = retire_call(ctx, key, %{})

    assert %{status: "completed", blockers: [%{reason: "artifact_missing", path: ^path}]} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

    assert %{cleanup: "completed", archive_path: nil} = WorkspaceCleanup.status(ctx.db, key)
    assert %{state: "in-workspace", home: nil} = Artifacts.get(ctx.db, row.artifact_id)
    refute File.exists?(Path.join(ctx.base, "archive"))
  end

  test "removes an artifact-free workspace while archiving its unrecorded file", ctx do
    File.write!(Path.join(ctx.workspace, "scratch.txt"), "unrecorded bytes")
    key = ctx.session.session_key

    assert %{retired_session_keys: [^key]} = retire_call(ctx, key, %{})
    assert %{status: "completed"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

    assert %{cleanup: "completed", archive_path: destination} =
             WorkspaceCleanup.status(ctx.db, key)

    refute File.exists?(ctx.workspace)
    assert File.read!(Path.join(destination, "scratch.txt")) == "unrecorded bytes"
  end

  test "cleanup archives valid rows beside missing and external origins", ctx do
    report = Path.join(ctx.workspace, "valid.md")
    outside = Path.join(ctx.base, "outside.md")
    File.write!(report, "valid report")
    File.write!(outside, "outside bytes")
    valid = artifact(ctx, report)
    missing = artifact(ctx, Path.join(ctx.workspace, "missing.md"))
    external = artifact(ctx, outside)
    remote = artifact(ctx, "remote.example:#{report}")
    key = ctx.session.session_key

    assert %{retired_session_keys: [^key]} = retire_call(ctx, key, %{})

    assert %{status: "completed", blockers: [%{reason: "artifact_missing", path: "missing.md"}]} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

    assert %{cleanup: "completed", archive_path: destination} =
             WorkspaceCleanup.status(ctx.db, key)

    home = Path.join(destination, "valid.md")
    assert %{state: "archived", home: ^home} = Artifacts.get(ctx.db, valid.artifact_id)
    assert File.read!(home) == "valid report"
    assert File.read!(outside) == "outside bytes"
    refute File.exists?(ctx.workspace)

    for row <- [missing, external, remote] do
      assert %{state: "in-workspace", home: nil, origin_path: origin} =
               Artifacts.get(ctx.db, row.artifact_id)

      assert origin == row.origin_path
    end
  end

  test "cleanup leaves custody untouched when an artifact route crosses a symlink", ctx do
    inner = Path.join(ctx.workspace, "inner")
    outer = Path.join(ctx.base, "outer")
    File.mkdir!(inner)
    File.mkdir!(outer)
    File.write!(Path.join(inner, "result.md"), "inside bytes")
    File.write!(Path.join(outer, "result.md"), "outside bytes")
    key = ctx.session.session_key

    links =
      for {name, target} <- [{"inside-link", "inner"}, {"outside-link", outer}] do
        link = Path.join(ctx.workspace, name)
        File.ln_s!(target, link)
        {name, target, artifact(ctx, Path.join(link, "result.md"))}
      end

    assert %{retired_session_keys: [^key]} = retire_call(ctx, key, %{})

    assert %{status: "incomplete", blockers: blockers} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

    assert %{cleanup: "blocked", archive_path: destination} = WorkspaceCleanup.status(ctx.db, key)
    refute File.exists?(destination)
    assert File.read!(Path.join(inner, "result.md")) == "inside bytes"
    assert File.read!(Path.join(outer, "result.md")) == "outside bytes"

    for {name, target, row} <- links do
      route = Path.join(name, "result.md")
      assert Enum.any?(blockers, &match?(%{reason: "symlink_route", path: ^route}, &1))
      assert File.read_link!(Path.join(ctx.workspace, name)) == target
      assert %{state: "in-workspace", home: nil} = Artifacts.get(ctx.db, row.artifact_id)
    end
  end

  test "pinned bytes survive retirement and removal of the archived file", ctx do
    root = Path.join(ctx.base, "artifact-blobs")

    store =
      start_supervised!(
        {Tightbeam.ArtifactBlobStore, root: root, floor_bytes: 0, floor_percent: 0}
      )

    config = Map.merge(ctx.config, %{artifact_blob_store: store, artifact_blob_root: root})
    handlers = Gateway.handlers(config)
    key = ctx.session.session_key
    relative = "result.bin"
    original = Path.join(ctx.workspace, relative)
    bytes = <<0, 255, 128, 10>>
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    File.write!(original, bytes)

    assert %{artifact_id: id, custody: "pinned", content_sha256: ^digest} =
             handlers["artifact-record"].(%{
               principal: {:session, key},
               session_key: key,
               params: %{
                 kind: "data",
                 title: "Pinned retirement result",
                 origin_path: relative,
                 work_item_id: "cleanup-work"
               }
             })

    assert %{retired_session_keys: [^key]} = retire_call(ctx, key, %{})
    assert %{status: "completed"} = WorkspaceCleanup.process_session(config, ctx.db, key)

    assert %{cleanup: "completed", archive_path: destination} =
             WorkspaceCleanup.status(ctx.db, key)

    home = Path.join(destination, relative)

    assert %{state: "archived", custody: "pinned", home: ^home, content_sha256: ^digest} =
             Artifacts.get(ctx.db, id)

    assert File.read!(home) == bytes
    File.rm!(home)
    refute File.exists?(original)

    assert %{
             artifact_id: ^id,
             custody: "pinned",
             source: "pinned_copy",
             verification_status: "match",
             content_sha256: ^digest,
             content_size: 4,
             content_base64: encoded
           } =
             handlers["artifact-content-fetch"].(%{
               principal: {:session, key},
               rest_principal: %{kind: "session", id: key, is_admin: false},
               params: %{artifact_id: id}
             })

    assert Base.decode64!(encoded) == bytes
  end

  test "configured archive crosses filesystems and resumes after the move before repointing",
       ctx do
    archive_parent = if File.dir?("/dev/shm"), do: "/dev/shm", else: ctx.base
    archive = Path.join(archive_parent, "cleanup-archive-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(archive) end)
    Application.put_env(:tightbeam, :archive_dir, archive)
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)
    kept = Path.join(ctx.workspace, "kept")
    File.write!(kept, "preserve across devices")
    File.write!(Path.join(ctx.workspace, "scratch"), "unrecorded across devices")
    artifact = artifact(ctx, kept)
    retire(ctx)
    # A failed database update must leave the move recoverable on the next attempt.
    :ok =
      DB.execute(
        ctx.db,
        "CREATE TRIGGER refuse_archive BEFORE UPDATE OF state ON artifacts WHEN NEW.state='archived' BEGIN SELECT RAISE(ABORT,'archive update unavailable'); END"
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{
                 status: "incomplete",
                 blockers: [%{reason: "cleanup_failed", detail: detail}]
               } = WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

        assert detail =~ "archive update unavailable"
      end)

    assert log =~ "workspace cleanup execution failed (Tightbeam.DB.Error)"
    refute log =~ "archive update unavailable"
    refute log =~ archive

    assert WorkspaceCleanup.health(ctx.db).count == 1
    refute File.exists?(ctx.workspace)
    :ok = DB.execute(ctx.db, "DROP TRIGGER refuse_archive")

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

    home = Artifacts.get(ctx.db, artifact.artifact_id).home
    assert String.starts_with?(home, archive <> "/")
    assert File.read!(home) == "preserve across devices"
    assert File.read!(Path.join(Path.dirname(home), "scratch")) == "unrecorded across devices"
    assert %{archive_path: location} = WorkspaceCleanup.status(ctx.db, ctx.session.session_key)
    assert location == Path.dirname(home)

    if archive_parent == "/dev/shm" do
      assert File.stat!(ctx.base).major_device != File.stat!(archive).major_device
    end
  end

  test "owner retry reruns holds without deleting over-budget unrecorded files", ctx do
    File.write!(Path.join(ctx.workspace, "scratch"), "keep me")
    retire(ctx)

    config =
      ctx.config
      |> Map.put(:workspace_archive_max_entries, 0)
      |> Map.put(:workspace_cleanup_stuck_attempts, 2)

    assert %{status: "incomplete"} =
             WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    assert %{cleanup: "held"} = WorkspaceCleanup.status(ctx.db, ctx.session.session_key)

    assert %{ok: true, cleanup: "queued"} =
             WorkspaceCleanup.retry(ctx.db, ctx.session.session_key)

    assert %{cleanup: "queued"} = WorkspaceCleanup.status(ctx.db, ctx.session.session_key)

    assert %{status: "incomplete"} =
             WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    assert %{status: "incomplete"} =
             WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    # The held workspace left the base directory whole; the retries ran in
    # its archive and deleted nothing.
    refute File.exists?(ctx.workspace)
    assert File.read!(Path.join(archive_of(ctx), "scratch")) == "keep me"

    assert %{cleanup: "held", blocker_state: "stuck"} =
             WorkspaceCleanup.status(ctx.db, ctx.session.session_key)

    {:ok, [[stored]]} =
      DB.query(ctx.db, "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1", [
        ctx.session.session_key
      ])

    report = JSON.decode!(stored)
    assert report["retry_requested"]["by"] == "unknown"
    # A held workspace in its archive stays marked stuck for older builds.
    assert report["retry_outcome"]["status"] == "stuck"

    {:ok, [[event]]} =
      DB.query(
        ctx.db,
        "SELECT detail FROM lifecycle_events WHERE kind='retired_workspace_cleanup_retry_outcome' AND subject=?1",
        [ctx.session.session_key]
      )

    assert JSON.decode!(event)["status"] == "stuck"
  end

  test "cleanup status is owner scoped and retry rejects a different owner", ctx do
    retire(ctx)
    handler = Gateway.handlers(ctx.config)["workspace-cleanup"]
    owner_call = %{origin: "user:owner", principal: {:user, "owner"}, params: %{action: "status"}}

    assert %{
             cleanups: [
               %{
                 session_key: "cleanup-example",
                 cleanup: "queued",
                 workdir_host: host,
                 archive_path: archive
               }
             ]
           } =
             handler.(owner_call)

    assert is_binary(host)
    assert is_binary(archive)

    foreign_retry = %{
      origin: "user:another-owner",
      principal: {:user, "another-owner"},
      params: %{action: "retry", session_key: ctx.session.session_key}
    }

    assert %{code: "forbidden"} = handler.(foreign_retry)

    owner_retry = %{owner_call | params: %{action: "retry", session_key: ctx.session.session_key}}
    assert %{ok: true, cleanup: "queued"} = handler.(owner_retry)

    assert {:ok, [[stored]]} =
             DB.query(
               ctx.db,
               "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1",
               [ctx.session.session_key]
             )

    assert JSON.decode!(stored)["retry_requested"]["by"] == "user:owner"
  end

  test "unchanged operational blockers become stuck after the configured attempts", ctx do
    retire(ctx)

    runner = fn _argv, _script, _input ->
      {"E\tentry_remove_failed\t" <> Base.encode16("nested", case: :lower) <> "\nDONE\t1\n", 0}
    end

    config =
      ctx.config
      |> Map.put(:workspace_cleanup_runner, runner)
      |> Map.put(:workspace_cleanup_stuck_attempts, 2)

    assert %{status: "incomplete"} =
             WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    assert %{cleanup: "blocked", blocker_state: nil} =
             WorkspaceCleanup.status(ctx.db, ctx.session.session_key)

    assert %{status: "incomplete"} =
             WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    assert %{
             cleanup: "blocked",
             blocker_state: "stuck",
             operator_action: action,
             blockers: [%{"reason" => "entry_remove_failed", "path" => "nested"}]
           } =
             WorkspaceCleanup.status(ctx.db, ctx.session.session_key)

    assert action =~ "reported paths"
    assert WorkspaceCleanup.health(ctx.db).by_state["blocked"] == 1
  end

  test "mount boundary is marked stuck on its first failed attempt", ctx do
    retire(ctx)

    config =
      Map.put(ctx.config, :workspace_cleanup_runner, fn _argv, _script, _input ->
        {"E\tmount_boundary\t" <> Base.encode16("nested", case: :lower) <> "\nDONE\t1\n", 0}
      end)

    assert %{status: "incomplete"} =
             WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    assert %{cleanup: "blocked", blocker_state: "stuck", reasons: ["mount_boundary"]} =
             WorkspaceCleanup.status(ctx.db, ctx.session.session_key)
  end

  test "stuck cleanup rows do not block the next queued session", ctx do
    retire(ctx)

    {:ok, _} =
      DB.query(
        ctx.db,
        "UPDATE retired_workspace_cleanup SET reason='stuck: mount_boundary',nextAt=0 WHERE sessionKey=?1",
        [ctx.session.session_key]
      )

    next =
      Org.create(ctx.db, %{
        session_key: "cleanup-next",
        display_name: "Next cleanup",
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "claude",
        provider: "anthropic",
        model: Model.new("example")
      })

    next_workspace = Placement.workdir_path(ctx.config, next)
    File.mkdir_p!(next_workspace)
    File.write!(Path.join(next_workspace, "scratch"), "archive this")

    {:ok, _} =
      DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        next.session_key
      ])

    worker = start_supervised!({WorkspaceCleanup, config: ctx.config})
    send(worker, :drain)
    :sys.get_state(worker)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT completed FROM retired_workspace_cleanup WHERE sessionKey=?1",
               [
                 next.session_key
               ]
             )

    assert {:ok, [[0, "stuck: mount_boundary"]]} =
             DB.query(
               ctx.db,
               "SELECT completed,reason FROM retired_workspace_cleanup WHERE sessionKey=?1",
               [ctx.session.session_key]
             )
  end

  test "the recorded backlog migration runs once and includes retirements with no attempt", ctx do
    :ok =
      DB.execute(
        ctx.db,
        "DROP TRIGGER retired_workspace_cleanup_enqueue; DROP TABLE retired_workspace_cleanup; DELETE FROM retired_workspace_cleanup_migration"
      )

    retire(ctx)
    assert :ok = Schema.ensure_all(ctx.db)

    assert %{count: 1, reasons: [%{reason: "cleanup pending"}]} =
             WorkspaceCleanup.health(ctx.db)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM retired_workspace_cleanup_migration")

    assert :ok = Schema.ensure_all(ctx.db)
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM retired_workspace_cleanup")
  end

  test "existing archives move once to the configured directory and their records follow", ctx do
    kept = Path.join(ctx.workspace, "kept")
    File.write!(kept, "older archive")
    artifact = artifact(ctx, kept)
    duplicate = artifact(ctx, kept)
    retire(ctx)

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

    old_home = Artifacts.get(ctx.db, artifact.artifact_id).home
    assert Artifacts.get(ctx.db, duplicate.artifact_id).home == old_home
    archive = Path.join(ctx.base, "configured-archive")
    Application.put_env(:tightbeam, :archive_dir, archive)
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)

    :ok =
      DB.execute(
        ctx.db,
        "CREATE TRIGGER refuse_archive_repoint BEFORE UPDATE OF home ON artifacts BEGIN SELECT RAISE(ABORT,'archive repoint unavailable'); END"
      )

    worker = start_supervised!({WorkspaceCleanup, config: ctx.config})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(worker, :drain)
        :sys.get_state(worker)
      end)

    assert log =~ "archive relocation deferred (Tightbeam.DB.Error)"
    refute log =~ "archive repoint unavailable"
    refute log =~ old_home
    # The moved entry remains discoverable through its old database prefix.
    assert Artifacts.get(ctx.db, artifact.artifact_id).home == old_home
    :ok = DB.execute(ctx.db, "DROP TRIGGER refuse_archive_repoint")

    :sys.replace_state(worker, fn state ->
      %{
        state
        | relocation_next_at: nil,
          relocation_failures:
            Map.new(state.relocation_failures, fn {entry, _} ->
              {entry, System.monotonic_time(:millisecond) - 1}
            end)
      }
    end)

    send(worker, :drain)
    :sys.get_state(worker)
    moved = Artifacts.get(ctx.db, artifact.artifact_id)
    assert String.starts_with?(moved.home, archive <> "/")
    assert Artifacts.get(ctx.db, duplicate.artifact_id).home == moved.home
    assert File.read!(moved.home) == "older archive"
    refute File.exists?(old_home)
    send(worker, :drain)
    :sys.get_state(worker)
    assert Artifacts.get(ctx.db, artifact.artifact_id).home == moved.home
  end

  test "relocation recovery repoints present files and settles a missing descendant once",
       ctx do
    present = Path.join(ctx.workspace, "present")
    missing = Path.join(ctx.workspace, "missing")
    File.write!(present, "present bytes")
    File.write!(missing, "missing bytes")
    present_id = artifact(ctx, present).artifact_id
    missing_id = artifact(ctx, missing).artifact_id
    retire(ctx)

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

    present_home = Artifacts.get(ctx.db, present_id).home
    missing_home = Artifacts.get(ctx.db, missing_id).home
    old_entry = Path.dirname(present_home)
    destination = Path.join(ctx.base, "relocated")
    target_entry = Path.join(destination, Path.basename(old_entry))
    File.mkdir_p!(destination)
    File.rename!(old_entry, target_entry)
    File.rm!(Path.join(target_entry, "missing"))
    Application.put_env(:tightbeam, :archive_dir, destination)
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)

    worker = start_supervised!({WorkspaceCleanup, config: ctx.config})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(worker, :drain)
        :sys.get_state(worker)
      end)

    assert Artifacts.get(ctx.db, present_id).home == Path.join(target_entry, "present")
    # The whole entry moved, so the file is missing at both homes: its record
    # follows the archive and the entry is not tried again.
    assert missing_home == Path.join(old_entry, "missing")
    assert Artifacts.get(ctx.db, missing_id).home == Path.join(target_entry, "missing")
    assert log =~ "archive relocation repointed #{missing_id} to a missing file (enoent)"
    assert :sys.get_state(worker).relocation_failures == %{}

    again =
      ExUnit.CaptureLog.capture_log(fn ->
        send(worker, :drain)
        :sys.get_state(worker)
      end)

    refute again =~ "archive relocation"
  end

  test "one failed workspace does not prevent the next cleanup and retries when due", ctx do
    other =
      Org.create(ctx.db, %{
        session_key: "other-example",
        display_name: "Other",
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "claude",
        provider: "anthropic",
        model: Model.new("example")
      })

    other_workspace = Placement.workdir_path(ctx.config, other)
    File.mkdir_p!(other_workspace)
    File.write!(Path.join(other_workspace, "scratch"), "discard")
    retire(ctx)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        other.session_key
      ])

    attempts = :atomics.new(1, [])

    config =
      Map.put(ctx.config, :workspace_cleanup_runner, fn invocation, script, input ->
        if :atomics.add_get(attempts, 1, 1) == 1,
          do: {"offline", 255},
          else: WorkspaceCleanup.system_runner(invocation, script, input)
      end)

    worker = start_supervised!({WorkspaceCleanup, config: config})
    send(worker, :drain)
    :sys.get_state(worker)
    assert WorkspaceCleanup.health(ctx.db).count == 2
    send(worker, :drain)
    :sys.get_state(worker)
    refute File.exists?(other_workspace)
    assert %{count: 1, reasons: [%{reason: reason}]} = WorkspaceCleanup.health(ctx.db)
    assert reason =~ "cleanup_command_failed"
    assert WorkspaceCleanup.health(ctx.db, "another-owner").count == 0
    {:ok, _} = DB.query(ctx.db, "UPDATE retired_workspace_cleanup SET nextAt=0 WHERE completed=0")
    send(worker, :drain)
    :sys.get_state(worker)
    refute File.exists?(ctx.workspace)
    assert WorkspaceCleanup.health(ctx.db).count == 0
  end

  test "a missing artifact does not stop archiving other files", ctx do
    missing = Path.join(ctx.workspace, "missing")
    artifact(ctx, missing)
    present = Path.join(ctx.workspace, "present")
    File.write!(present, "keep")
    kept = artifact(ctx, present)
    scratch = Path.join(ctx.workspace, "scratch")
    File.write!(scratch, "discard")
    retire(ctx)

    assert %{status: "completed", blockers: blockers} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

    assert Enum.any?(blockers, &(&1.reason == "artifact_missing"))
    refute File.exists?(scratch)
    refute File.exists?(ctx.workspace)
    archived = Artifacts.get(ctx.db, kept.artifact_id)
    assert File.read!(archived.home) == "keep"
    assert File.read!(Path.join(Path.dirname(archived.home), "scratch")) == "discard"

    assert %{count: 0, reasons: [%{completed: true, reason: "artifact_missing", count: 1}]} =
             WorkspaceCleanup.health(ctx.db)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT completed FROM retired_workspace_cleanup WHERE sessionKey=?1",
               [ctx.session.session_key]
             )
  end

  test "notification failure after retirement cannot lose cleanup or change the result", ctx do
    config = Map.put(ctx.config, :on_retired, fn _ -> raise "notification unavailable" end)

    result =
      Gateway.handlers(config)["retire"].(%{
        origin: "user:owner",
        principal: {:user, "owner"},
        session_key: ctx.session.session_key,
        params: %{}
      })

    assert result.retired_session_keys == [ctx.session.session_key]
    assert %{count: 1} = WorkspaceCleanup.health(ctx.db)

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    refute File.exists?(ctx.workspace)
  end

  test "an audit failure cannot turn a completed cleanup into a failure", ctx do
    retire(ctx)

    :ok =
      DB.execute(
        ctx.db,
        "CREATE TRIGGER refuse_cleanup_audit BEFORE INSERT ON lifecycle_events WHEN NEW.kind='retired_workspace_cleanup_completed' BEGIN SELECT RAISE(ABORT,'private-audit-error'); END"
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{status: "completed"} =
                 WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)
      end)

    assert log =~ "workspace cleanup audit failed (Tightbeam.DB.Error)"
    refute log =~ "private-audit-error"
    refute log =~ ctx.session.session_key
    refute File.exists?(ctx.workspace)
    assert WorkspaceCleanup.health(ctx.db).count == 0
  end

  test "an unavailable drain queue retains the database error class and retry delay", ctx do
    unopened_schema =
      start_supervised!(
        {DB, path: ":memory:", name: nil, guard_inputs: []},
        id: :empty_drain_queue
      )

    {:ok, state} = WorkspaceCleanup.init(config: Map.put(ctx.config, :db, unopened_schema))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:noreply, updated} = WorkspaceCleanup.handle_info(:drain, state)
        assert Process.read_timer(updated.timer) in 58_000..60_000
        Process.cancel_timer(updated.timer)
      end)

    assert log =~ "workspace cleanup drain deferred (sqlite_error)"
    refute log =~ "retired_workspace_cleanup"
  end

  test "cleanup reads log the database class and keep their existing replies", ctx do
    key = "private-cleanup-lookup-key"

    absent_log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert WorkspaceCleanup.status(ctx.db, key) == nil
      end)

    refute absent_log =~ "workspace cleanup status lookup failed"

    db =
      start_supervised!(
        {DB, path: ":memory:", name: nil, guard_inputs: []},
        id: :empty_workspace_reads
      )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert WorkspaceCleanup.status(db, key) == nil
        assert {:error, list_detail} = WorkspaceCleanup.statuses(db)
        assert %{unavailable: health_detail} = WorkspaceCleanup.health(db)

        assert %{code: "cleanup_retry_failed", message: retry_detail} =
                 WorkspaceCleanup.retry(db, key)

        for detail <- [list_detail, health_detail, retry_detail] do
          assert detail =~ "retired_workspace_cleanup"
        end
      end)

    assert log =~ "workspace cleanup status lookup failed (sqlite_error)"
    assert log =~ "workspace cleanup status list failed (sqlite_error)"
    assert log =~ "workspace cleanup health lookup failed (sqlite_error)"
    assert log =~ "workspace cleanup retry failed (sqlite_error)"
    refute log =~ key
    refute log =~ "retired_workspace_cleanup"
  end

  test "cleanup preview logs command exit and timeout details without child output", ctx do
    key = ctx.session.session_key

    for {runner, timeout, reason, diagnostic} <- [
          {fn _, _, _ -> {"private-preview-output", 23} end, 5_000, "cleanup_command_failed",
           "workspace cleanup preview command failed (exit 23)"},
          {fn _, _, _ -> Process.sleep(:infinity) end, 50, "cleanup_runner_timeout",
           "workspace cleanup preview timed out after 50ms"}
        ] do
      config =
        Map.merge(ctx.config, %{
          workspace_cleanup_runner: runner,
          workspace_cleanup_scan_timeout_ms: timeout
        })

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert [%{scan: "unavailable", detail: detail, losses: []}] =
                   WorkspaceCleanup.preview(config, ctx.db, [key])

          assert detail =~ reason
        end)

      assert log =~ diagnostic
      refute log =~ key
      refute log =~ "private-preview-output"
    end
  end

  test "cleanup preview logs the exception class without dumping configuration", ctx do
    key = ctx.session.session_key
    config = %{private: "private-preview-configuration"}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert [%{scan: "unavailable", detail: detail, losses: []}] =
                 WorkspaceCleanup.preview(config, ctx.db, [key])

        assert detail =~ "key :base_dir not found"
      end)

    assert log =~ "workspace cleanup preview failed (KeyError)"
    refute log =~ key
    refute log =~ config.private
  end

  test "an unreadable relocation root retains the filesystem reason and backoff", ctx do
    File.write!(Path.join(ctx.base, "archive"), "fixture")
    Application.put_env(:tightbeam, :archive_dir, Path.join(ctx.base, "destination"))
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)
    {:ok, state} = WorkspaceCleanup.init(config: ctx.config)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:noreply, updated} = WorkspaceCleanup.handle_info(:drain, state)
        assert updated.relocation_backoff == state.relocation_backoff
        assert Process.read_timer(updated.timer) in 298_000..300_000
        Process.cancel_timer(updated.timer)
      end)

    assert log =~ "archive relocation deferred (enotdir)"
    refute log =~ ctx.base
  end

  test "an interrupted archive copy preserves originals and retries the copy", ctx do
    kept = Path.join(ctx.workspace, "kept")
    File.write!(kept, "preserve through a failed copy")
    artifact = artifact(ctx, kept)
    retire(ctx)
    attempts = :atomics.new(1, [])
    parent = self()

    runner = fn _invocation, script, input ->
      copy_script =
        String.replace(
          script,
          ~S|if [ ! -e "$target" ] && [ "$(device_id "$source")" = "$(device_id "$(dirname "$target")")" ]; then|,
          "if false; then"
        )

      prefix =
        if :atomics.add_get(attempts, 1, 1) == 1 do
          """
          cp() {
            # macOS sh can exec `command cp` here and skip the rest of this function.
            /bin/cp "$@" || return $?
            printf 'interrupting archive copy\\n'
            # Replace the background function with a process that really dies by signal.
            exec sh -c 'kill -TERM "$$"'
          }
          """
        else
          ""
        end

      result =
        WorkspaceCleanup.system_runner(["sh", "-c", prefix <> copy_script], copy_script, input)

      send(parent, {:copy_result, result})
      result
    end

    config = Map.put(ctx.config, :workspace_cleanup_runner, runner)

    assert %{status: "incomplete", blockers: blockers} =
             WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    assert Enum.any?(blockers, &(&1.reason == "archive_move_failed"))
    assert_receive {:copy_result, {output, status}}
    assert output =~ "interrupting archive copy"
    assert status != 0
    assert File.read!(kept) == "preserve through a failed copy"
    assert Artifacts.get(ctx.db, artifact.artifact_id).state == "in-workspace"

    assert {:ok, [[destination]]} =
             DB.query(
               ctx.db,
               "SELECT archivePath FROM retired_workspace_cleanup WHERE sessionKey=?1",
               [ctx.session.session_key]
             )

    assert File.read!(Path.join(destination, "kept")) ==
             "preserve through a failed copy"

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    refute File.exists?(ctx.workspace)
    refute File.exists?(destination <> ".partial")

    assert File.read!(Artifacts.get(ctx.db, artifact.artifact_id).home) ==
             "preserve through a failed copy"
  end

  test "a timed out archive copy stops before another attempt can start", ctx do
    kept = Path.join(ctx.workspace, "kept")
    File.write!(kept, "preserve")
    artifact(ctx, kept)
    retire(ctx)
    pid_file = Path.join(ctx.base, "copy-pid")

    runner = fn _, script, input ->
      script =
        String.replace(
          script,
          ~S|if [ ! -e "$target" ] && [ "$(device_id "$source")" = "$(device_id "$(dirname "$target")")" ]; then|,
          "if false; then"
        )

      script =
        "cp() { sleep 30 & child=$!; echo $child > " <>
          pid_file <> "; trap 'kill $child; wait $child; exit 1' TERM; wait $child; }\n" <> script

      WorkspaceCleanup.system_runner(["sh", "-c", script], script, input)
    end

    config =
      ctx.config
      |> Map.put(:workspace_cleanup_runner, runner)
      |> Map.put(:workspace_cleanup_timeout_ms, 4_000)

    assert %{status: "incomplete", blockers: blockers} =
             WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    assert Enum.any?(blockers, &(&1.reason == "archive_move_failed"))
    pid = File.read!(pid_file) |> String.trim()
    assert {_, status} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
    assert status != 0
    assert File.read!(kept) == "preserve"
  end

  test "satellites keep their archive on their own host", ctx do
    Application.put_env(:tightbeam, :archive_dir, "/configured/archive")
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)
    assert WorkspaceCleanup.archive_root(%{ssh: nil, base_dir: ctx.base}) == "/configured/archive"

    assert WorkspaceCleanup.archive_root(%{ssh: "remote", base_dir: "/remote/base"}) ==
             "/remote/base/archive"
  end

  test "an archive absent from both places is settled once and not retried", ctx do
    kept = Path.join(ctx.workspace, "kept")
    File.write!(kept, "archive")
    artifact = artifact(ctx, kept)
    retire(ctx)

    assert %{status: "completed"} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

    old = Artifacts.get(ctx.db, artifact.artifact_id)
    File.rm_rf!(Path.dirname(old.home))
    destination = Path.join(ctx.base, "destination")
    Application.put_env(:tightbeam, :archive_dir, destination)
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)
    worker = start_supervised!({WorkspaceCleanup, config: ctx.config})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(worker, :drain)
        :sys.get_state(worker)
      end)

    moved = Artifacts.get(ctx.db, artifact.artifact_id)
    assert moved.state == "archived"
    target = Path.join(destination, Path.basename(Path.dirname(old.home)))
    assert moved.home == Path.join(target, "kept")

    assert log =~ "settled an entry whose source and target are missing (exit 3)"
    refute log =~ Path.dirname(old.home)
    refute log =~ destination
    refute File.exists?(moved.home)

    assert {:ok, [[archive_path]]} =
             DB.query(
               ctx.db,
               "SELECT archivePath FROM retired_workspace_cleanup WHERE sessionKey=?1",
               [ctx.session.session_key]
             )

    assert archive_path == target

    again =
      ExUnit.CaptureLog.capture_log(fn ->
        :sys.replace_state(worker, &%{&1 | relocation_next_at: nil})
        send(worker, :drain)
        :sys.get_state(worker)
      end)

    state = :sys.get_state(worker)
    assert state.relocation_failures == %{}
    assert state.timer == nil
    refute again =~ "archive relocation"
    assert Artifacts.get(ctx.db, artifact.artifact_id).updated_at == moved.updated_at
  end

  test "relocation failures grow the sweep delay across different entries and cap it", ctx do
    source = Path.join(ctx.base, "archive")
    destination = Path.join(ctx.base, "destination")
    File.mkdir_p!(source)
    for n <- 1..12, do: File.write!(Path.join(source, "blocked-#{n}"), "not a directory")
    Application.put_env(:tightbeam, :archive_dir, destination)
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)
    worker = start_supervised!({WorkspaceCleanup, config: ctx.config})

    for expected <- [
          2_000,
          4_000,
          8_000,
          16_000,
          32_000,
          64_000,
          128_000,
          256_000,
          300_000,
          300_000
        ] do
      :sys.replace_state(worker, &%{&1 | relocation_next_at: nil})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(worker, :drain)
          state = :sys.get_state(worker)
          assert Process.read_timer(state.timer) > expected - 1_000
          assert Process.read_timer(state.timer) <= expected
        end)

      assert log =~ "exited with status 1"
    end

    File.mkdir_p!(Path.join(source, "aaa-good"))
    :sys.replace_state(worker, &%{&1 | relocation_next_at: nil})
    send(worker, :drain)
    state = :sys.get_state(worker)
    assert Process.read_timer(state.timer) <= 1_000
    assert File.dir?(Path.join(destination, "aaa-good"))
  end

  test "due retirement work does not bypass relocation backoff", ctx do
    source = Path.join(ctx.base, "archive")
    destination = Path.join(ctx.base, "destination")
    File.mkdir_p!(Path.join(source, "second"))
    File.write!(Path.join(source, "first"), "blocked")
    Application.put_env(:tightbeam, :archive_dir, destination)
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)
    retire(ctx)
    worker = start_supervised!({WorkspaceCleanup, config: ctx.config})
    send(worker, :drain)
    state = :sys.get_state(worker)
    assert Map.has_key?(state.relocation_failures, "first")

    :sys.replace_state(
      worker,
      &%{&1 | relocation_next_at: System.monotonic_time(:millisecond) + 60_000}
    )

    for _ <- 1..3 do
      DB.query(ctx.db, "UPDATE retired_workspace_cleanup SET completed=0,nextAt=0")
      send(worker, :drain)
      state = :sys.get_state(worker)
      assert Process.read_timer(state.timer) <= 1_000
      refute File.exists?(Path.join(destination, "second"))
      assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT completed FROM retired_workspace_cleanup")
    end
  end

  test "relocation warnings retain runner exception and timeout reasons", ctx do
    File.mkdir_p!(Path.join([ctx.base, "archive", "entry"]))
    Application.put_env(:tightbeam, :archive_dir, Path.join(ctx.base, "destination"))
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)

    for {runner, cause, detail} <- [
          {fn _, _, _ -> raise "archive runner exploded" end, "runner failed (RuntimeError)",
           "archive runner exploded"},
          {fn _, _, _ -> throw(:fixture_runner_stopped) end, "runner failed (throw)",
           "fixture_runner_stopped"},
          {fn _, _, _ -> {"private-archive-command-output", 23} end, "exited with status 23",
           "private-archive-command-output"},
          {fn _, _, _ -> {:runner_timeout, 123} end, "timed out after 123ms", nil}
        ] do
      config = Map.put(ctx.config, :workspace_cleanup_runner, runner)
      {:ok, state} = WorkspaceCleanup.init(config: config)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:noreply, updated} = WorkspaceCleanup.handle_info(:drain, state)
          assert Map.has_key?(updated.relocation_failures, "entry")
          Process.cancel_timer(updated.timer)
        end)

      assert log =~ cause
      if detail, do: refute(log =~ detail)
      refute log =~ ctx.base
      refute log =~ "String.trim"
    end
  end

  test "each drain relocates only one existing archive entry", ctx do
    source = Path.join(ctx.base, "archive")
    destination = Path.join(ctx.base, "destination")

    for entry <- ["first", "second"] do
      File.mkdir_p!(Path.join(source, entry))
      File.write!(Path.join([source, entry, "kept"]), entry)
    end

    Application.put_env(:tightbeam, :archive_dir, destination)
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)
    worker = start_supervised!({WorkspaceCleanup, config: ctx.config})
    send(worker, :drain)
    :sys.get_state(worker)
    assert File.ls!(source) == ["second"]
    assert File.read!(Path.join([destination, "first", "kept"])) == "first"
    send(worker, :drain)
    :sys.get_state(worker)
    assert File.ls!(source) == []
    assert File.read!(Path.join([destination, "second", "kept"])) == "second"
  end

  test "failed archive entries wait while later entries relocate, then retry when due", ctx do
    source = Path.join(ctx.base, "archive")
    destination = Path.join(ctx.base, "destination")
    File.mkdir_p!(source)
    # A file cannot be relocated as an archive directory.
    File.write!(Path.join(source, "first"), "blocked")
    File.mkdir_p!(Path.join(source, "second"))
    File.write!(Path.join([source, "second", "kept"]), "preserve")
    Application.put_env(:tightbeam, :archive_dir, destination)
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)
    worker = start_supervised!({WorkspaceCleanup, config: ctx.config})

    send(worker, :drain)
    state = :sys.get_state(worker)
    retry_at = Map.fetch!(state.relocation_failures, "first")
    assert retry_at > System.monotonic_time(:millisecond) + 290_000

    :sys.replace_state(worker, &%{&1 | relocation_next_at: nil})
    send(worker, :drain)
    :sys.get_state(worker)
    assert File.read!(Path.join([destination, "second", "kept"])) == "preserve"
    File.rm!(Path.join(source, "first"))
    File.mkdir_p!(Path.join(source, "first"))
    send(worker, :drain)
    state = :sys.get_state(worker)
    assert state.relocation_failures == %{"first" => retry_at}
    assert Process.read_timer(state.timer) > 290_000
    assert File.dir?(Path.join(source, "first"))

    :sys.replace_state(worker, fn state ->
      %{
        state
        | relocation_failures: %{"first" => System.monotonic_time(:millisecond) - 1},
          relocation_next_at: nil
      }
    end)

    send(worker, :drain)
    assert :sys.get_state(worker).relocation_failures == %{}
    refute File.exists?(Path.join(source, "first"))
    assert File.dir?(Path.join(destination, "first"))
  end

  test "a database exit during relocation leaves the worker alive", ctx do
    Application.put_env(:tightbeam, :archive_dir, Path.join(ctx.base, "destination"))
    on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)
    dead = spawn(fn -> :ok end)
    monitor = Process.monitor(dead)
    assert_receive {:DOWN, ^monitor, :process, ^dead, _}
    worker = start_supervised!({WorkspaceCleanup, config: ctx.config})
    :sys.replace_state(worker, &%{&1 | db: dead})
    send(worker, :drain)
    state = :sys.get_state(worker)
    assert Process.alive?(worker)
    assert Process.read_timer(state.timer) > 0
  end

  test "all missing artifacts leave no workspace or empty archive", ctx do
    artifact = artifact(ctx, Path.join(ctx.workspace, "nested/lost"))
    File.write!(Path.join(ctx.workspace, ".DS_Store"), "regenerable")
    retire(ctx)

    assert %{status: "completed", blockers: [%{reason: "artifact_missing"}]} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

    refute File.exists?(ctx.workspace)
    refute File.exists?(Path.join(ctx.base, "archive"))
    assert Artifacts.get(ctx.db, artifact.artifact_id).state == "in-workspace"
  end

  test "an absent workspace finishes with missing artifact reasons", ctx do
    artifact(ctx, Path.join(ctx.workspace, "lost"))
    File.rm_rf!(ctx.workspace)
    retire(ctx)

    assert %{status: "completed", blockers: [%{reason: "artifact_missing"}]} =
             WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

    assert %{count: 0, reasons: [%{completed: true, reason: "artifact_missing"}]} =
             WorkspaceCleanup.health(ctx.db)
  end

  test "archive reports store grouped scope totals for unrecorded files", ctx do
    reports = Path.join(ctx.workspace, "reports")
    File.mkdir_p!(reports)
    for n <- 1..1000, do: File.write!(Path.join(reports, "scratch-#{n}"), "keep")
    retire(ctx)
    report = WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)
    assert report.status == "completed"
    assert report.removed_count == 0

    {:ok, [[stored]]} =
      DB.query(ctx.db, "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1", [
        ctx.session.session_key
      ])

    assert JSON.decode!(stored) == %{
             "removed_count" => 0,
             "blockers" => [],
             "archive_created" => true,
             "harness_history_moved" => true,
             "unrecorded" => [
               %{
                 "path" => "reports",
                 "entries" => 1001,
                 "bytes" => 4000,
                 "disposition" => "archive"
               }
             ]
           }

    {:ok, [[event]]} =
      DB.query(
        ctx.db,
        "SELECT detail FROM lifecycle_events WHERE kind='retired_workspace_cleanup_completed' AND subject=?1",
        [ctx.session.session_key]
      )

    assert JSON.decode!(event) == JSON.decode!(stored)
  end

  test "archives unrecorded files and symlinks but leaves generated data out", ctx do
    project = Path.join(ctx.workspace, "project")
    File.mkdir_p!(Path.join(project, "target"))
    File.mkdir_p!(Path.join(project, "empty"))
    File.write!(Path.join(project, "Cargo.toml"), "[package]")
    File.write!(Path.join(project, "target/generated"), "cache")
    File.write!(Path.join(project, "notes.txt"), "notes")
    File.ln_s!("missing-target", Path.join(project, "link"))
    File.write!(Path.join(ctx.workspace, ".tightbeam-session"), "synthetic metadata")
    retire(ctx)
    key = ctx.session.session_key

    assert %{status: "completed"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
    assert %{archive_path: archive} = WorkspaceCleanup.status(ctx.db, key)
    assert File.read!(Path.join(archive, "project/notes.txt")) == "notes"
    assert File.read_link!(Path.join(archive, "project/link")) == "missing-target"
    assert File.dir?(Path.join(archive, "project/empty"))
    refute File.dir?(Path.join(archive, "project/target"))
    refute File.exists?(Path.join(archive, ".tightbeam-session"))
  end

  for {name, key, value, reason} <- [
        {"entry limit", :workspace_archive_max_entries, 1, "archive_budget_exceeded"},
        {"byte limit", :workspace_archive_max_bytes, 3, "archive_budget_exceeded"},
        {"destination reserve", :workspace_archive_reserve_bytes, 10_000_000_000_000_000,
         "archive_reserve"}
      ] do
    test "#{name} holds each scope and binds acknowledgement to its contents", ctx do
      dir = Path.join(ctx.workspace, "notes")
      File.mkdir_p!(dir)
      path = Path.join(dir, "a")
      File.write!(path, "work")
      File.write!(Path.join(ctx.workspace, ".DS_Store"), "cache")
      config = Map.put(ctx.config, unquote(key), unquote(value))
      key = ctx.session.session_key

      call = fn params ->
        Gateway.handlers(config)["retire"].(%{
          origin: "user:owner",
          principal: {:user, "owner"},
          session_key: key,
          params: params
        })
      end

      assert %{
               would_retire: [
                 %{
                   archive_path: expected,
                   unrecorded: [
                     %{path: "notes", entries: 2, bytes: 4, disposition: "held"}
                   ]
                 }
               ]
             } = call.(%{dry_run: true})

      assert Org.get(ctx.db, key).state == "active"
      assert File.read!(path) == "work"
      assert %{retired_sessions: [%{archive_path: ^expected}]} = call.(%{})

      assert %{status: "incomplete", removed_count: 0} =
               WorkspaceCleanup.process_session(config, ctx.db, key)

      assert %{
               held_losses: [%{"detail" => detail}],
               retired_sessions: [
                 %{archive_path: ^expected, unrecorded: [%{"entries" => 2, "bytes" => 4}]}
               ]
             } = call.(%{})

      assert detail =~ unquote(reason)
      # The held workspace moved whole into the archive, nothing deleted.
      refute File.exists?(ctx.workspace)
      assert File.read!(Path.join(expected, ".DS_Store")) == "cache"
      path = Path.join(expected, "notes/a")
      assert File.read!(path) == "work"

      assert %{acknowledged_losses: [_]} = call.(%{acknowledge_loss: true})
      File.write!(path, "more")

      if unquote(reason) == "archive_reserve" do
        # The archive reserve guards copying into the archive. The held files
        # are already there, so the next pass keeps them without a new hold.
        assert %{status: "completed"} = WorkspaceCleanup.process_session(config, ctx.db, key)

        assert %{retired_sessions: [%{archive_path: ^expected, cleanup: "completed"}]} =
                 call.(%{})

        assert File.read!(path) == "more"
        refute File.exists?(Path.join(expected, ".DS_Store"))
      else
        # Within the archive the budget still holds the scope; changed
        # contents need a fresh acknowledgement.
        assert %{status: "incomplete", removed_count: 0} =
                 WorkspaceCleanup.process_session(config, ctx.db, key)

        assert File.read!(path) == "more"

        assert %{acknowledged_losses: [_]} = call.(%{acknowledge_loss: true})
        assert %{status: "completed"} = WorkspaceCleanup.process_session(config, ctx.db, key)
        assert %{retired_sessions: [%{archive_path: nil, cleanup: "completed"}]} = call.(%{})
        refute File.exists?(expected)
      end

      refute File.exists?(ctx.workspace)
    end
  end

  test "repeated failures grow the retry interval and doctor groups reasons", ctx do
    retire(ctx)
    config = Map.put(ctx.config, :workspace_cleanup_runner, fn _, _, _ -> {"offline", 255} end)
    WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    {:ok, [[first]]} =
      DB.query(ctx.db, "SELECT nextAt FROM retired_workspace_cleanup WHERE sessionKey=?1", [
        ctx.session.session_key
      ])

    WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

    {:ok, [[second, attempts]]} =
      DB.query(
        ctx.db,
        "SELECT nextAt,attempts FROM retired_workspace_cleanup WHERE sessionKey=?1",
        [ctx.session.session_key]
      )

    assert attempts == 2
    assert second - first >= 300_000

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO retired_workspace_cleanup(sessionKey,reason) SELECT 'other',reason FROM retired_workspace_cleanup WHERE sessionKey=?1",
        [ctx.session.session_key]
      )

    assert %{count: 2, reasons: [%{count: 2, reason: reason}]} = WorkspaceCleanup.health(ctx.db)
    assert reason =~ "cleanup_command_failed"
  end

  describe "uncaptured work is held, never silently removed" do
    test "a commit on no remote ref holds removal and is named with its remedy path", ctx do
      repo = init_repo(ctx.workspace, "tb/repo")
      commit(repo, "work.txt", "unpushed")
      File.write!(Path.join(ctx.workspace, "scratch"), "discard")
      retire(ctx)

      report = WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

      assert report.status == "incomplete"
      assert Enum.any?(report.blockers, &(&1.reason == "uncaptured_work"))
      assert report.removed_count == 0
      # Held work leaves the base directory whole and nothing is deleted.
      refute File.exists?(repo)
      archive = archive_of(ctx)
      assert File.read!(Path.join(archive, "tb/repo/work.txt")) == "unpushed"
      assert File.read!(Path.join(archive, "scratch")) == "discard"

      assert {_, 0} =
               System.cmd("git", ["-C", Path.join(archive, "tb/repo"), "log", "--format=%s"])

      assert [%{"kind" => "git", "path" => "tb/repo", "detail" => detail}] =
               WorkspaceCleanup.held_losses(ctx.db, ctx.session.session_key)

      assert detail =~ "unpushed_commits=1"
      assert WorkspaceCleanup.health(ctx.db).count == 1
    end

    test "stashes, uncommitted changes and untracked files each hold removal", ctx do
      for {name, prepare} <- [
            {"stash", &stash_change/1},
            {"dirty", &dirty_change/1},
            {"untracked", &untracked_file/1}
          ] do
        repo = init_pushed_repo(ctx, name)
        prepare.(repo)
      end

      retire(ctx)
      report = WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)
      assert report.status == "incomplete"

      held = WorkspaceCleanup.held_losses(ctx.db, ctx.session.session_key)
      assert Enum.map(held, & &1["path"]) == ["dirty", "stash", "untracked"]
      assert Enum.at(held, 0)["detail"] =~ "modified=1"
      assert Enum.at(held, 1)["detail"] =~ "stashes=1"
      assert Enum.at(held, 2)["detail"] =~ "untracked=1"
      refute File.exists?(ctx.workspace)

      for name <- ["dirty", "stash", "untracked"],
          do: assert(File.dir?(Path.join([archive_of(ctx), name, ".git"])))

      assert File.read!(Path.join([archive_of(ctx), "dirty", "tracked.txt"])) == "changed"
      assert File.read!(Path.join([archive_of(ctx), "untracked", "new.txt"])) == "new"
    end

    test "a local branch with no upstream carrying an unpushed commit holds removal and is named",
         ctx do
      repo = init_pushed_repo(ctx, "branches")
      git!(repo, ["checkout", "-q", "-b", "feature-no-upstream"])
      commit(repo, "feature.txt", "only on this branch")
      git!(repo, ["checkout", "-q", "-"])
      retire(ctx)

      assert %{status: "incomplete"} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

      assert [%{"path" => "branches", "detail" => detail}] =
               WorkspaceCleanup.held_losses(ctx.db, ctx.session.session_key)

      assert detail =~ "unpushed_commits=1"
      assert detail =~ "unpushed_refs=heads/feature-no-upstream"
    end

    test "branches whose commits are all reachable from a remote ref do not hold removal", ctx do
      repo = init_pushed_repo(ctx, "reachable")
      git!(repo, ["branch", "no-upstream-but-pushed"])
      git!(repo, ["tag", "pushed-tag"])
      retire(ctx)

      assert %{status: "completed"} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

      refute File.exists?(ctx.workspace)
    end

    test "a detached HEAD in a linked worktree outside the workdir holds removal", ctx do
      repo = init_pushed_repo(ctx, "main-repo")
      outside = Path.join(ctx.base, "linked-worktree")
      git!(repo, ["worktree", "add", "-q", "--detach", outside])
      commit(outside, "detached.txt", "only on a detached HEAD")
      retire(ctx)

      assert %{status: "incomplete"} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

      assert [%{"path" => "main-repo", "detail" => detail}] =
               WorkspaceCleanup.held_losses(ctx.db, ctx.session.session_key)

      assert detail =~ "unpushed_refs=detached:"
    end

    test "a clean checkout with every commit on a remote ref is removed without ceremony", ctx do
      init_pushed_repo(ctx, "clean")
      File.write!(Path.join(ctx.workspace, "clean/ignored.log"), "ignored")
      File.write!(Path.join(ctx.workspace, "clean/.gitignore"), "ignored.log\n")
      {_, 0} = System.cmd("git", ["-C", Path.join(ctx.workspace, "clean"), "add", ".gitignore"])

      {_, 0} =
        System.cmd("git", ["-C", Path.join(ctx.workspace, "clean"), "commit", "-qm", "ignore"])

      {_, 0} =
        System.cmd("git", [
          "-C",
          Path.join(ctx.workspace, "clean"),
          "push",
          "-q",
          "origin",
          "HEAD"
        ])

      retire(ctx)

      assert %{status: "completed"} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

      refute File.exists?(ctx.workspace)
      assert WorkspaceCleanup.held_losses(ctx.db, ctx.session.session_key) == []
    end

    test "an in-workspace artifact with no stored content is archived, not lost", ctx do
      kept = Path.join(ctx.workspace, "reports/evidence.md")
      File.mkdir_p!(Path.dirname(kept))
      File.write!(kept, "evidence")
      artifact = artifact(ctx, kept)
      retire(ctx)

      assert %{status: "completed"} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

      archived = Artifacts.get(ctx.db, artifact.artifact_id)
      assert archived.state == "archived"
      assert File.read!(archived.home) == "evidence"
    end

    test "held work moves whole into the archive and its recorded artifacts' custody moves with it",
         ctx do
      kept = Path.join(ctx.workspace, "reports/evidence.md")
      File.mkdir_p!(Path.dirname(kept))
      File.write!(kept, "evidence")
      artifact = artifact(ctx, kept)
      repo = init_repo(ctx.workspace, "repo")
      commit(repo, "work.txt", "unpushed")
      retire(ctx)

      assert %{status: "incomplete"} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

      home = Path.join(archive_of(ctx), "reports/evidence.md")
      assert %{state: "archived", home: ^home} = Artifacts.get(ctx.db, artifact.artifact_id)
      assert File.read!(home) == "evidence"
      assert File.read!(Path.join(archive_of(ctx), "repo/work.txt")) == "unpushed"
      refute File.exists?(ctx.workspace)

      assert %{cleanup: "held", archive_path: archive} =
               WorkspaceCleanup.status(ctx.db, ctx.session.session_key)

      assert archive == archive_of(ctx)
      assert [%{"path" => "repo"}] = WorkspaceCleanup.held_losses(ctx.db, ctx.session.session_key)
    end

    test "acknowledgement records what was accepted and permits only that removal", ctx do
      repo = init_repo(ctx.workspace, "repo")
      commit(repo, "work.txt", "unpushed")
      retire(ctx)
      key = ctx.session.session_key

      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

      assert {:ok, [%{"path" => "repo"}]} =
               WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")

      assert %{status: "completed"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      refute File.exists?(ctx.workspace)

      {:ok, [[stored]]} =
        DB.query(ctx.db, "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1", [key])

      assert %{"acknowledged" => [%{"key" => "git:repo@" <> _, "by" => "user:owner", "at" => at}]} =
               JSON.decode!(stored)

      assert is_integer(at)
      assert {:error, :nothing_held} = WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")
    end

    test "work that appears after an acknowledgement is held again", ctx do
      first = init_repo(ctx.workspace, "first")
      commit(first, "a.txt", "a")
      retire(ctx)
      key = ctx.session.session_key
      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      assert {:ok, _} = WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")
      # The held workspace is now in its archive; new work appears there.
      second = init_repo(archive_of(ctx), "second")
      commit(second, "b.txt", "b")

      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      assert File.exists?(Path.join(second, "b.txt"))
      assert [%{"path" => "second"}] = WorkspaceCleanup.held_losses(ctx.db, key)
    end

    test "a fresh loss after acknowledgement in the archive is held again, and the artifact keeps its archive home",
         ctx do
      report = Path.join(ctx.workspace, "report.txt")
      File.write!(report, "recorded report")
      row = artifact(ctx, report)
      first = init_repo(ctx.workspace, "first")
      commit(first, "a.txt", "first commit")
      key = ctx.session.session_key

      assert %{retired_session_keys: [^key]} = retire_call(ctx, key, %{})
      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

      assert {:ok, [%{"path" => "first"}]} =
               WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")

      destination = archive_of(ctx)
      home = Path.join(destination, "report.txt")
      second = init_repo(destination, "second")
      commit(second, "b.txt", "new commit")

      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      assert [%{"path" => "second"}] = WorkspaceCleanup.held_losses(ctx.db, key)
      assert %{cleanup: "held", archive_path: ^destination} = WorkspaceCleanup.status(ctx.db, key)
      assert %{state: "archived", home: ^home} = Artifacts.get(ctx.db, row.artifact_id)
      assert File.read!(home) == "recorded report"
      assert File.read!(Path.join(second, "b.txt")) == "new commit"
      assert File.read!(Path.join(destination, "first/a.txt")) == "first commit"
      refute File.exists?(report)

      assert {:ok, [%{"path" => "second"}]} =
               WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")

      assert %{status: "completed"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      assert %{cleanup: "completed"} = WorkspaceCleanup.status(ctx.db, key)
      assert %{state: "archived", home: ^home} = Artifacts.get(ctx.db, row.artifact_id)
      assert File.read!(home) == "recorded report"
      # The acknowledged repositories are gone from the archive; the record stays.
      refute File.exists?(Path.join(destination, "first"))
      refute File.exists?(Path.join(destination, "second"))
      refute File.exists?(ctx.workspace)
    end

    test "new work in an acknowledged repository is held again", ctx do
      repo = init_repo(ctx.workspace, "repo")
      commit(repo, "a.txt", "a")
      retire(ctx)
      key = ctx.session.session_key
      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      assert {:ok, _} = WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")
      refute File.exists?(repo)
      repo = Path.join(archive_of(ctx), "repo")
      commit(repo, "b.txt", "b")

      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      assert File.read!(Path.join(repo, "b.txt")) == "b"
      assert [%{"path" => "repo", "detail" => detail}] = WorkspaceCleanup.held_losses(ctx.db, key)
      assert detail =~ "unpushed_commits=2"
    end

    for {change, filename, detail_field} <- [
          {:staged, "tracked.txt", "modified"},
          {:unstaged, "tracked.txt", "modified"},
          {:untracked, "-new file.txt", "untracked"}
        ] do
      test "#{change} file edited after acknowledgement is held again", ctx do
        repo = init_pushed_repo(ctx, "repo")
        filename = unquote(filename)
        path = Path.join(repo, filename)
        field = unquote(detail_field)
        File.write!(path, <<0, "original edit">>)
        if unquote(change) == :staged, do: git!(repo, ["add", "--", filename])
        retire(ctx)
        key = ctx.session.session_key

        assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

        assert {:ok, [%{"detail" => original}]} =
                 WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")

        # The held repository now lives in the archive; edit it there.
        refute File.exists?(path)
        repo = Path.join(archive_of(ctx), "repo")
        path = Path.join(repo, filename)
        File.write!(path, <<0, "a changed edit">>)
        if unquote(change) == :staged, do: git!(repo, ["add", "--", filename])

        assert %{ok: true, cleanup: "queued"} = WorkspaceCleanup.retry(ctx.db, key)

        assert %{status: "incomplete", removed_count: 0} =
                 WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

        assert File.read!(path) == <<0, "a changed edit">>
        assert [%{"detail" => changed}] = WorkspaceCleanup.held_losses(ctx.db, key)
        assert original =~ "#{field}=1"
        assert changed =~ "#{field}=1"
        assert original != changed

        assert {:ok, [_]} = WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")
        assert %{status: "completed"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      end
    end

    test "a bare repository and a clone that pushes to it inside the workdir are both held",
         ctx do
      origin = Path.join(ctx.workspace, "origin.git")
      {_, 0} = System.cmd("git", ["init", "-q", "--bare", origin])
      app = init_repo(ctx.workspace, "app")
      git!(app, ["remote", "add", "origin", origin])
      commit(app, "work.txt", "pushed only to a local bare remote")
      git!(app, ["push", "-q", "origin", "HEAD"])
      retire(ctx)

      assert %{status: "incomplete"} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, ctx.session.session_key)

      held =
        Map.new(WorkspaceCleanup.held_losses(ctx.db, ctx.session.session_key), &{&1["path"], &1})

      assert Map.keys(held) |> Enum.sort() == ["app", "origin.git"]
      assert held["app"]["detail"] =~ "workdir_remotes=origin"
      assert held["origin.git"]["detail"] =~ "bare=1"
      refute File.exists?(origin)
      assert File.dir?(Path.join([archive_of(ctx), "origin.git", "objects"]))

      assert File.read!(Path.join([archive_of(ctx), "app", "work.txt"])) ==
               "pushed only to a local bare remote"
    end

    test "a bare clone with an external linked worktree reports its work and stays in place",
         ctx do
      source = init_pushed_repo(ctx, "source")
      bare = Path.join(ctx.workspace, "bare.git")
      remote = Path.join(ctx.base, "remote-source.git")
      git!(source, ["clone", "-q", "--bare", remote, bare])
      git!(bare, ["fetch", "-q", "origin", "+refs/heads/*:refs/remotes/origin/*"])

      outside = Path.join(ctx.base, "bare-linked-worktree")
      git!(bare, ["worktree", "add", "-q", "--detach", outside])
      commit(outside, "detached.txt", "only on a detached HEAD")
      stash_change(outside)
      retire(ctx)
      key = ctx.session.session_key

      assert %{status: "incomplete", removed_count: 0} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

      assert [%{"path" => "bare.git", "detail" => detail}] =
               WorkspaceCleanup.held_losses(ctx.db, key)

      assert detail =~ "unpushed_refs=detached:"
      assert detail =~ "stash_entries=stash@{0}"

      # The worktree outside depends on the repository, so the held workspace
      # stays where it is and the report says why.
      assert File.exists?(bare)
      refute File.exists?(archive_of(ctx))
      status = WorkspaceCleanup.status(ctx.db, key)
      assert status.cleanup == "held"
      assert %{"reason" => "linked_worktree_outside", "path" => "bare.git"} in status.blockers
      assert Enum.any?(status.operator_actions, &(&1 =~ "linked worktree"))

      assert {_, 0} =
               System.cmd("git", ["-C", outside, "rev-parse", "--verify", "-q", "refs/stash"],
                 stderr_to_stdout: true
               )

      assert File.read!(Path.join(outside, "detached.txt")) == "only on a detached HEAD"
    end

    test "an absolute local remote resolves symlinks and dot segments before reachability", ctx do
      origin = Path.join(ctx.workspace, "origin.git")
      {_, 0} = System.cmd("git", ["init", "-q", "--bare", origin])
      symlink = Path.join(ctx.base, "origin-link")
      File.ln_s!(origin, symlink)

      dot_segments =
        ctx.base <>
          "/../" <>
          Path.basename(ctx.base) <>
          "/" <>
          Path.relative_to(origin, ctx.base)

      for {name, alias_path} <- [{"dot-segments", dot_segments}, {"symlink", symlink}] do
        repo = init_repo(ctx.workspace, name)
        git!(repo, ["remote", "add", "origin", alias_path])
        commit(repo, "work.txt", "pushed to #{name}")
        git!(repo, ["push", "-q", "origin", "HEAD:refs/heads/#{name}"])
      end

      retire(ctx)
      key = ctx.session.session_key
      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

      held = Map.new(WorkspaceCleanup.held_losses(ctx.db, key), &{&1["path"], &1["detail"]})
      assert held["dot-segments"] =~ "workdir_remotes=origin"
      assert held["dot-segments"] =~ "unpushed_commits=1"
      assert held["symlink"] =~ "workdir_remotes=origin"
      assert held["symlink"] =~ "unpushed_commits=1"
    end

    test "structured loss details include every unpushed ref and stash entry", ctx do
      repo = init_pushed_repo(ctx, "repo")
      commit(repo, "feature.txt", "unpushed")

      for n <- 0..11 do
        git!(repo, ["branch", "feature-#{n}"])
        File.write!(Path.join(repo, "tracked.txt"), "stashed change #{n}")
        git!(repo, ["stash"])
      end

      retire(ctx)
      key = ctx.session.session_key
      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      assert [%{"detail" => detail}] = WorkspaceCleanup.held_losses(ctx.db, key)
      assert [_, refs] = Regex.run(~r/unpushed_refs=(\S+)/, detail)
      assert [_, stashes] = Regex.run(~r/stash_entries=(\S+)/, detail)
      assert Enum.count(String.split(refs, ",")) == 13

      assert Enum.sort(String.split(stashes, ",")) ==
               Enum.sort(for n <- 0..11, do: "stash@{#{n}}")

      for n <- 0..11 do
        assert "heads/feature-#{n}" in String.split(refs, ",")
      end
    end

    test "retire --acknowledge-loss releases a stuck hold through the real worker", ctx do
      repo = init_repo(ctx.workspace, "repo")
      commit(repo, "work.txt", "unpushed")
      key = ctx.session.session_key

      retire_call = fn params ->
        Gateway.handlers(ctx.config)["retire"].(%{
          origin: "user:owner",
          principal: {:user, "owner"},
          session_key: key,
          params: params
        })
      end

      assert %{code: "invalid"} = retire_call.(%{acknowledge_loss: true})
      retire(ctx)

      for _ <- 1..3 do
        assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      end

      assert %{cleanup: "held", blocker_state: "stuck", next_attempt_at: nil} =
               WorkspaceCleanup.status(ctx.db, key)

      assert %{held_losses: [%{"path" => "repo", "session_key" => ^key}]} = retire_call.(%{})
      refute File.exists?(repo)
      assert File.read!(Path.join(archive_of(ctx), "repo/work.txt")) == "unpushed"

      worker = start_supervised!({WorkspaceCleanup, config: ctx.config})

      assert %{acknowledged_losses: [%{"path" => "repo"}]} =
               retire_call.(%{acknowledge_loss: true})

      :sys.get_state(worker)

      assert [%{cleanup: "completed", archive_path: nil, attempts: 4}] =
               WorkspaceCleanup.statuses(ctx.db, "owner", ctx.config)

      refute File.exists?(ctx.workspace)
      refute File.exists?(archive_of(ctx))
    end

    test "a held workspace archived whole finishes in its archive after acknowledgement and keeps its records",
         ctx do
      report = Path.join(ctx.workspace, "report.md")
      File.write!(report, "evidence")
      row = artifact(ctx, report)
      File.write!(Path.join(ctx.workspace, "notes.txt"), "unrecorded notes")
      repo = init_repo(ctx.workspace, "repo")
      commit(repo, "work.txt", "unpushed")
      retire(ctx)
      key = ctx.session.session_key
      archive = archive_of(ctx)

      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      refute File.exists?(ctx.workspace)
      assert File.read!(Path.join(archive, "repo/work.txt")) == "unpushed"

      {:ok, [[stored]]} =
        DB.query(ctx.db, "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1", [key])

      assert %{"held_archive" => true, "harness_history_moved" => true} = JSON.decode!(stored)

      # Harness history already moved into the archive is never cleaned out.
      history = Path.join(archive, ".tightbeam-harness-history/codex/rollout-x-thread.jsonl")
      File.mkdir_p!(Path.dirname(history))
      File.write!(history, "thread")

      # Still held in the archive until acknowledged.
      assert %{ok: true} = WorkspaceCleanup.retry(ctx.db, key)
      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      assert File.read!(Path.join(archive, "repo/work.txt")) == "unpushed"
      assert [%{"path" => "repo"}] = WorkspaceCleanup.held_losses(ctx.db, key)

      assert {:ok, [%{"path" => "repo"}]} =
               WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")

      assert %{status: "completed"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

      home = Path.join(archive, "report.md")
      assert %{state: "archived", home: ^home} = Artifacts.get(ctx.db, row.artifact_id)
      assert File.read!(home) == "evidence"
      assert File.read!(Path.join(archive, "notes.txt")) == "unrecorded notes"
      assert File.read!(history) == "thread"
      refute File.exists?(Path.join(archive, "repo"))

      assert %{cleanup: "completed", archive_path: ^archive} =
               WorkspaceCleanup.status(ctx.db, key)
    end

    test "a stuck hold written by an earlier release is archived whole by the worker", ctx do
      repo = init_repo(ctx.workspace, "repo")
      commit(repo, "work.txt", "unpushed")
      retire(ctx)
      key = ctx.session.session_key

      # The row as an earlier release left it: stuck, never retried, its
      # workspace still in the base directory.
      old_report =
        JSON.encode!(%{
          "removed_count" => 0,
          "blockers" => ["uncaptured_work", "cleanup_command_failed"],
          "blocker_details" => [
            %{"reason" => "uncaptured_work", "path" => "git:repo"},
            %{"reason" => "cleanup_command_failed", "exit" => 2}
          ],
          "losses" => [
            %{"kind" => "git", "path" => "repo", "detail" => "unpushed_commits=1 state=old"}
          ],
          "archive_created" => false,
          "unrecorded" => [],
          "blocker_signature" => [
            ["cleanup_command_failed", nil],
            ["uncaptured_work", "git:repo"]
          ],
          "blocker_streak" => 3,
          "stuck" => true
        })

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE retired_workspace_cleanup SET completed=0, attempts=3, nextAt=0, reason='stuck: cleanup_command_failed, uncaptured_work', report=?2 WHERE sessionKey=?1",
          [key, old_report]
        )

      worker = start_supervised!({WorkspaceCleanup, config: ctx.config})
      send(worker, :drain)
      :sys.get_state(worker)

      refute File.exists?(ctx.workspace)
      assert File.read!(Path.join(archive_of(ctx), "repo/work.txt")) == "unpushed"
      assert %{cleanup: "held", attempts: 4} = WorkspaceCleanup.status(ctx.db, key)
      assert [%{"path" => "repo"}] = WorkspaceCleanup.held_losses(ctx.db, key)

      # Archived and stuck, it is not taken again.
      send(worker, :drain)
      :sys.get_state(worker)
      assert %{attempts: 4} = WorkspaceCleanup.status(ctx.db, key)
    end

    test "cleanup write-back preserves consent and retry recorded during a scan", ctx do
      repo = init_repo(ctx.workspace, "repo")
      commit(repo, "work.txt", "original")
      key = ctx.session.session_key
      retire(ctx)
      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      repo = Path.join(archive_of(ctx), "repo")

      parent = self()

      config =
        Map.put(ctx.config, :workspace_cleanup_runner, fn invocation, script, manifest ->
          send(parent, {:scanning, self()})

          receive do
            :continue -> WorkspaceCleanup.system_runner(invocation, script, manifest)
          end
        end)

      scan = Task.async(fn -> WorkspaceCleanup.process_session(config, ctx.db, key) end)
      assert_receive {:scanning, runner}, 5_000

      assert {:ok, [%{"path" => "repo"}]} =
               WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")

      assert %{ok: true} = WorkspaceCleanup.retry(ctx.db, key, "user:owner")
      File.write!(Path.join(repo, "work.txt"), "changed during scan")
      send(runner, :continue)
      assert %{status: "incomplete"} = Task.await(scan, 10_000)

      assert %{cleanup: "queued", next_attempt_at: 0} = WorkspaceCleanup.status(ctx.db, key)

      assert {:ok, [[stored]]} =
               DB.query(
                 ctx.db,
                 "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1",
                 [
                   key
                 ]
               )

      assert %{
               "acknowledged" => [%{"key" => "git:repo@" <> _, "by" => "user:owner"}],
               "retry_requested" => %{"by" => "user:owner"}
             } = saved = JSON.decode!(stored)

      refute Map.has_key?(saved, "retry_outcome")

      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      assert %{cleanup: "held"} = WorkspaceCleanup.status(ctx.db, key)
      assert File.read!(Path.join(repo, "work.txt")) == "changed during scan"
    end
  end

  describe "a retire removes the whole subtree, so each session is checked" do
    test "a closed child's unpushed commit is held and the result lists the child", ctx do
      {child, child_workspace} = child_session(ctx, "closed-child", ctx.session.session_key)
      child_repo = init_repo(child_workspace, "repo")
      commit(child_repo, "work.txt", "child work")
      root_key = ctx.session.session_key

      result = retire_call(ctx, root_key, %{keep_open_descendants: true})

      assert result.retired_session_keys |> Enum.sort() ==
               Enum.sort([root_key, child.session_key])

      names = Map.new(result.retired_sessions, &{&1.session_key, &1.display_name})
      assert names == %{root_key => "Example", child.session_key => "Closed child"}

      assert %{status: "completed"} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, root_key)

      assert %{status: "incomplete"} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, child.session_key)

      refute File.exists?(child_repo)

      child_archive =
        WorkspaceCleanup.archive_destination(%{ssh: nil, base_dir: ctx.base}, child.session_key)

      assert File.read!(Path.join(child_archive, "repo/work.txt")) == "child work"

      assert %{held_losses: [held]} = retire_call(ctx, root_key, %{})
      assert %{"session_key" => key, "display_name" => "Closed child", "path" => "repo"} = held
      assert key == child.session_key
    end

    test "a protected descendant is kept with its subtree and its workspace is untouched", ctx do
      ensure_main_session(ctx.db, "owner")
      {holder, holder_workspace} = child_session(ctx, "holder", ctx.session.session_key)
      {grandchild, _} = child_session(ctx, "grandchild", holder.session_key)
      repo = init_repo(holder_workspace, "repo")
      commit(repo, "work.txt", "holder work")

      {:ok, []} =
        DB.query(
          ctx.db,
          "INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt) VALUES ('open-one','Ship',?1,?2,1)",
          [holder.session_key, ctx.session.session_key]
        )

      assert %{code: "open_descendants"} = retire_call(ctx, ctx.session.session_key, %{})
      result = retire_call(ctx, ctx.session.session_key, %{keep_open_descendants: true})

      assert result.retired_session_keys == [ctx.session.session_key]
      assert Org.get(ctx.db, holder.session_key).state == "active"
      assert Org.get(ctx.db, grandchild.session_key).state == "active"
      assert File.read!(Path.join(repo, "work.txt")) == "holder work"
    end

    test "the preview lists every session and its scan and changes nothing", ctx do
      ensure_main_session(ctx.db, "owner")
      {child, child_workspace} = child_session(ctx, "closed-child", ctx.session.session_key)
      {holder, _} = child_session(ctx, "holder", ctx.session.session_key)
      repo = init_repo(child_workspace, "repo")
      commit(repo, "work.txt", "child work")

      {:ok, []} =
        DB.query(
          ctx.db,
          "INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt) VALUES ('open-one','Ship',?1,?2,1)",
          [holder.session_key, ctx.session.session_key]
        )

      before = DB.query(ctx.db, "SELECT sessionKey,state FROM sessions ORDER BY sessionKey")
      cleanup_rows = "SELECT COUNT(*) FROM retired_workspace_cleanup"
      {:ok, [[0]]} = DB.query(ctx.db, cleanup_rows)

      preview = retire_call(ctx, ctx.session.session_key, %{dry_run: true})

      assert %{dry_run: true, requires_keep_open_descendants: true, sessions_with_held_work: 1} =
               preview

      by_key = Map.new(preview.would_retire, &{&1.session_key, &1})

      assert Map.keys(by_key) |> Enum.sort() ==
               Enum.sort([ctx.session.session_key, child.session_key])

      assert %{scan: "ok", losses: []} = by_key[ctx.session.session_key]

      assert %{scan: "ok", display_name: "Closed child", losses: [%{kind: "git", path: "repo"}]} =
               by_key[child.session_key]

      assert [%{session_key: kept}] = preview.would_keep
      assert kept == holder.session_key

      assert before ==
               DB.query(ctx.db, "SELECT sessionKey,state FROM sessions ORDER BY sessionKey")

      assert {:ok, [[0]]} = DB.query(ctx.db, cleanup_rows)
      assert File.read!(Path.join(repo, "work.txt")) == "child work"
      assert Org.get(ctx.db, ctx.session.session_key).state == "active"
    end
  end

  describe "session-sized data never rides on the command line" do
    # Linux refuses one exec argument longer than MAX_ARG_STRLEN (32 pages,
    # 131,072 bytes) with E2BIG before the script runs a single line.
    @max_arg_strlen 131_072

    test "an acknowledgement list longer than one argument still completes the cleanup", ctx do
      repo = init_repo(ctx.workspace, "repo")
      commit(repo, "work.txt", "unpushed")
      File.write!(Path.join(ctx.workspace, "notes.txt"), "unrecorded notes")
      retire(ctx)
      key = ctx.session.session_key

      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

      assert {:ok, [%{"path" => "repo"}]} =
               WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")

      # The real acknowledgement sits behind enough older ones to pass the limit,
      # so the cleanup can finish only if every key reaches the script.
      {:ok, [[stored]]} =
        DB.query(ctx.db, "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1", [key])

      %{"acknowledged" => [real]} = report = JSON.decode!(stored)

      padding =
        for n <- 1..1_200 do
          %{"key" => "git:" <> String.duplicate("old", 40) <> "/#{n}@0", "by" => "user:owner"}
        end

      acknowledged = padding ++ [real]
      assert byte_size(Enum.map_join(acknowledged, "\n", & &1["key"])) > @max_arg_strlen

      {:ok, _} =
        DB.query(ctx.db, "UPDATE retired_workspace_cleanup SET report=?2 WHERE sessionKey=?1", [
          key,
          JSON.encode!(Map.put(report, "acknowledged", acknowledged))
        ])

      assert %{status: "completed", command_exit: 0} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, key)

      archive = archive_of(ctx)
      refute File.exists?(Path.join(archive, "repo"))
      assert File.read!(Path.join(archive, "notes.txt")) == "unrecorded notes"
    end

    # The ssh route runs `sh -lc`, so the remote user's login profile runs
    # before the script and shares its standard input. These read some of it
    # first, as such a profile may: all of it, or its first line.
    @profile_reads ["cat >/dev/null", "read -r _"]

    defp reading_profile(read) do
      fn invocation, script, input ->
        WorkspaceCleanup.system_runner(
          ["sh", "-c", read <> "; exec \"$@\"", "profile" | invocation],
          script,
          input
        )
      end
    end

    test "a cleanup whose input a login profile read first stops before it removes anything",
         ctx do
      kept = Path.join(ctx.workspace, ".cache/kept.txt")
      File.mkdir_p!(Path.dirname(kept))
      File.write!(kept, "recorded")
      artifact(ctx, kept)
      retire(ctx)
      key = ctx.session.session_key

      for read <- @profile_reads do
        config = Map.put(ctx.config, :workspace_cleanup_runner, reading_profile(read))

        assert %{status: status, command_exit: 65} =
                 WorkspaceCleanup.process_session(config, ctx.db, key)

        assert File.read!(kept) == "recorded"
        refute status == "completed"
      end

      assert %{status: "completed"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      assert File.read!(Path.join(archive_of(ctx), ".cache/kept.txt")) == "recorded"
    end

    test "a profile read that ends inside a value spelled like the first line still stops the cleanup",
         ctx do
      # What is left after such a read starts with a line that reads BEGIN.
      kept = Path.join(ctx.workspace, ".cache/BEGIN")
      File.mkdir_p!(Path.dirname(kept))
      File.write!(kept, "recorded")
      artifact(ctx, kept)
      retire(ctx)
      key = ctx.session.session_key
      read = "dd bs=#{byte_size("BEGIN\nK .cache/")} count=1 of=/dev/null 2>/dev/null"
      config = Map.put(ctx.config, :workspace_cleanup_runner, reading_profile(read))

      assert %{status: status, command_exit: 65} =
               WorkspaceCleanup.process_session(config, ctx.db, key)

      refute status == "completed"
      assert File.read!(kept) == "recorded"
    end

    test "a cleanup whose input is cut off before its end stops before it removes anything",
         ctx do
      for name <- ["a.txt", "b.txt"] do
        path = Path.join(ctx.workspace, ".cache/" <> name)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "recorded")
        artifact(ctx, path)
      end

      retire(ctx)
      key = ctx.session.session_key

      # The script receives its input only up to the end of the first value.
      cut_short = fn invocation, script, input ->
        [first, second | _] = String.split(input, "\n")
        keep = byte_size(first) + 1 + byte_size(second) + 1

        WorkspaceCleanup.system_runner(
          ["sh", "-c", "head -c #{keep} | \"$@\"", "cut" | invocation],
          script,
          input
        )
      end

      config = Map.put(ctx.config, :workspace_cleanup_runner, cut_short)

      assert %{status: status, command_exit: 65} =
               WorkspaceCleanup.process_session(config, ctx.db, key)

      refute status == "completed"

      for name <- ["a.txt", "b.txt"],
          do: assert(File.read!(Path.join(ctx.workspace, ".cache/" <> name)) == "recorded")
    end

    test "a history move whose input a login profile read first moves nothing and is retried",
         ctx do
      retire(ctx)
      key = ctx.session.session_key
      machine = Placement.local_host_name()

      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO harness_pointers(sessionKey,harnessSessionId,sourceSessionRef,harness,machine,reason,createdAt) VALUES(?1,'thread-1','ref','codex',?2,'created',1)",
          [key, machine]
        )

      rollout =
        Path.join([ctx.base, "homes", machine, "codex", "sessions", "rollout-1-thread-1.jsonl"])

      File.mkdir_p!(Path.dirname(rollout))
      File.write!(rollout, "thread")

      for read <- @profile_reads do
        config = Map.put(ctx.config, :workspace_cleanup_runner, reading_profile(read))
        assert :retry = WorkspaceCleanup.process_history(config, ctx.db, key)
        assert File.read!(rollout) == "thread"

        {:ok, [[stored]]} =
          DB.query(ctx.db, "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1", [
            key
          ])

        refute Map.has_key?(JSON.decode!(stored || "{}"), "harness_history_moved")
      end

      assert :ok = WorkspaceCleanup.process_history(ctx.config, ctx.db, key)
      refute File.exists?(rollout)
    end

    test "a harness history list longer than one argument still moves", ctx do
      retire(ctx)
      key = ctx.session.session_key
      machine = Placement.local_host_name()
      ids = for n <- 1..700, do: "thread-#{n}-" <> String.duplicate("x", 190)
      assert byte_size(Enum.map_join(ids, "\n", &("codex " <> &1))) > @max_arg_strlen

      for id <- ids do
        {:ok, _} =
          DB.query(
            ctx.db,
            "INSERT INTO harness_pointers(sessionKey,harnessSessionId,sourceSessionRef,harness,machine,reason,createdAt) VALUES(?1,?2,'ref','codex',?3,'created',1)",
            [key, id, machine]
          )
      end

      rollout =
        Path.join([
          ctx.base,
          "homes",
          machine,
          "codex",
          "sessions",
          "rollout-1-#{List.last(ids)}.jsonl"
        ])

      File.mkdir_p!(Path.dirname(rollout))
      File.write!(rollout, "thread")

      assert :ok = WorkspaceCleanup.process_history(ctx.config, ctx.db, key)
      refute File.exists?(rollout)

      assert File.read!(
               Path.join([
                 archive_of(ctx),
                 ".tightbeam-harness-history",
                 "codex",
                 "sessions",
                 Path.basename(rollout)
               ])
             ) == "thread"

      {:ok, [[stored]]} =
        DB.query(ctx.db, "SELECT report FROM retired_workspace_cleanup WHERE sessionKey=?1", [key])

      assert %{"harness_history_moved" => true} = JSON.decode!(stored)
    end

    test "the command line is the same whatever the session holds, on both routes", ctx do
      retire(ctx)
      key = ctx.session.session_key
      parent = self()

      runner = fn invocation, _script, input ->
        send(parent, {:ran, invocation, input})
        {"DONE\t0\n", 0}
      end

      small = %{
        acknowledged: ["git:a@1"],
        history: [{"codex", "t1"}],
        sandbox_kept: [{"claude", "projects/small"}],
        kept: 1
      }

      large = %{
        acknowledged: for(n <- 1..2_000, do: "git:large/#{n}@" <> String.duplicate("f", 40)),
        history: for(n <- 1..2_000, do: {"claude", "large-thread-#{n}"}),
        sandbox_kept: for(n <- 1..2_000, do: {"claude", "projects/large-kept-#{n}"}),
        kept: 2_000
      }

      local_hosts = Placement.hosts(ctx.base, ctx.db)
      local = Map.fetch!(local_hosts, Placement.local_host_name())

      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO hosts(name,ssh,baseDir) VALUES('remote-box','remote-box.example','/remote/base')"
        )

      remote = %{ssh: "remote-box.example", base_dir: "/remote/base", cli_bin: nil}

      for {host_name, host} <- [{Placement.local_host_name(), local}, {"remote-box", remote}] do
        {:ok, _} =
          DB.query(ctx.db, "UPDATE sessions SET host=?2 WHERE sessionKey=?1", [key, host_name])

        workspace = Placement.host_workdir_path(host, key)

        [{small_argv, small_input, _}, {large_argv, large_input, large_kept}] =
          for {data, size} <- [{small, "small"}, {large, "large"}] do
            kept = record_kept(ctx, workspace, "#{host_name}-#{size}", data.kept)

            WorkspaceCleanup.reap(ctx.db,
              session_key: key,
              host_name: host_name,
              host: host,
              hosts: local_hosts,
              workspace: workspace,
              archive_path: WorkspaceCleanup.archive_destination(host, key),
              acknowledged_losses: data.acknowledged,
              harness_history: %{
                homes: "/homes",
                sandbox: %{root: "/sandboxes/retired", kept: data.sandbox_kept},
                entries: data.history
              },
              runner: runner
            )

            assert_receive {:ran, argv, input}
            {argv, input, kept}
          end

        assert large_argv == small_argv
        assert Enum.all?(large_argv, &(byte_size(&1) < div(@max_arg_strlen, 2)))
        if host.ssh, do: assert(["ssh" | _] = large_argv), else: assert(["sh" | _] = large_argv)

        for value <-
              large.acknowledged ++
                Enum.map(large.history, fn {_, id} -> id end) ++
                Enum.map(large.sandbox_kept, fn {_, path} -> path end) ++ large_kept do
          refute Enum.any?(large_argv, &String.contains?(&1, value))
          assert String.contains?(large_input, value)
        end

        refute small_input == large_input
      end
    end
  end

  describe "cleanup database work stays bounded whatever the session holds" do
    # Forwards every call to the real database and reports, for each
    # transaction, how many artifacts it moved into the archive, and for each
    # paged read of artifacts, how SQLite plans it.
    defmodule CountingDB do
      use GenServer
      alias Tightbeam.DB.Txn

      def start_link({db, parent}), do: GenServer.start_link(__MODULE__, {db, parent})
      def init(state), do: {:ok, state}

      def handle_call({:query, sql, params} = request, _from, {db, parent} = state) do
        if String.contains?(sql, "ORDER BY artifactId LIMIT") do
          {:ok, plan} =
            GenServer.call(db, {:query, "EXPLAIN QUERY PLAN " <> sql, params}, :infinity)

          send(parent, {:artifact_page_plan, Enum.map_join(plan, "; ", &List.last/1)})
        end

        {:reply, GenServer.call(db, request, :infinity), state}
      end

      def handle_call({:transaction, fun}, _from, {db, parent} = state) do
        counted = fn txn ->
          [[before]] = Txn.q(txn, "SELECT count(*) FROM artifacts WHERE state='archived'")
          result = fun.(txn)
          [[now]] = Txn.q(txn, "SELECT count(*) FROM artifacts WHERE state='archived'")
          if now != before, do: send(parent, {:archived_in_one_transaction, now - before})
          result
        end

        {:reply, GenServer.call(db, {:transaction, counted}, :infinity), state}
      end

      def handle_call(request, _from, {db, _parent} = state),
        do: {:reply, GenServer.call(db, request, :infinity), state}
    end

    defp seed_artifacts(ctx, count, relative) do
      {:ok, _} =
        DB.query(
          ctx.db,
          """
          WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i < ?1)
          INSERT INTO artifacts(artifactId, kind, title, createdBySession, workItemId, originPath,
                                recordedTurnEvidence, state, createdAt, updatedAt)
          SELECT printf('art_seed_%08d', i), 'data', 'seeded', ?2, 'cleanup-work',
                 ?3 || '/' || replace(?4, '#', i), 'none', 'in-workspace', 1, 1
          FROM seq
          """,
          [count, ctx.session.session_key, ctx.workspace, relative]
        )

      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO artifact_version_floors(artifactId,rowVersion) SELECT artifactId,1 FROM artifacts WHERE artifactId LIKE 'art_seed_%'"
        )
    end

    test "a retired session whose many artifacts are all missing finishes within the database deadline",
         ctx do
      # The shape that stalled a live gateway: tens of thousands of recorded
      # files, none left in the archive. The runner prints exactly what the
      # cleanup script prints for it (one artifact_missing line per path).
      count = 30_000
      seed_artifacts(ctx, count, "data/d#/f#.json")
      File.rm_rf!(ctx.workspace)
      history = Path.join(archive_of(ctx), ".tightbeam-harness-history")
      File.mkdir_p!(history)
      retire(ctx)

      output =
        Enum.map_join(1..count, fn i ->
          "E\tartifact_missing\t" <> Base.encode16("data/d#{i}/f#{i}.json", case: :lower) <> "\n"
        end) <> "A\nM\nDONE\t0\n"

      config =
        Map.put(ctx.config, :workspace_cleanup_runner, fn _invocation, _script, _input ->
          {output, 0}
        end)

      # Every database call, the owner's transaction deadline included, gets
      # two seconds, room for a loaded machine; one transaction over all the
      # artifacts takes far longer.
      Application.put_env(:tightbeam, :db_call_timeout_ms, 2_000)
      on_exit(fn -> Application.delete_env(:tightbeam, :db_call_timeout_ms) end)

      assert %{status: "completed", blockers: blockers} =
               WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

      assert length(blockers) == count
      assert Enum.all?(blockers, &(&1.reason == "artifact_missing"))

      # Missing files never invent custody.
      assert {:ok, [["in-workspace", ^count]]} =
               DB.query(ctx.db, "SELECT state, count(*) FROM artifacts GROUP BY state")

      assert %{cleanup: "completed"} = WorkspaceCleanup.status(ctx.db, ctx.session.session_key)
    end

    test "each page of artifacts is read from where the last one ended", ctx do
      seed_artifacts(ctx, 1_000, "data/f#.txt")
      retire(ctx)
      {:ok, counting} = CountingDB.start_link({ctx.db, self()})

      config =
        ctx.config
        |> Map.put(:workspace_cleanup_batch_size, 100)
        |> Map.put(:workspace_cleanup_runner, fn _invocation, _script, _input ->
          {"A\nM\nDONE\t0\n", 0}
        end)

      WorkspaceCleanup.process_session(config, counting, ctx.session.session_key)

      # A page that walked the index from its start would read every earlier
      # artifact again, so a session's reads would grow with its square. Only
      # the first page of each read (the artifacts to keep, then those already
      # archived) starts at the beginning; every later page seeks.
      plans = collect_page_plans()
      {scans, seeks} = Enum.split_with(plans, &(&1 =~ "SCAN artifacts"))
      assert length(scans) <= 2
      assert length(seeks) >= 9

      for plan <- seeks do
        assert plan =~ "SEARCH artifacts USING INDEX sqlite_autoindex_artifacts_1 (artifactId>?)"
      end
    end

    test "custody moves at most one batch of artifacts per transaction", ctx do
      count = 600
      batch = 100

      for dir <- 1..6, file <- 1..100 do
        path = Path.join(ctx.workspace, "data/d#{dir}/f#{file}.txt")
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "file #{dir}/#{file}")
      end

      seed_artifacts(ctx, count, "data/d#/f.txt")
      # Point each seeded row at one of the files written above.
      {:ok, _} =
        DB.query(
          ctx.db,
          """
          UPDATE artifacts SET originPath=?1 || '/data/d' || ((CAST(substr(artifactId,10) AS INTEGER) - 1) / 100 + 1)
                 || '/f' || ((CAST(substr(artifactId,10) AS INTEGER) - 1) % 100 + 1) || '.txt'
          WHERE artifactId LIKE 'art_seed_%'
          """,
          [ctx.workspace]
        )

      retire(ctx)
      {:ok, counting} = CountingDB.start_link({ctx.db, self()})
      config = Map.put(ctx.config, :workspace_cleanup_batch_size, batch)

      assert %{status: "completed"} =
               WorkspaceCleanup.process_session(config, counting, ctx.session.session_key)

      moved = collect_archived_counts()
      assert Enum.sum(moved) == count
      assert Enum.max(moved) <= batch
      assert length(moved) >= div(count, batch)

      {:ok, homes} = DB.query(ctx.db, "SELECT state, home FROM artifacts")
      assert Enum.all?(homes, fn [state, home] -> state == "archived" and File.regular?(home) end)
    end

    test "a pass cut short between custody batches is finished by the next without losing files or publishing twice",
         ctx do
      # Regenerable files are removed unless a record protects them, so a
      # moved artifact the next pass forgot would lose its file.
      rows =
        for name <- ~w(a b c) do
          path = Path.join(ctx.workspace, ".cache/#{name}.txt")
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, "recorded #{name}")
          artifact(ctx, path)
        end

      retire(ctx)
      key = ctx.session.session_key
      config = Map.put(ctx.config, :workspace_cleanup_batch_size, 1)

      # The second custody batch fails, as a crash between batches would.
      :ok =
        DB.execute(ctx.db, """
        CREATE TEMP TRIGGER interrupt_second_batch BEFORE UPDATE OF state ON artifacts
        WHEN NEW.state='archived' AND (SELECT count(*) FROM artifacts WHERE state='archived') >= 1
        BEGIN SELECT RAISE(ABORT, 'interrupted'); END
        """)

      assert %{status: "incomplete", blockers: [%{reason: "cleanup_failed"}]} =
               WorkspaceCleanup.process_session(config, ctx.db, key)

      assert {:ok, [[1]]} =
               DB.query(ctx.db, "SELECT count(*) FROM artifacts WHERE state='archived'")

      :ok = DB.execute(ctx.db, "DROP TRIGGER interrupt_second_batch")

      assert %{status: "completed"} = WorkspaceCleanup.process_session(config, ctx.db, key)

      archive = archive_of(ctx)

      for {row, name} <- Enum.zip(rows, ~w(a b c)) do
        home = Path.join(archive, ".cache/#{name}.txt")
        assert %{state: "archived", home: ^home} = Artifacts.get(ctx.db, row.artifact_id)
        assert File.read!(home) == "recorded #{name}"

        # One version step per transition: each was published exactly once.
        assert {:ok, [[2]]} =
                 DB.query(
                   ctx.db,
                   "SELECT rowVersion FROM artifact_version_floors WHERE artifactId=?1",
                   [row.artifact_id]
                 )
      end
    end

    test "a batch size that is not a positive integer stops the pass before any change", ctx do
      File.write!(Path.join(ctx.workspace, "notes.txt"), "kept")
      retire(ctx)
      config = Map.put(ctx.config, :workspace_cleanup_batch_size, 0)

      assert %{status: "incomplete", blockers: [%{reason: "cleanup_failed", detail: detail}]} =
               WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

      assert detail =~ "workspace_cleanup_batch_size"
      assert File.read!(Path.join(ctx.workspace, "notes.txt")) == "kept"
    end
  end

  describe "a cleanup released to an operator outside Tightbeam" do
    setup do
      start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})
      :ok
    end

    defp release_call(ctx, user, params) do
      Gateway.handlers(ctx.config)["workspace-cleanup"].(%{
        origin: "user:#{user}",
        principal: {:user, user},
        params: Map.put(params, :action, "release")
      })
    end

    defp cleanup_row(ctx, key \\ nil) do
      {:ok, [row]} =
        DB.query(
          ctx.db,
          "SELECT completed,nextAt,reason,archivePath,report,attempts FROM retired_workspace_cleanup WHERE sessionKey=?1",
          [key || ctx.session.session_key]
        )

      row
    end

    # The failure mode a release is for: every attempt fails the same way
    # and the cleanup is marked stuck.
    defp stuck_cleanup(ctx) do
      retire(ctx)
      config = Map.put(ctx.config, :workspace_cleanup_stuck_attempts, 1)
      runner = fn _invocation, _script, _input -> {"", 7} end
      config = Map.put(config, :workspace_cleanup_runner, runner)

      assert %{status: "incomplete"} =
               WorkspaceCleanup.process_session(config, ctx.db, ctx.session.session_key)

      assert %{cleanup: "blocked", blocker_state: "stuck"} =
               WorkspaceCleanup.status(ctx.db, ctx.session.session_key)
    end

    test "the owner releases a stuck cleanup; it reads as released and nothing is touched",
         ctx do
      File.write!(Path.join(ctx.workspace, "notes.txt"), "left by the operator")
      stuck_cleanup(ctx)
      key = ctx.session.session_key
      [_, next_at, _, archive_path, _, attempts] = cleanup_row(ctx)
      assert is_binary(archive_path)
      reason = "cleaned outside Tightbeam from its rendered script"

      assert %{
               ok: true,
               session_key: ^key,
               cleanup: "released",
               released: %{by: "user:owner", at: at, reason: ^reason},
               archive_path: ^archive_path
             } = release_call(ctx, "owner", %{session_key: key, reason: reason})

      assert is_integer(at)
      assert [1, ^next_at, nil, ^archive_path, stored, ^attempts] = cleanup_row(ctx)

      assert %{"released" => %{"by" => "user:owner", "at" => ^at, "reason" => ^reason}} =
               JSON.decode!(stored)

      assert %{
               cleanup: "released",
               released: %{by: "user:owner", at: ^at, reason: ^reason},
               reasons: [],
               blockers: [],
               archive_path: ^archive_path,
               next_attempt_at: nil
             } = WorkspaceCleanup.status(ctx.db, key)

      handler = Gateway.handlers(ctx.config)["workspace-cleanup"]

      assert %{cleanups: [%{session_key: ^key, cleanup: "released", archive_path: ^archive_path}]} =
               handler.(%{
                 origin: "user:owner",
                 principal: {:user, "owner"},
                 params: %{action: "status"}
               })

      assert %{count: 0, reasons: [], by_state: by_state} = WorkspaceCleanup.health(ctx.db)
      assert by_state == %{}

      {:ok, [[event]]} =
        DB.query(
          ctx.db,
          "SELECT detail FROM lifecycle_events WHERE kind='retired_workspace_cleanup_released' AND subject=?1",
          [key]
        )

      assert %{"by" => "user:owner", "released_at" => ^at, "reason" => ^reason} =
               JSON.decode!(event)

      # No file was touched: the workspace stays as the operator left it.
      assert File.read!(Path.join(ctx.workspace, "notes.txt")) == "left by the operator"
      refute File.exists?(archive_path)

      # Releasing again answers with the same release and changes nothing.
      assert %{ok: true, cleanup: "released", released: %{at: ^at, reason: ^reason}} =
               release_call(ctx, "owner", %{session_key: key, reason: "a different reason"})

      assert [1, ^next_at, nil, ^archive_path, ^stored, ^attempts] = cleanup_row(ctx)

      # Retry and acknowledgement leave it released.
      assert %{
               code: "cleanup_released",
               cleanup: "released",
               released: %{by: "user:owner", reason: ^reason}
             } =
               handler.(%{
                 origin: "user:owner",
                 principal: {:user, "owner"},
                 params: %{action: "retry", session_key: key}
               })

      assert {:error, :nothing_held} = WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")
      assert WorkspaceCleanup.held_losses(ctx.db, key) == []
      assert [1, ^next_at, nil, ^archive_path, ^stored, ^attempts] = cleanup_row(ctx)
    end

    test "a released cleanup is never run again by a pass, the history move or relocation",
         ctx do
      report = Path.join(ctx.workspace, "report.md")
      File.write!(report, "evidence")
      row = artifact(ctx, report)
      repo = init_repo(ctx.workspace, "repo")
      commit(repo, "work.txt", "unpushed")
      retire(ctx)
      key = ctx.session.session_key

      # Held work moves whole into the archive and its record moves with it.
      assert %{status: "incomplete"} = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      archive = archive_of(ctx)
      assert %{state: "archived", home: home} = Artifacts.get(ctx.db, row.artifact_id)
      assert String.starts_with?(home, archive <> "/")

      assert [_ | _] = WorkspaceCleanup.held_losses(ctx.db, key)

      assert %{ok: true, cleanup: "released"} =
               release_call(ctx, "owner", %{session_key: key, reason: "kept by hand"})

      # The losses it held are the operator's now: none is held or acknowledged.
      assert WorkspaceCleanup.held_losses(ctx.db, key) == []
      assert {:error, :nothing_held} = WorkspaceCleanup.acknowledge(ctx.db, key, "user:owner")

      # As if its harness history had never moved: a history pass would be due.
      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE retired_workspace_cleanup SET nextAt=0, report=json_remove(report,'$.harness_history_moved') WHERE sessionKey=?1",
          [key]
        )

      released_row = cleanup_row(ctx)

      # Another finished cleanup whose history pass is due later.
      {other, _} = child_session(ctx, "other-retired", nil)

      {:ok, _} =
        DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
          other.session_key
        ])

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE retired_workspace_cleanup SET completed=1, nextAt=1, report='{}' WHERE sessionKey=?1",
          [other.session_key]
        )

      parent = self()

      runner = fn invocation, script, input ->
        send(parent, {:ran, script})
        WorkspaceCleanup.system_runner(invocation, script, input)
      end

      config = Map.put(ctx.config, :workspace_cleanup_runner, runner)

      # A direct pass and history move on it do nothing.
      assert %{status: "released"} = WorkspaceCleanup.process_session(config, ctx.db, key)
      assert :released = WorkspaceCleanup.process_history(config, ctx.db, key)
      refute_received {:ran, _}
      assert cleanup_row(ctx) == released_row

      # Relocation to a newly configured archive leaves its archive in place.
      stray = Path.join([ctx.base, "archive", "stray-entry"])
      File.mkdir_p!(stray)
      File.write!(Path.join(stray, "file"), "moves")
      configured = Path.join(ctx.base, "configured-archive")
      Application.put_env(:tightbeam, :archive_dir, configured)
      on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)

      worker = start_supervised!({WorkspaceCleanup, config: config})

      for _ <- 1..3 do
        send(worker, :drain)
        :sys.get_state(worker)
      end

      # The drain ran: the other cleanup's history pass is done and the stray
      # entry moved. The released cleanup's row, files and records are as they were.
      assert [1, _, _, _, other_report, _] = cleanup_row(ctx, other.session_key)
      assert %{"harness_history_moved" => true} = JSON.decode!(other_report)
      assert File.read!(Path.join([configured, "stray-entry", "file"])) == "moves"
      assert cleanup_row(ctx) == released_row
      assert File.read!(home) == "evidence"
      assert %{state: "archived", home: ^home} = Artifacts.get(ctx.db, row.artifact_id)
      assert File.read!(Path.join(archive, "repo/work.txt")) == "unpushed"
      refute File.exists?(Path.join(configured, Path.basename(archive)))
    end

    test "release is refused while artifact records still point into the workspace or archive",
         ctx do
      in_workspace = Path.join(ctx.workspace, "report.md")
      File.write!(in_workspace, "evidence")
      assert %{state: "in-workspace"} = artifact(ctx, in_workspace)
      File.mkdir_p!(archive_of(ctx))
      in_archive = Path.join(archive_of(ctx), "copied.md")
      File.write!(in_archive, "copied by hand")
      assert %{state: "in-workspace"} = artifact(ctx, in_archive)
      stuck_cleanup(ctx)
      key = ctx.session.session_key
      before = cleanup_row(ctx)

      assert %{code: "cleanup_artifacts_in_workspace", count: 2} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})

      assert cleanup_row(ctx) == before
      assert %{cleanup: "blocked"} = WorkspaceCleanup.status(ctx.db, key)
    end

    test "release holds the database for a moment whatever the session recorded", ctx do
      count = 50_000
      seed_artifacts(ctx, count, "data/f#.json")
      stuck_cleanup(ctx)
      start_supervised!({Tightbeam.Diagnostics, notify: self()})

      assert %{code: "cleanup_artifacts_in_workspace", count: ^count} =
               WorkspaceCleanup.release(
                 ctx.config,
                 ctx.db,
                 ctx.session.session_key,
                 "user:owner",
                 "done by hand"
               )

      # The records are counted a page at a time outside the transaction; at
      # this size, counting them inside it held the database owner for over a
      # tenth of a second.
      callbacks =
        for {:diagnostic, %{operation: "db.transaction", callback_ms: ms}} <- drain_mailbox(),
            is_number(ms),
            do: ms

      assert callbacks != []
      assert Enum.max(callbacks) < 50
    end

    # Forwards every call to the real database and tells the process that
    # started it how long each transaction took. Right after the first paged
    # read of artifacts it runs `late`, as another caller writing while a
    # release counts would; after every such read while `late` answers :again.
    # A one-argument `late` runs after every query instead, with its SQL.
    defmodule LateRecordDB do
      use GenServer

      def start_link({db, late}),
        do: GenServer.start_link(__MODULE__, {db, late, self()})

      def init(state), do: {:ok, state}

      def handle_call({:transaction, _} = request, _from, {db, late, test}) do
        {ms, reply} = :timer.tc(fn -> GenServer.call(db, request, :infinity) end, :millisecond)
        send(test, {:transaction_ms, ms})
        {:reply, reply, {db, late, test}}
      end

      def handle_call({:query, sql, _} = request, _from, {db, late, test}) do
        reply = GenServer.call(db, request, :infinity)

        # A one-argument hook sees every query; the others run after a page.
        late =
          cond do
            is_function(late, 1) ->
              if late.(sql) == :again, do: late, else: nil

            late != nil and String.contains?(sql, "ORDER BY artifactId LIMIT") ->
              if late.() == :again, do: late, else: nil

            true ->
              late
          end

        {:reply, reply, {db, late, test}}
      end

      def handle_call(request, _from, {db, _, _} = state),
        do: {:reply, GenServer.call(db, request, :infinity), state}
    end

    defp transaction_times do
      receive do
        {:transaction_ms, ms} -> [ms | transaction_times()]
      after
        0 -> []
      end
    end

    test "release counts a record added while it counts, behind the page it has read", ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key
      seed_artifacts(ctx, 3, "data/f#.json")

      # Its id sorts before every seeded one, so no later page reaches it.
      late = fn ->
        {:ok, _} =
          DB.query(
            ctx.db,
            """
            INSERT INTO artifacts(artifactId, kind, title, createdBySession, workItemId, originPath,
                                  recordedTurnEvidence, state, createdAt, updatedAt)
            VALUES ('art_0000_late', 'data', 'late', ?1, 'cleanup-work', ?2, 'none', 'in-workspace', 1, 1)
            """,
            [key, Path.join(ctx.workspace, "late.md")]
          )
      end

      {:ok, db} = LateRecordDB.start_link({ctx.db, late})
      config = Map.put(ctx.config, :workspace_cleanup_batch_size, 1)

      assert %{code: "cleanup_artifacts_in_workspace", count: 4} =
               WorkspaceCleanup.release(config, db, key, "user:owner", "done by hand")

      assert %{cleanup: "blocked"} = WorkspaceCleanup.status(ctx.db, key)
    end

    test "records other sessions add while a release counts do not lengthen its transaction",
         ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key

      # Another session's workspace records many artifacts meanwhile.
      late = fn ->
        {:ok, _} =
          DB.query(
            ctx.db,
            """
            WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i < 30000)
            INSERT INTO artifacts(artifactId, kind, title, createdBySession, workItemId, originPath,
                                  recordedTurnEvidence, state, createdAt, updatedAt)
            SELECT printf('art_other_%05d', i), 'data', 'other', ?1, 'cleanup-work',
                   '/elsewhere/work/other/f' || i, 'none', 'in-workspace', 1, 1
            FROM seq
            """,
            [key]
          )
      end

      {:ok, db} = LateRecordDB.start_link({ctx.db, late})

      assert %{ok: true, cleanup: "released"} =
               WorkspaceCleanup.release(ctx.config, db, key, "user:owner", "done by hand")

      assert Enum.max(transaction_times()) < 50
    end

    test "records this workspace gains while a release counts do not lengthen its transaction",
         ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key

      # Its own workspace gains many more records than one batch meanwhile.
      late = fn ->
        {:ok, _} =
          DB.query(
            ctx.db,
            """
            WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i < 30000)
            INSERT INTO artifacts(artifactId, kind, title, createdBySession, workItemId, originPath,
                                  recordedTurnEvidence, state, createdAt, updatedAt)
            SELECT printf('art_late_%05d', i), 'data', 'late', ?1, 'cleanup-work',
                   ?2 || '/late/f' || i, 'none', 'in-workspace', 1, 1
            FROM seq
            """,
            [key, ctx.workspace]
          )
      end

      {:ok, db} = LateRecordDB.start_link({ctx.db, late})

      assert %{code: "cleanup_artifacts_in_workspace", count: 30_000} =
               WorkspaceCleanup.release(ctx.config, db, key, "user:owner", "done by hand")

      assert Enum.max(transaction_times()) < 50
    end

    test "release counts only the records a cleanup would keep files for", ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key

      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO hosts(name,ssh,baseDir) VALUES('remote-box','remote-box.example','/remote/base')"
        )

      # A sibling directory that only shares the workspace's name as a prefix,
      # and the workspace's own path on another host: neither holds anything
      # of this session's cleanup.
      for {id, origin_path, origin_host} <- [
            {"art_sibling", "remote-box:" <> ctx.workspace <> "-other/report.md", nil},
            {"art_other_host", Path.join(ctx.workspace, "report.md"), "remote-box"}
          ] do
        {:ok, _} =
          DB.query(
            ctx.db,
            """
            INSERT INTO artifacts(artifactId, kind, title, createdBySession, workItemId, originPath,
                                  originHost, recordedTurnEvidence, state, createdAt, updatedAt)
            VALUES (?1, 'data', 'elsewhere', ?2, 'cleanup-work', ?3, ?4, 'none', 'in-workspace', 1, 1)
            """,
            [id, key, origin_path, origin_host]
          )
      end

      assert %{ok: true, cleanup: "released"} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})
    end

    test "release counts records in an archive recorded apart from where it would go now",
         ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key
      recorded = Path.join([ctx.base, "moved-archives", Path.basename(archive_of(ctx))])

      {:ok, _} =
        DB.query(
          ctx.db,
          "UPDATE retired_workspace_cleanup SET archivePath=?2 WHERE sessionKey=?1",
          [key, recorded]
        )

      # One record in the archive where the cleanup would put it now, one in
      # the archive the row recorded.
      for {id, root} <- [{"art_projected", archive_of(ctx)}, {"art_recorded", recorded}] do
        {:ok, _} =
          DB.query(
            ctx.db,
            """
            INSERT INTO artifacts(artifactId, kind, title, createdBySession, workItemId, originPath,
                                  recordedTurnEvidence, state, createdAt, updatedAt)
            VALUES (?1, 'data', 'copied', ?2, 'cleanup-work', ?3, 'none', 'in-workspace', 1, 1)
            """,
            [id, key, Path.join(root, "copied.md")]
          )
      end

      assert %{code: "cleanup_artifacts_in_workspace", count: 2} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})
    end

    test "release of a cleanup whose host is no longer configured names only that host", ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key

      {:ok, _} =
        DB.query(ctx.db, "UPDATE sessions SET host='old-machine' WHERE sessionKey=?1", [key])

      assert %{code: "cleanup_release_failed", message: message} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})

      assert message =~ "old-machine"
      refute message =~ ctx.base
      assert %{cleanup: "blocked"} = WorkspaceCleanup.status(ctx.db, key)
    end

    test "release gives up when records keep arriving faster than it counts them", ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key
      counts = :counters.new(1, [])

      # Every count meets two records in the workspace, one more than a
      # batch, added just after it reads where it starts. After ten counts they stop,
      # so a count without a limit ends too, with another answer.
      late = fn sql ->
        if String.contains?(sql, "max(rowid)") do
          :counters.add(counts, 1, 1)
          add_late_records(ctx, key)
        end

        if :counters.get(counts, 1) < 10, do: :again, else: :done
      end

      {:ok, db} = LateRecordDB.start_link({ctx.db, late})
      config = Map.put(ctx.config, :workspace_cleanup_batch_size, 1)

      assert %{code: "cleanup_release_failed", message: message} =
               WorkspaceCleanup.release(config, db, key, "user:owner", "done by hand")

      assert message =~ "kept being added"
      assert :counters.get(counts, 1) == 3
      assert %{cleanup: "blocked"} = WorkspaceCleanup.status(ctx.db, key)
    end

    defp add_late_records(ctx, key) do
      for _ <- 1..2 do
        {:ok, _} =
          DB.query(
            ctx.db,
            """
            INSERT INTO artifacts(artifactId, kind, title, createdBySession, workItemId, originPath,
                                  recordedTurnEvidence, state, createdAt, updatedAt)
            VALUES (?1, 'data', 'late', ?2, 'cleanup-work', ?3, 'none', 'in-workspace', 1, 1)
            """,
            [
              "art_arriving_#{System.unique_integer([:positive])}",
              key,
              Path.join(ctx.workspace, "late-#{System.unique_integer([:positive])}.md")
            ]
          )
      end
    end

    test "a cleanup completed while release counts stays completed", ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key

      late = fn ->
        {:ok, _} =
          DB.query(
            ctx.db,
            "UPDATE retired_workspace_cleanup SET completed=1, reason=NULL WHERE sessionKey=?1",
            [key]
          )
      end

      {:ok, db} = LateRecordDB.start_link({ctx.db, late})

      assert %{code: "cleanup_already_completed"} =
               WorkspaceCleanup.release(ctx.config, db, key, "user:owner", "done by hand")

      assert %{cleanup: "completed"} = WorkspaceCleanup.status(ctx.db, key)
    end

    test "a release that commits while another counts is the one kept", ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key

      late = fn ->
        %{ok: true} = WorkspaceCleanup.release(ctx.config, ctx.db, key, "user:first", "first")
      end

      {:ok, db} = LateRecordDB.start_link({ctx.db, late})

      assert %{ok: true, released: %{by: "user:first"}} =
               WorkspaceCleanup.release(ctx.config, db, key, "user:second", "second")

      assert %{released: %{by: "user:first", reason: "first"}} =
               WorkspaceCleanup.status(ctx.db, key)
    end

    test "a released cleanup answers with its release after its host leaves the registry",
         ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key

      assert %{ok: true, released: released} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})

      {:ok, _} =
        DB.query(ctx.db, "UPDATE sessions SET host='old-machine' WHERE sessionKey=?1", [key])

      assert %{ok: true, cleanup: "released", released: ^released} =
               release_call(ctx, "owner", %{session_key: key, reason: "again"})
    end

    test "a pass or preview of a session whose host is no longer configured names only that host",
         ctx do
      retire(ctx)
      key = ctx.session.session_key

      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO hosts(name,ssh,baseDir) VALUES('other-box','someone@private-host.example','/private/base')"
        )

      {:ok, _} =
        DB.query(ctx.db, "UPDATE sessions SET host='gone-box' WHERE sessionKey=?1", [key])

      report = WorkspaceCleanup.process_session(ctx.config, ctx.db, key)
      [preview] = WorkspaceCleanup.preview(ctx.config, ctx.db, [key])
      [status] = WorkspaceCleanup.statuses(ctx.db, "owner", ctx.config, key)

      for shown <- [inspect(report.blockers), inspect(preview), inspect(status)] do
        assert shown =~ "gone-box"
        refute shown =~ "private-host"
        refute shown =~ "/private/base"
      end

      refute inspect(report.blockers) =~ ctx.base
    end

    test "a cleanup released before any pass lists no archive it never made", ctx do
      retire(ctx)
      key = ctx.session.session_key

      assert %{ok: true, archive_path: nil} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})

      assert [%{cleanup: "released", archive_path: nil}] =
               WorkspaceCleanup.statuses(ctx.db, nil, ctx.config, key)

      assert %{sessions: [%{cleanup: "released", archive_path: nil}]} =
               WorkspaceCleanup.health(ctx.db, nil, ctx.config)

      assert %{retired_sessions: [%{cleanup: "released", archive_path: nil}]} =
               Gateway.handlers(ctx.config)["retire"].(%{
                 origin: "user:owner",
                 principal: {:user, "owner"},
                 session_key: key,
                 params: %{idempotency_key: "retire-again"}
               })
    end

    test "release follows retry's authority and refuses a finished or unnamed cleanup", ctx do
      key = ctx.session.session_key
      reason = %{session_key: key, reason: "done by hand"}

      assert %{code: "cleanup_not_found"} = release_call(ctx, "owner", reason)

      stuck_cleanup(ctx)

      for params <- [
            %{session_key: key},
            %{session_key: key, reason: "  "},
            %{reason: "done by hand"},
            %{session_key: "", reason: "done by hand"}
          ] do
        assert %{code: "invalid", message: "release requires a retired session key and a reason"} =
                 release_call(ctx, "owner", params)
      end

      assert %{
               code: "forbidden",
               message: "only the session owner or an admin may release cleanup"
             } =
               release_call(ctx, "another-owner", reason)

      assert %{code: "cleanup_not_found"} =
               release_call(ctx, "owner", %{reason | session_key: "no-such-session"})

      {:ok, _} =
        DB.query(ctx.db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('root',1,1)")

      assert %{ok: true, released: %{by: "user:root"}} = release_call(ctx, "root", reason)

      # A cleanup Tightbeam finished is not released.
      {done, _} = child_session(ctx, "finished-retired", nil)

      {:ok, _} =
        DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
          done.session_key
        ])

      assert %{status: "completed"} =
               WorkspaceCleanup.process_session(ctx.config, ctx.db, done.session_key)

      assert %{code: "cleanup_already_completed"} =
               release_call(ctx, "owner", %{reason | session_key: done.session_key})

      assert %{cleanup: "completed"} = WorkspaceCleanup.status(ctx.db, done.session_key)
    end

    test "release waits for a running pass of the same session", ctx do
      retire(ctx)
      key = ctx.session.session_key
      parent = self()

      runner = fn _invocation, _script, _input ->
        send(parent, {:running, self()})

        receive do
          :go -> {"", 7}
        end
      end

      worker =
        start_supervised!(
          {WorkspaceCleanup, config: Map.put(ctx.config, :workspace_cleanup_runner, runner)}
        )

      send(worker, :drain)
      assert_receive {:running, pass}, 10_000

      assert %{code: "cleanup_in_progress"} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})

      refute match?(%{cleanup: "released"}, WorkspaceCleanup.status(ctx.db, key))
      send(pass, :go)
      :sys.get_state(worker)

      assert %{ok: true, cleanup: "released"} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})
    end

    test "release waits for a pass that has started no command yet", ctx do
      retire(ctx)
      key = ctx.session.session_key
      test = self()

      # While the pass reads the session's artifacts to plan, before it starts
      # any command, an owner asks for a release.
      late = fn sql ->
        if sql =~ "ORDER BY artifactId LIMIT" do
          release =
            WorkspaceCleanup.release(ctx.config, ctx.db, key, "user:owner", "done by hand")

          send(test, {:release, release})
          :done
        else
          :again
        end
      end

      runner = fn _invocation, _script, _input ->
        send(test, :command)
        {"", 7}
      end

      {:ok, db} = LateRecordDB.start_link({ctx.db, late})
      config = Map.put(ctx.config, :workspace_cleanup_runner, runner)
      WorkspaceCleanup.process_session(config, db, key)
      {:messages, messages} = Process.info(self(), :messages)

      assert [{:release, %{code: "cleanup_in_progress"}} | _] =
               Enum.filter(messages, &(match?({:release, _}, &1) or &1 == :command))

      refute match?(%{cleanup: "released"}, WorkspaceCleanup.status(ctx.db, key))
    end

    test "a pass whose command starts while release counts keeps release waiting", ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key
      test = self()

      # Right after release's first paged read, after its precheck and before
      # its transaction, a pass of the same session starts and its command is
      # running before release goes on.
      late = fn ->
        hook = self()

        runner = fn _invocation, _script, _input ->
          send(hook, {:running, self()})

          receive do
            :go -> {"", 7}
          end
        end

        config = Map.put(ctx.config, :workspace_cleanup_runner, runner)
        pass = spawn(fn -> WorkspaceCleanup.process_session(config, ctx.db, key) end)

        receive do
          {:running, command} -> send(test, {:command, command, pass})
        after
          10_000 -> send(test, :never_ran)
        end

        :done
      end

      {:ok, db} = LateRecordDB.start_link({ctx.db, late})
      result = WorkspaceCleanup.release(ctx.config, db, key, "user:owner", "done by hand")
      assert_received {:command, command, pass}
      watch = Process.monitor(pass)
      send(command, :go)
      assert_receive {:DOWN, ^watch, :process, _, _}, 10_000
      assert %{code: "cleanup_in_progress"} = result
    end

    # Forwards every call to the real database. The first transaction after
    # a paged read of artifacts (a release's) does its work and then waits
    # for :commit before it commits.
    defmodule HeldCommitDB do
      use GenServer

      def start_link({db, test}), do: GenServer.start_link(__MODULE__, {db, test, false})
      def init(state), do: {:ok, state}

      def handle_call({:transaction, fun}, _from, {db, test, true}) do
        held = fn txn ->
          result = fun.(txn)
          send(test, {:writes_done, self()})

          receive do
            :commit -> result
          end
        end

        {:reply, GenServer.call(db, {:transaction, held}, :infinity), {db, test, nil}}
      end

      def handle_call({:query, sql, _} = request, _from, {db, test, counted?}) do
        # false until the paged read, then true until the held transaction, then nil.
        counted? = if counted? == false, do: sql =~ "ORDER BY artifactId LIMIT", else: counted?
        {:reply, GenServer.call(db, request, :infinity), {db, test, counted?}}
      end

      def handle_call(request, _from, {db, _, _} = state),
        do: {:reply, GenServer.call(db, request, :infinity), state}
    end

    @tag :file_db
    test "a pass that starts while a release commits leaves the workspace alone", ctx do
      notes = Path.join(ctx.workspace, "notes.txt")
      File.write!(notes, "kept by the operator")
      stuck_cleanup(ctx)
      key = ctx.session.session_key
      test = self()

      runner = fn invocation, script, input ->
        send(test, :ran)
        WorkspaceCleanup.system_runner(invocation, script, input)
      end

      config = Map.put(ctx.config, :workspace_cleanup_runner, runner)
      {:ok, held} = HeldCommitDB.start_link({ctx.db, self()})

      release =
        Task.async(fn ->
          WorkspaceCleanup.release(config, held, key, "user:owner", "done by hand")
        end)

      # The release has found no pass running and written its row; it has
      # not committed. A pass starts now.
      assert_receive {:writes_done, owner}, 10_000
      pass = Task.async(fn -> WorkspaceCleanup.process_session(config, ctx.db, key) end)

      # Once the pass waits on the database owner, the release may commit.
      assert wait_until(fn ->
               match?({:message_queue_len, n} when n > 0, Process.info(owner, :message_queue_len))
             end)

      send(owner, :commit)
      assert %{ok: true, cleanup: "released"} = Task.await(release, 10_000)
      assert %{status: "released"} = Task.await(pass, 30_000)
      refute_received :ran
      assert File.read!(notes) == "kept by the operator"
      assert %{cleanup: "released"} = WorkspaceCleanup.status(ctx.db, key)
    end

    @tag :file_db
    test "a history move that starts while a release commits moves nothing", ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key
      machine = Placement.local_host_name()

      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO harness_pointers(sessionKey,harnessSessionId,sourceSessionRef,harness,machine,reason,createdAt) VALUES(?1,'thread-1','ref','codex',?2,'created',1)",
          [key, machine]
        )

      rollout =
        Path.join([ctx.base, "homes", machine, "codex", "sessions", "rollout-1-thread-1.jsonl"])

      File.mkdir_p!(Path.dirname(rollout))
      File.write!(rollout, "thread")
      {:ok, held} = HeldCommitDB.start_link({ctx.db, self()})

      release =
        Task.async(fn ->
          WorkspaceCleanup.release(ctx.config, held, key, "user:owner", "done by hand")
        end)

      assert_receive {:writes_done, owner}, 10_000
      move = Task.async(fn -> WorkspaceCleanup.process_history(ctx.config, ctx.db, key) end)

      assert wait_until(fn ->
               match?({:message_queue_len, n} when n > 0, Process.info(owner, :message_queue_len))
             end)

      send(owner, :commit)
      assert %{ok: true, cleanup: "released"} = Task.await(release, 10_000)
      assert :released = Task.await(move, 30_000)
      assert File.read!(rollout) == "thread"
    end

    @tag :file_db
    test "an archive move that starts while a release commits leaves the archive in place",
         ctx do
      stuck_cleanup(ctx)
      key = ctx.session.session_key
      archive = archive_of(ctx)
      File.mkdir_p!(archive)
      File.write!(Path.join(archive, "kept.txt"), "operator's copy")
      configured = Path.join(ctx.base, "configured-archive")
      Application.put_env(:tightbeam, :archive_dir, configured)
      on_exit(fn -> Application.delete_env(:tightbeam, :archive_dir) end)
      {:ok, held} = HeldCommitDB.start_link({ctx.db, self()})

      release =
        Task.async(fn ->
          WorkspaceCleanup.release(ctx.config, held, key, "user:owner", "done by hand")
        end)

      assert_receive {:writes_done, owner}, 10_000
      worker = start_supervised!({WorkspaceCleanup, config: ctx.config})
      send(worker, :drain)

      assert wait_until(fn ->
               match?({:message_queue_len, n} when n > 0, Process.info(owner, :message_queue_len))
             end)

      send(owner, :commit)
      assert %{ok: true, cleanup: "released"} = Task.await(release, 10_000)
      :sys.get_state(worker)
      assert File.read!(Path.join(archive, "kept.txt")) == "operator's copy"
      refute File.exists?(Path.join([configured, Path.basename(archive), "kept.txt"]))
    end

    test "release waits for a cleanup command that outlived the worker which started it",
         ctx do
      retire(ctx)
      key = ctx.session.session_key
      parent = self()

      runner = fn _invocation, _script, _input ->
        send(parent, {:running, self()})

        receive do
          :go -> {"", 7}
        end
      end

      worker =
        start_supervised!(
          {WorkspaceCleanup, config: Map.put(ctx.config, :workspace_cleanup_runner, runner)}
        )

      send(worker, :drain)
      assert_receive {:running, command}, 10_000

      # The worker dies mid-pass and its supervisor starts another; the
      # command it started runs on, still changing the session's files.
      watch = Process.monitor(worker)
      Process.exit(worker, :kill)
      assert_receive {:DOWN, ^watch, :process, ^worker, :killed}

      assert wait_until(fn -> Process.whereis(WorkspaceCleanup) not in [nil, worker] end)
      assert Process.alive?(command)

      assert %{code: "cleanup_in_progress"} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})

      watch = Process.monitor(command)
      send(command, :go)
      assert_receive {:DOWN, ^watch, :process, ^command, _}, 10_000

      assert %{ok: true, cleanup: "released"} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})
    end

    test "two commands of one session from successive workers each keep release waiting",
         ctx do
      retire(ctx)
      key = ctx.session.session_key
      test = self()

      runner = fn _invocation, _script, _input ->
        send(test, {:running, self()})

        receive do
          :go -> {"", 7}
        end
      end

      worker =
        start_supervised!(
          {WorkspaceCleanup, config: Map.put(ctx.config, :workspace_cleanup_runner, runner)}
        )

      kill_and_replace = fn worker ->
        watch = Process.monitor(worker)
        Process.exit(worker, :kill)
        assert_receive {:DOWN, ^watch, :process, ^worker, :killed}
        assert wait_until(fn -> Process.whereis(WorkspaceCleanup) not in [nil, worker] end)
        Process.whereis(WorkspaceCleanup)
      end

      # Each worker dies mid-command and leaves its command running; the
      # replacement takes the same due cleanup up again.
      send(worker, :drain)
      assert_receive {:running, first}, 10_000
      replacement = kill_and_replace.(worker)
      send(replacement, :drain)
      assert_receive {:running, second}, 10_000
      kill_and_replace.(replacement)

      for command <- [first, second] do
        assert %{code: "cleanup_in_progress"} =
                 release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})

        watch = Process.monitor(command)
        send(command, :go)
        assert_receive {:DOWN, ^watch, :process, ^command, _}, 10_000
      end

      assert %{ok: true, cleanup: "released"} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})
    end

    test "a command that starts with no mark covering it checks the release itself", ctx do
      # Without the registry nothing is marked, as for a command whose worker
      # died before the command marked itself. The cleanup is released after
      # the pass has checked it and planned, just before the command starts.
      stop_supervised!(Tightbeam.LaneRegistry)
      notes = Path.join(ctx.workspace, "notes.txt")
      File.write!(notes, "kept by the operator")
      retire(ctx)
      key = ctx.session.session_key
      test = self()

      runner = fn invocation, script, input ->
        send(test, :ran)
        WorkspaceCleanup.system_runner(invocation, script, input)
      end

      config = Map.put(ctx.config, :workspace_cleanup_runner, runner)

      release = fn ->
        assert %{ok: true, cleanup: "released"} =
                 WorkspaceCleanup.release(config, ctx.db, key, "user:owner", "done by hand")
      end

      {:ok, db} = LateRecordDB.start_link({ctx.db, release})
      WorkspaceCleanup.process_session(config, db, key)
      refute_received :ran
      assert File.read!(notes) == "kept by the operator"
      assert %{cleanup: "released"} = WorkspaceCleanup.status(ctx.db, key)
    end

    test "a pass that ends after a release leaves the release in place", ctx do
      # A pass is marked running for as long as it runs, so a release waits
      # for it. Without the registry that holds the marks, as when a mark is
      # lost, the pass runs unmarked and its record must still keep the release.
      stop_supervised!(Tightbeam.LaneRegistry)
      File.write!(Path.join(ctx.workspace, "notes.txt"), "notes")
      retire(ctx)
      key = ctx.session.session_key
      parent = self()

      runner = fn invocation, script, input ->
        send(parent, {:running, self()})

        receive do
          :go -> WorkspaceCleanup.system_runner(invocation, script, input)
        end
      end

      config = Map.put(ctx.config, :workspace_cleanup_runner, runner)
      pass = Task.async(fn -> WorkspaceCleanup.process_session(config, ctx.db, key) end)
      assert_receive {:running, runner_pid}, 10_000

      assert %{ok: true, cleanup: "released"} =
               release_call(ctx, "owner", %{session_key: key, reason: "done by hand"})

      released = cleanup_row(ctx)
      send(runner_pid, :go)
      assert %{status: "completed"} = Task.await(pass, 30_000)
      assert cleanup_row(ctx) == released
      assert %{cleanup: "released"} = WorkspaceCleanup.status(ctx.db, key)
    end
  end

  defp wait_until(check, tries \\ 500) do
    cond do
      check.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        wait_until(check, tries - 1)
    end
  end

  defp drain_mailbox do
    receive do
      message -> [message | drain_mailbox()]
    after
      0 -> []
    end
  end

  defp collect_page_plans do
    receive do
      {:artifact_page_plan, plan} -> [plan | collect_page_plans()]
    after
      0 -> []
    end
  end

  defp collect_archived_counts(acc \\ []) do
    receive do
      {:archived_in_one_transaction, moved} -> collect_archived_counts([moved | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp child_session(ctx, slug, parent_key) do
    child =
      Org.create(ctx.db, %{
        session_key: slug,
        display_name: slug |> String.replace("-", " ") |> String.capitalize(),
        kind: "custom",
        owner_user_id: "owner",
        origin: "user:owner",
        spawned_by: parent_key,
        archetype: "default",
        host: Placement.local_host_name(),
        harness: "claude",
        provider: "anthropic",
        model: Model.new("example")
      })

    workspace = Placement.workdir_path(ctx.config, child)
    File.mkdir_p!(workspace)
    {child, workspace}
  end

  defp retire_call(ctx, key, params) do
    Gateway.handlers(ctx.config)["retire"].(%{
      origin: "user:owner",
      principal: {:user, "owner"},
      session_key: key,
      params: params
    })
  end

  defp git!(repo, args) do
    {_, 0} =
      System.cmd(
        "git",
        ["-c", "user.name=t", "-c", "user.email=t@example.com", "-C", repo | args],
        stderr_to_stdout: true
      )
  end

  defp init_repo(workspace, name) do
    repo = Path.join(workspace, name)
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q"])
    repo
  end

  defp commit(repo, file, content) do
    File.write!(Path.join(repo, file), content)
    git!(repo, ["add", file])
    git!(repo, ["commit", "-qm", "add " <> file])
  end

  # A checkout whose only commit is on a remote ref, like a clean clone.
  defp init_pushed_repo(ctx, name) do
    remote = Path.join(ctx.base, "remote-#{name}.git")
    {_, 0} = System.cmd("git", ["init", "-q", "--bare", remote])
    repo = init_repo(ctx.workspace, name)
    commit(repo, "tracked.txt", "tracked")
    git!(repo, ["remote", "add", "origin", remote])
    git!(repo, ["push", "-q", "origin", "HEAD"])
    repo
  end

  defp stash_change(repo) do
    File.write!(Path.join(repo, "tracked.txt"), "changed")
    git!(repo, ["stash"])
  end

  defp dirty_change(repo), do: File.write!(Path.join(repo, "tracked.txt"), "changed")
  defp untracked_file(repo), do: File.write!(Path.join(repo, "new.txt"), "new")

  # Where the cleanup archives this session's workspace (whole, when it holds work).
  # Records `count` in-workspace artifacts under `workspace` and returns their
  # paths relative to it.
  defp record_kept(ctx, workspace, tag, count) do
    {:ok, _} =
      DB.query(
        ctx.db,
        """
        WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i < ?1)
        INSERT INTO artifacts(artifactId, kind, title, createdBySession, workItemId, originPath,
                              recordedTurnEvidence, state, createdAt, updatedAt)
        SELECT printf('art_%s_%05d', ?2, i), 'data', 'kept', ?3, 'cleanup-work',
               ?4 || '/kept/' || ?2 || '/' || i || '-' || ?5, 'none', 'in-workspace', 1, 1
        FROM seq
        """,
        [count, tag, ctx.session.session_key, workspace, String.duplicate("k", 40)]
      )

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO artifact_version_floors(artifactId,rowVersion) SELECT artifactId,1 FROM artifacts WHERE substr(artifactId,1,length(?1))=?1",
        ["art_#{tag}_"]
      )

    for i <- 1..count, do: "kept/#{tag}/#{i}-" <> String.duplicate("k", 40)
  end

  defp archive_of(ctx),
    do:
      WorkspaceCleanup.archive_destination(
        %{ssh: nil, base_dir: ctx.base},
        ctx.session.session_key
      )

  defp retire(ctx) do
    {:ok, _} =
      DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
        ctx.session.session_key
      ])
  end

  defp artifact(ctx, path, opts \\ []) do
    Artifacts.record(ctx.db, %{
      artifact_base_dir: opts[:base_dir],
      principal: {:session, ctx.session.session_key},
      session_key: ctx.session.session_key,
      params: %{
        kind: "report",
        title: "Example report",
        origin_path: path,
        work_item_id: "cleanup-work"
      }
    })
  end
end
