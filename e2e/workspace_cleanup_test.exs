defmodule Tightbeam.E2E.WorkspaceCleanupTest do
  # Retired-session storage on a long-lived installation: what retirement
  # cleanup does with a workspace that carries work, the harness history a
  # retired session's threads left behind, cleanup rows an older release left
  # stuck, archive records whose archive never existed, and the cleanup status
  # listing at thousands of rows.
  #
  # Everything runs through the packaged gateway and CLI. Workspaces hold what
  # agents leave behind: a repository with an unpushed commit, a linked
  # worktree created before the workspace moved (its .git file still names the
  # old location), a linked worktree whose repository is gone, and a `.git`
  # directory that is not a repository. Harness history is what the real
  # harness CLI wrote for each session's turn.
  use Tightbeam.E2E.Case, area: "workspace-cleanup"

  alias Tightbeam.ClientE2E.{SimClient, Substrate}
  alias Tightbeam.E2E.Sandbox

  @moduletag timeout: 40 * 60_000

  @tag stands_in:
         "cleanup rows written by an older release, a live session pointing at a retired session's thread, and a long-lived installation's cleanup backlog"
  test "retired workspaces and their harness history leave the base directory without losing work",
       context do
    ctx = journey_ctx(context)
    {ctx, _rows} = walk(ctx, ["J0"])
    user = ctx.client.user_id
    harness = ctx.leg.harness
    archive_root = Path.join(ctx.sandbox.dir, "archive-root")

    # An archive record from before the installation configured an archive
    # directory: a session retired with nothing to keep records an archive
    # path under the base directory that is never created.
    early = create_session(ctx, "Retired before the archive moved")
    {:ok, _} = cli(ctx, ["retire", "--session", early, "--as-user", user])
    await_cleanup(ctx, early, &(&1["completed"] == 1))
    [%{"archivePath" => early_archive}] = cleanup_row(ctx, early)
    assert String.starts_with?(early_archive, Path.join(ctx.base_dir, "archive") <> "/")
    refute File.exists?(early_archive)

    # Sessions retired by this build, and sessions an older release left
    # behind: one finished before history moved, one stuck only on the
    # worktree it could not read, one stuck holding work.
    held = create_session(ctx, "Retiring with held work")
    shared = create_session(ctx, "Retiring with a shared thread")
    legacy_done = create_session(ctx, "Finished by an older release")
    legacy_bug = create_session(ctx, "Stuck on a moved worktree")
    legacy_held = create_session(ctx, "Stuck holding work")
    interrupted = create_session(ctx, "Held move finished but never recorded")
    partial = create_session(ctx, "Held move copied but not fully removed")
    busy = create_session(ctx, "Held work a running service uses")
    linked_clean = create_session(ctx, "Clean repository with an outside worktree")
    linked_held = create_session(ctx, "Unpushed repository with an outside worktree")
    linked_artifact = create_session(ctx, "Recorded repository with an outside worktree")
    linked_resume = create_session(ctx, "Cut-short move of a repository with an outside worktree")
    ctx = Enum.reduce([held, shared, legacy_done], ctx, &run_turn(&2, &1))
    held_history = history_files(ctx, held)
    shared_history = history_files(ctx, shared)
    legacy_history = history_files(ctx, legacy_done)

    for {key, files} <- [
          {held, held_history},
          {shared, shared_history},
          {legacy_done, legacy_history}
        ],
        do: assert(files != [], "the #{harness} turn left no history for #{key}")

    remote = Path.join(ctx.sandbox.tmp, "remote.git")
    git!(ctx.sandbox.tmp, ["init", "-q", "--bare", "remote.git"])

    held_workspace = workdir(ctx, held)
    File.mkdir_p!(held_workspace)
    repo_with_moved_worktree!(ctx, held_workspace, push_to: nil, edit_worktree: true)
    orphan_worktree!(ctx, held_workspace)
    leading_dash_cache!(held_workspace)
    report = Path.join(held_workspace, "report.md")
    File.write!(report, "evidence\n")

    # Current stamped paths and legacy host-qualified paths keep entire
    # repositories, even when their commits were never pushed. Two artifact
    # IDs at one origin must both acquire custody; one row also matches both
    # the workspace stamp and absolute descendant lookup branches.
    [%{"host" => artifact_host}] =
      Substrate.query(ctx.base_dir, "SELECT host FROM sessions WHERE sessionKey=#{q(held)}")

    protected = [
      {"art_e2e_z_relative", "relative-kept", "relative-kept", artifact_host, held_workspace},
      {"art_e2e_a_absolute", "absolute-kept", Path.join(held_workspace, "absolute-kept"),
       artifact_host, held_workspace},
      {"art_e2e_m_legacy", "legacy-kept", artifact_host <> ":" <> Path.join(held_workspace, "legacy-kept"),
       nil, nil},
      {"art_e2e_b_duplicate", "absolute-kept", Path.join(held_workspace, "absolute-kept"),
       nil, nil}
    ]

    for name <- protected |> Enum.map(&elem(&1, 1)) |> Enum.uniq(),
        do: unpushed_repo!(held_workspace, name)

    # The held session recorded this file as an artifact from its workspace.
    artifact_id = "art_e2e_held_report"

    bug_workspace = workdir(ctx, legacy_bug)
    File.mkdir_p!(bug_workspace)
    repo_with_moved_worktree!(ctx, bug_workspace, push_to: remote, edit_worktree: false)

    legacy_held_workspace = workdir(ctx, legacy_held)
    File.mkdir_p!(legacy_held_workspace)
    unpushed_repo!(legacy_held_workspace, "main")
    File.mkdir_p!(Path.join([legacy_held_workspace, "notes", ".git"]))
    File.write!(Path.join([legacy_held_workspace, "notes", "draft.md"]), "draft\n")

    # Two held moves cut short: one finished before its result was recorded;
    # one copied everything but stopped while removing the source.
    interrupted_workspace = workdir(ctx, interrupted)
    File.mkdir_p!(interrupted_workspace)
    unpushed_repo!(interrupted_workspace, "main")
    interrupted_archive = archive_path(archive_root, interrupted)

    partial_workspace = workdir(ctx, partial)
    File.mkdir_p!(partial_workspace)
    unpushed_repo!(partial_workspace, "main")
    leading_dash_cache!(partial_workspace)
    File.write!(Path.join(partial_workspace, "leftover.txt"), "left behind\n")
    partial_archive = archive_path(archive_root, partial)

    [%{"harnessSessionId" => shared_thread}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT harnessSessionId FROM harness_pointers WHERE sessionKey=#{q(shared)} ORDER BY id DESC LIMIT 1"
      )

    # Upgrade: the installation now keeps archives in their own directory;
    # Main points at the shared session's thread; and the rows an older
    # release wrote are in its store.
    ctx =
      restart(
        ctx,
        fn ->
          File.mkdir_p!(archive_root)
          File.rename!(interrupted_workspace, interrupted_archive)
          {_, 0} = System.cmd("cp", ["-a", partial_workspace <> "/.", partial_archive])
          File.rm_rf!(Path.join(partial_workspace, "main"))
          read_only_leftover!(ctx.base_dir, archive_root)

          sql(ctx, """
          BEGIN;
          INSERT INTO harness_pointers(sessionKey,harnessSessionId,sourceSessionRef,harness,machine,reason,createdAt)
          VALUES(#{q(ctx.main_key)},#{q(shared_thread)},#{q("e2e-shared:" <> shared_thread)},#{q(harness)},'e2e','loaded',1);
          INSERT INTO work_items(id,title,ownerUserId,createdAt) VALUES('wi_e2e_cleanup','Cleanup evidence',#{q(ctx.client.user_id)},1);
          INSERT INTO artifacts(artifactId,kind,title,createdBySession,workItemId,originPath,state,createdAt,updatedAt,originWorkspace)
          VALUES(#{q(artifact_id)},'report','Evidence',#{q(held)},'wi_e2e_cleanup',#{q(report)},'in-workspace',1,1,#{q(held_workspace)});
          INSERT INTO artifact_version_floors(artifactId,rowVersion) VALUES(#{q(artifact_id)},2);
          #{Enum.map_join(protected, "\n", fn {id, _name, origin, host, workspace} ->
            """
            INSERT INTO artifacts(artifactId,kind,title,createdBySession,workItemId,originPath,originHost,originWorkspace,state,createdAt,updatedAt)
            VALUES(#{q(id)},'data','Protected repository',#{q(held)},'wi_e2e_cleanup',#{q(origin)},#{nullable_q(host)},#{nullable_q(workspace)},'in-workspace',1,1);
            INSERT INTO artifact_version_floors(artifactId,rowVersion) VALUES(#{q(id)},2);
            """
          end)}
          UPDATE sessions SET state='retired' WHERE sessionKey IN (#{q(legacy_done)},#{q(legacy_bug)},#{q(legacy_held)},#{q(interrupted)},#{q(partial)});
          UPDATE retired_workspace_cleanup SET completed=0, attempts=1, nextAt=1,
            archivePath=#{q(interrupted_archive)}, reason='cleanup_runner_failed',
            report='{"removed_count":0,"blockers":["cleanup_runner_failed"]}'
          WHERE sessionKey=#{q(interrupted)};
          UPDATE retired_workspace_cleanup SET completed=0, attempts=1, nextAt=1,
            archivePath=#{q(partial_archive)}, reason='archive_move_failed, uncaptured_work',
            report='{"removed_count":0,"blockers":["archive_move_failed","uncaptured_work"]}'
          WHERE sessionKey=#{q(partial)};
          UPDATE retired_workspace_cleanup SET completed=1, attempts=1, nextAt=1,
            archivePath=#{q(archive_path(archive_root, legacy_done))},
            report='{"removed_count":4,"blockers":[],"archive_created":false,"unrecorded":[]}'
          WHERE sessionKey=#{q(legacy_done)};
          UPDATE retired_workspace_cleanup SET completed=0, attempts=3, nextAt=1,
            archivePath=#{q(archive_path(archive_root, legacy_bug))},
            reason='stuck: cleanup_command_failed, uncaptured_work',
            report=#{q(stuck_report("moved-worktree", "Git worktree list unavailable; repository state unknown"))}
          WHERE sessionKey=#{q(legacy_bug)};
          UPDATE retired_workspace_cleanup SET completed=0, attempts=3, nextAt=1,
            archivePath=#{q(archive_path(archive_root, legacy_held))},
            reason='stuck: cleanup_command_failed, uncaptured_work',
            report=#{q(stuck_report("main", "unpushed_commits=1 stashes=0 modified=0 untracked=0 state=0000"))}
          WHERE sessionKey=#{q(legacy_held)};
          COMMIT;
          """)
        end,
        cleanup_env(archive_root)
      )

    # An old archive entry left behind in read-only directories, its copy
    # already made, is moved: nothing is lost and the permissions are kept.
    leftover = Path.join([ctx.base_dir, "archive", "read-only-leftover"])
    moved = Path.join(archive_root, "read-only-leftover")
    await_gone(leftover)
    assert File.read!(Path.join([moved, "evidence", "report.txt"])) == "report\n"
    assert File.read!(Path.join([moved, "evidence", "only-moved.txt"])) == "only moved\n"
    assert Bitwise.band(File.stat!(Path.join(moved, "evidence")).mode, 0o222) == 0

    assert Bitwise.band(File.stat!(Path.join([moved, "evidence", "report.txt"])).mode, 0o222) ==
             0

    File.chmod!(Path.join(moved, "evidence"), 0o755)

    # 2: the record of an archive that exists nowhere is settled once.
    await_cleanup(ctx, early, &String.starts_with?(&1["archivePath"], archive_root <> "/"))

    assert Path.basename(hd(cleanup_row(ctx, early))["archivePath"]) ==
             Path.basename(early_archive)

    # 1, upgrade: the row stuck only on the worktree it could not read is
    # scanned again, finds the work on its remote, and finishes.
    await_cleanup(ctx, legacy_bug, &(&1["completed"] == 1))
    refute File.exists?(bug_workspace)

    # 4, upgrade: the stuck row holding work is archived whole and stays
    # held; the .git directory that is not a repository is ordinary files.
    await_cleanup(ctx, legacy_held, &(&1["report"] =~ ~s("held_archive":true)))
    refute File.exists?(legacy_held_workspace)
    legacy_archive = archive_path(archive_root, legacy_held)
    assert File.exists?(Path.join([legacy_archive, "main", "work.txt"]))
    assert File.read!(Path.join([legacy_archive, "notes", "draft.md"])) == "draft\n"
    legacy_status = status!(ctx, legacy_held)
    assert legacy_status["cleanup"] == "held", inspect(legacy_status)
    assert_expected_hold(legacy_status)
    assert Enum.map(legacy_status["losses"], & &1["path"]) == ["main"]

    # 4: a held move cut short stays held. The one that finished unrecorded
    # is judged in its archive; the one stopped while removing its source is
    # finished first, then judged with everything it holds.
    for {key, workspace, archive} <- [
          {interrupted, interrupted_workspace, interrupted_archive},
          {partial, partial_workspace, partial_archive}
        ] do
      await_cleanup(ctx, key, &(&1["report"] =~ ~s("held_archive":true)))
      refute File.exists?(workspace)
      assert File.read!(Path.join([archive, "main", "work.txt"])) == "unpushed\n"
      cut_short = status!(ctx, key)
      assert cut_short["cleanup"] == "held", inspect(cut_short)
      assert_expected_hold(cut_short)
      assert Enum.map(cut_short["losses"], & &1["path"]) == ["main"]
    end

    assert File.read!(Path.join(partial_archive, "leftover.txt")) == "left behind\n"
    # The copied cache stays with held work until acknowledgement. Then the
    # archive cleanup must treat -s as a path rather than a stat option.
    assert File.read!(Path.join([partial_archive, ".cache", "js", "-s", "cache.txt"])) ==
             "disposable cache\n"

    {:ok, _} =
      cli(ctx, ["retire", "--session", partial, "--acknowledge-loss", "--as-user", user])

    await_cleanup(ctx, partial, &(&1["completed"] == 1))
    refute File.exists?(Path.join([partial_archive, ".cache", "js", "-s"]))

    # 5, upgrade: history of a session finished before history moved follows
    # it into its archive.
    await_cleanup(ctx, legacy_done, &(&1["report"] =~ ~s("harness_history_moved":true)))
    assert_history_moved(ctx, legacy_history, archive_path(archive_root, legacy_done))

    log = File.read!(ctx.sandbox.gateway.log_path)
    settled = count(log, "settled an entry whose source and target are missing")
    assert settled == 1
    Process.sleep(10_000)
    log = File.read!(ctx.sandbox.gateway.log_path)
    assert count(log, "settled an entry whose source and target are missing") == settled
    assert count(log, "archive relocation skipped") == 0
    # Held rows are not due again yet; the drain waits for them quietly.
    assert count(log, "workspace cleanup drain deferred") == 0
    # These are confirmed loss holds, including rescans in an archive, not
    # failed cleanup commands. No real blocker has been introduced yet.
    assert count(log, "workspace cleanup incomplete") == 0

    # A service still running out of a held workspace: its working directory
    # is inside it.
    busy_workspace = workdir(ctx, busy)
    File.mkdir_p!(busy_workspace)
    unpushed_repo!(busy_workspace, "main")

    service_pid = start_service!(ctx, busy_workspace)

    # Preview uses the same protection lookup, without moving files or custody.
    before_audit = cleanup_audit(ctx, held)
    {:ok, preview} =
      cli(ctx, ["retire", "--session", held, "--dry-run", "--as-user", user])

    [scan] = preview["would_retire"]
    assert scan["scan"] == "ok", inspect(scan)
    assert Enum.any?(scan["losses"], &(&1["path"] == "main"))
    for {id, name, _origin, _host, _workspace} <- protected do
      refute Enum.any?(scan["losses"], &(&1["path"] == name)), inspect(scan)
      assert artifact_home(ctx, id) == {"in-workspace", nil}
      assert File.read!(Path.join([held_workspace, name, "work.txt"])) == "unpushed\n"
    end
    assert cleanup_audit(ctx, held) == before_audit

    {:ok, _} = cli(ctx, ["retire", "--session", held, "--as-user", user])
    {:ok, _} = cli(ctx, ["retire", "--session", shared, "--as-user", user])
    {:ok, _} = cli(ctx, ["retire", "--session", busy, "--as-user", user])

    # Repositories a linked worktree outside their workspace still uses: one
    # clean, one with unpushed work.
    linked_clean_workspace = workdir(ctx, linked_clean)
    File.mkdir_p!(linked_clean_workspace)
    clean_repo = unpushed_repo!(linked_clean_workspace, "main")
    git!(ctx.sandbox.tmp, ["init", "-q", "--bare", "remote-clean.git"])
    git!(clean_repo, ["remote", "add", "origin", Path.join(ctx.sandbox.tmp, "remote-clean.git")])
    git!(clean_repo, ["push", "-q", "origin", "main"])
    clean_outside = Path.join(ctx.sandbox.tmp, "outside-clean")
    git!(clean_repo, ["worktree", "add", "-q", "--detach", clean_outside])

    linked_held_workspace = workdir(ctx, linked_held)
    File.mkdir_p!(linked_held_workspace)
    held_repo = unpushed_repo!(linked_held_workspace, "main")
    held_outside = Path.join(ctx.sandbox.tmp, "outside-held")
    git!(held_repo, ["worktree", "add", "-q", "-b", "outside", held_outside])

    {:ok, _} = cli(ctx, ["retire", "--session", linked_clean, "--as-user", user])
    {:ok, _} = cli(ctx, ["retire", "--session", linked_held, "--as-user", user])

    # 4: a held workspace a running process uses stays where it is, still
    # held, and says why; once nothing uses it, the retry moves it whole.
    await_cleanup(ctx, busy, &(&1["report"] =~ "workspace_in_use"))
    assert File.exists?(Path.join([busy_workspace, "main", "work.txt"]))
    refute File.exists?(archive_path(archive_root, busy))
    busy_status = status!(ctx, busy)
    assert busy_status["cleanup"] == "held", inspect(busy_status)
    assert %{"reason" => "workspace_in_use", "path" => "."} in busy_status["blockers"]
    assert Enum.any?(busy_status["operatorActions"], &(&1 =~ "running process"))
    assert File.read!(ctx.sandbox.gateway.log_path) =~ "workspace cleanup incomplete"
    {_, 0} = System.cmd("kill", [to_string(service_pid)])
    Process.sleep(500)
    {:ok, _} = cli(ctx, ["workspace-cleanup", "retry", "--session", busy, "--as-user", user])
    await_cleanup(ctx, busy, &(&1["report"] =~ ~s("held_archive":true)))
    refute File.exists?(busy_workspace)
    assert File.exists?(Path.join([archive_path(archive_root, busy), "main", "work.txt"]))

    # A clean repository an outside worktree uses is kept, and so is one whose
    # losses are acknowledged; each goes once the outside worktree is removed.
    await_cleanup(ctx, linked_clean, &(&1["report"] =~ "linked_worktree_outside"))
    assert hd(cleanup_row(ctx, linked_clean))["completed"] == 0
    assert File.exists?(Path.join(clean_repo, "work.txt"))
    git!(clean_outside, ["status", "--short"])

    await_cleanup(ctx, linked_held, &(&1["report"] =~ "linked_worktree_outside"))
    linked_status = status!(ctx, linked_held)
    assert linked_status["cleanup"] == "held", inspect(linked_status)
    refute File.exists?(archive_path(archive_root, linked_held))

    {:ok, _} =
      cli(ctx, ["retire", "--session", linked_held, "--acknowledge-loss", "--as-user", user])

    await_cleanup(ctx, linked_held, fn row ->
      row["reason"] != nil and row["report"] =~ "linked_worktree_outside" and
        row["report"] =~ "acknowledged"
    end)

    assert hd(cleanup_row(ctx, linked_held))["completed"] == 0
    assert File.exists?(Path.join(held_repo, "work.txt"))
    git!(held_outside, ["status", "--short"])

    for {key, repo, outside} <- [
          {linked_clean, clean_repo, clean_outside},
          {linked_held, held_repo, held_outside}
        ] do
      git!(repo, ["worktree", "remove", "--force", outside])
      {:ok, _} = cli(ctx, ["workspace-cleanup", "retry", "--session", key, "--as-user", user])
      await_cleanup(ctx, key, &(&1["completed"] == 1))
    end

    refute File.exists?(linked_clean_workspace)
    refute File.exists?(linked_held_workspace)

    # A repository inside a recorded directory artifact is kept by the
    # artifact, but moving it into the archive would still break its outside
    # worktree: the workspace stays where it is.
    linked_artifact_workspace = workdir(ctx, linked_artifact)
    File.mkdir_p!(linked_artifact_workspace)
    artifact_repo = unpushed_repo!(linked_artifact_workspace, "kept")
    git!(ctx.sandbox.tmp, ["init", "-q", "--bare", "remote-kept.git"])
    git!(artifact_repo, ["remote", "add", "origin", Path.join(ctx.sandbox.tmp, "remote-kept.git")])
    git!(artifact_repo, ["push", "-q", "origin", "main"])
    artifact_outside = Path.join(ctx.sandbox.tmp, "outside-kept")
    git!(artifact_repo, ["worktree", "add", "-q", "--detach", artifact_outside])

    sql(ctx, """
    INSERT INTO artifacts(artifactId,kind,title,createdBySession,workItemId,originPath,state,createdAt,updatedAt,originWorkspace)
    VALUES('art_e2e_kept_repo','data','Kept repository',#{q(linked_artifact)},'wi_e2e_cleanup',#{q(artifact_repo)},'in-workspace',1,1,#{q(linked_artifact_workspace)});
    INSERT INTO artifact_version_floors(artifactId,rowVersion) VALUES('art_e2e_kept_repo',2);
    """)

    {:ok, _} = cli(ctx, ["retire", "--session", linked_artifact, "--as-user", user])
    await_cleanup(ctx, linked_artifact, &(&1["report"] =~ "linked_worktree_outside"))
    assert hd(cleanup_row(ctx, linked_artifact))["completed"] == 0
    assert File.exists?(Path.join(artifact_repo, "work.txt"))
    refute File.exists?(archive_path(archive_root, linked_artifact))
    git!(artifact_outside, ["status", "--short"])

    # A move cut short, with the workspace beside its archive, is not finished
    # while an outside worktree still uses a repository in the workspace.
    linked_resume_workspace = workdir(ctx, linked_resume)
    File.mkdir_p!(linked_resume_workspace)
    resume_repo = unpushed_repo!(linked_resume_workspace, "main")
    resume_outside = Path.join(ctx.sandbox.tmp, "outside-resume")
    git!(resume_repo, ["worktree", "add", "-q", "-b", "outside-resume", resume_outside])
    resume_archive = archive_path(archive_root, linked_resume)
    File.mkdir_p!(resume_archive)
    File.write!(Path.join(resume_archive, "copied.txt"), "already copied\n")

    {:ok, _} = cli(ctx, ["retire", "--session", linked_resume, "--as-user", user])
    await_cleanup(ctx, linked_resume, &(&1["report"] =~ "linked_worktree_outside"))
    assert hd(cleanup_row(ctx, linked_resume))["completed"] == 0
    assert File.exists?(Path.join(resume_repo, "work.txt"))
    refute File.exists?(Path.join([resume_archive, "main", "work.txt"]))
    git!(resume_outside, ["status", "--short"])

    # 1 and 4: held work is scanned where it is, reported with its real
    # state, and the workspace moves whole into its archive; the recorded
    # artifact's custody moves with it and stays readable.
    await_cleanup(ctx, held, &(&1["report"] =~ ~s("held_archive":true)))
    # An older build skips rows marked stuck, so it leaves this one alone.
    assert String.starts_with?(hd(cleanup_row(ctx, held))["reason"], "stuck:")
    status = status!(ctx, held)
    assert status["cleanup"] == "held", inspect(status)
    assert_expected_hold(status)
    archive = status["archivePath"]
    assert archive == archive_path(archive_root, held)
    refute File.exists?(held_workspace)
    losses = Map.new(status["losses"], &{&1["path"], &1["detail"]})
    assert losses["main"] =~ "unpushed_commits=1"
    assert losses["moved-worktree"] =~ "modified=1"
    refute losses["moved-worktree"] =~ "unknown"
    refute Map.has_key?(losses, "orphan-worktree")
    assert status["orphanedWorktrees"] == ["orphan-worktree"]
    assert File.read!(Path.join([archive, "moved-worktree", "work.txt"])) == "edited\n"
    assert File.read!(Path.join([archive, "orphan-worktree", "a.txt"])) == "orphan edit\n"
    assert artifact_home(ctx, artifact_id) == {"archived", Path.join(archive, "report.md")}
    assert File.read!(Path.join(archive, "report.md")) == "evidence\n"

    for {id, name, _origin, _host, _workspace} <- protected do
      assert artifact_home(ctx, id) == {"archived", Path.join(archive, name)}
      assert File.read!(Path.join([archive, name, "work.txt"])) == "unpushed\n"
      refute Map.has_key?(losses, name)
    end
    assert Enum.any?(cleanup_audit(ctx, held), fn row ->
             row["kind"] == "retired_workspace_cleanup_incomplete" and
               JSON.decode!(row["detail"])["held_archive"] == true
           end)

    # 5: the held session's history moved into its archive; a thread a live
    # session points at stays where its harness reads it.
    assert_history_moved(ctx, held_history, archive)
    await_cleanup(ctx, shared, &(&1["completed"] == 1))
    Enum.each(shared_history, &assert(File.exists?(&1), "#{&1} moved but Main uses it"))

    # Acknowledging the held work lets cleanup finish in the archive: the
    # repositories go, the recorded artifact, the orphaned worktree's files
    # and the harness history stay.
    {:ok, _} =
      cli(ctx, ["retire", "--session", held, "--acknowledge-loss", "--as-user", user])

    await_cleanup(ctx, held, &(&1["completed"] == 1))
    refute File.exists?(Path.join(archive, "main"))
    refute File.exists?(Path.join(archive, "moved-worktree"))
    refute File.exists?(Path.join([archive, ".cache", "js", "-s"]))
    assert File.read!(Path.join([archive, "orphan-worktree", "a.txt"])) == "orphan edit\n"
    assert File.read!(Path.join(archive, "report.md")) == "evidence\n"
    assert artifact_home(ctx, artifact_id) == {"archived", Path.join(archive, "report.md")}
    assert_history_moved(ctx, held_history, archive)

    for {id, name, _origin, _host, _workspace} <- protected do
      assert artifact_home(ctx, id) == {"archived", Path.join(archive, name)}
      assert File.read!(Path.join([archive, name, "work.txt"])) == "unpushed\n"
    end
    assert Enum.any?(cleanup_audit(ctx, held), fn row ->
             row["kind"] == "retired_workspace_cleanup_completed" and
               JSON.decode!(row["detail"])["blockers"] == []
           end)

    # 3: status and doctor answer promptly at a long-lived installation's
    # row count.
    ctx =
      restart(
        ctx,
        fn -> seed_backlog(ctx, held, artifact_id, archive_root) end,
        cleanup_env(archive_root)
      )

    {elapsed, {:ok, listed}} =
      :timer.tc(fn -> cli(ctx, ["workspace-cleanup", "status", "--as-user", user]) end)

    assert length(listed["cleanups"]) > 8_000
    assert elapsed < 15_000_000, "status took #{div(elapsed, 1000)}ms"

    # Doctor's exit reflects the sandbox's overall health; only its answer
    # time and its cleanup section are under test here.
    {elapsed, doctor} =
      :timer.tc(fn -> cli_report(ctx, ["doctor", "--json", "--as-user", user]) end)

    assert is_integer(doctor["workspace_cleanup"]["count"]),
           "doctor's cleanup section: #{inspect(doctor["sentinels"])}"

    assert elapsed < 30_000_000, "doctor took #{div(elapsed, 1000)}ms"
    assert Enum.any?(doctor["workspace_cleanup"]["sessions"], &(&1["session_key"] == held))

    SimClient.disconnect(ctx.client)
  end

  # A repository with a commit and a linked worktree of it, both made under
  # another host's path and then moved into the workspace, as a session
  # moving between hosts does. The commit is pushed when `push_to` is given;
  # the worktree carries an uncommitted edit when `edit_worktree`.
  defp repo_with_moved_worktree!(ctx, workspace, opts) do
    old = Path.join([ctx.sandbox.tmp, "old-host", Path.basename(workspace)])
    File.mkdir_p!(old)
    main = unpushed_repo!(old, "main")

    if remote = opts[:push_to] do
      git!(main, ["remote", "add", "origin", remote])
      git!(main, ["push", "-q", "origin", "main"])
    end

    git!(main, ["worktree", "add", "-q", "--detach", Path.join(old, "moved-worktree")])

    if opts[:edit_worktree],
      do: File.write!(Path.join([old, "moved-worktree", "work.txt"]), "edited\n")

    for name <- ["main", "moved-worktree"],
        do: File.rename!(Path.join(old, name), Path.join(workspace, name))

    File.rm_rf!(old)
  end

  # A linked worktree whose repository no longer exists, with an edit.
  defp orphan_worktree!(ctx, workspace) do
    gone = unpushed_repo!(ctx.sandbox.tmp, "gone-repo")
    File.write!(Path.join(gone, "a.txt"), "a\n")
    git!(gone, ["add", "a.txt"])
    git!(gone, ["commit", "-q", "-m", "a"])
    git!(gone, ["worktree", "add", "-q", "--detach", Path.join(workspace, "orphan-worktree")])
    File.write!(Path.join([workspace, "orphan-worktree", "a.txt"]), "orphan edit\n")
    File.rm_rf!(gone)
  end

  defp leading_dash_cache!(workspace) do
    cache = Path.join([workspace, ".cache", "js", "-s"])
    File.mkdir_p!(cache)
    File.write!(Path.join(cache, "cache.txt"), "disposable cache\n")
  end

  defp assert_expected_hold(status) do
    assert status["blockers"] != [], inspect(status)
    assert Enum.all?(status["blockers"], &(&1["reason"] == "uncaptured_work")),
           inspect(status)
  end

  defp unpushed_repo!(parent, name) do
    git!(parent, ["init", "-q", "-b", "main", name])
    repo = Path.join(parent, name)
    File.write!(Path.join(repo, "work.txt"), "unpushed\n")
    git!(repo, ["add", "work.txt"])
    git!(repo, ["commit", "-q", "-m", "work"])
    repo
  end

  defp git!(dir, args) do
    {out, code} =
      System.cmd(
        "git",
        ["-c", "user.name=e2e", "-c", "user.email=e2e@example.invalid" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    assert code == 0, "git #{Enum.join(args, " ")}: #{out}"
  end

  # The report an older release left on a row it marked stuck.
  defp stuck_report(path, detail) do
    JSON.encode!(%{
      "removed_count" => 0,
      "archive_created" => false,
      "unrecorded" => [],
      "losses" => [%{"kind" => "git", "path" => path, "detail" => detail}],
      "blockers" => ["uncaptured_work", "cleanup_command_failed"],
      "blocker_details" => [
        %{"reason" => "uncaptured_work", "path" => "git:" <> path},
        %{"reason" => "cleanup_command_failed", "exit" => 2}
      ],
      "blocker_signature" => [
        ["cleanup_command_failed", nil],
        ["uncaptured_work", "git:" <> path]
      ],
      "blocker_streak" => 3,
      "stuck" => true,
      "operator_actions" => [
        "Capture or copy the listed work, or acknowledge the exact inventory, then retry."
      ]
    })
  end

  # What a move that copied but could not remove its source leaves behind.
  defp read_only_leftover!(base_dir, archive_root) do
    for {root, files} <- [
          {Path.join(base_dir, "archive"), ["report.txt"]},
          {archive_root, ["report.txt", "only-moved.txt"]}
        ] do
      evidence = Path.join([root, "read-only-leftover", "evidence"])
      File.mkdir_p!(evidence)

      Enum.each(files, fn name ->
        path = Path.join(evidence, name)
        File.write!(path, String.replace(Path.rootname(name), "-", " ") <> "\n")
        File.chmod!(path, 0o444)
      end)

      File.chmod!(evidence, 0o555)
    end
  end

  defp await_gone(path, attempts \\ 600) do
    cond do
      not File.exists?(path) -> :ok
      attempts == 0 -> flunk("#{path} was not moved")
      true -> Process.sleep(100) && await_gone(path, attempts - 1)
    end
  end

  # Archives live in their own directory. The free-space reserve is off so
  # that what this test archives does not depend on the host's free disk.
  defp cleanup_env(archive_root) do
    [
      {"TIGHTBEAM_ARCHIVE_DIR", archive_root},
      {"TIGHTBEAM_WORKSPACE_ARCHIVE_RESERVE_BYTES", "0"},
      {"TIGHTBEAM_WORKSPACE_ARCHIVE_RESERVE_PERCENT", "0"}
    ]
  end

  defp archive_path(root, key), do: Path.join(root, Base.url_encode64(key, padding: false))

  defp assert_history_moved(ctx, files, archive) do
    home = Path.join([ctx.base_dir, "homes", "e2e", ctx.leg.harness])

    Enum.each(files, fn path ->
      refute File.exists?(path), "#{path} was not moved"

      moved =
        Path.join([
          archive,
          ".tightbeam-harness-history",
          ctx.leg.harness,
          Path.relative_to(path, home)
        ])

      assert File.exists?(moved), "#{path} is not at #{moved}"
    end)
  end

  defp nullable_q(nil), do: "NULL"
  defp nullable_q(value), do: q(value)

  defp cleanup_audit(ctx, key) do
    Substrate.query(
      ctx.base_dir,
      "SELECT kind, detail FROM lifecycle_events WHERE subject=#{q(key)} AND kind LIKE 'retired_workspace_cleanup_%' ORDER BY id"
    )
  end

  defp artifact_home(ctx, artifact_id) do
    [%{"state" => state, "home" => home}] =
      Substrate.query(
        ctx.base_dir,
        "SELECT state, home FROM artifacts WHERE artifactId=#{q(artifact_id)}"
      )

    {state, home}
  end

  defp create_session(ctx, name) do
    {status, created} =
      SimClient.post_json(ctx.client, "/api/streams", %{
        "displayName" => name,
        "idempotencyKey" => "e2e-cleanup-#{System.unique_integer([:positive])}"
      })

    key = get_in(created, ["stream", "sessionKey"]) || created["sessionKey"]
    assert status in [200, 201] and is_binary(key), "stream create: #{status} #{inspect(created)}"
    key
  end

  defp run_turn(ctx, key) do
    {:ok, client, id} = SimClient.post(ctx.client, key, "Say OK.")

    assert {:ok, %{"status" => "delivered"}} =
             Substrate.await_turn_terminal(ctx.base_dir, id, ctx.turn_wait_ms)

    %{ctx | client: client}
  end

  # The history files the harness CLI wrote for the session's threads, where
  # it wrote them.
  defp history_files(ctx, key) do
    home = Path.join([ctx.base_dir, "homes", "e2e", ctx.leg.harness])

    for %{"harnessSessionId" => id} <-
          Substrate.query(
            ctx.base_dir,
            "SELECT DISTINCT harnessSessionId FROM harness_pointers WHERE sessionKey=#{q(key)}"
          ),
        path <-
          (case ctx.leg.harness do
             "codex" ->
               Path.wildcard(Path.join([home, "sessions", "**", "rollout-*-#{id}.jsonl"]))

             "claude" ->
               Path.wildcard(Path.join([home, "projects", "*", "#{id}.jsonl"]))
           end),
        do: path
  end

  # A long-running process working in `dir`. The sandbox runs the gateway in
  # its own user namespace, where a process outside it cannot be inspected;
  # the service joins that namespace, as a service the gateway's host runs
  # would be visible to it. A host without user namespaces (macOS) runs the
  # service directly.
  defp start_service!(ctx, dir) do
    gateway =
      case File.read_link("/proc/self/ns/user") do
        {:ok, own} ->
          ctx.sandbox.gateway.os_pid
          |> Tightbeam.ClientE2E.LegGateway.descendant_pids()
          |> Enum.find(fn pid ->
            (Tightbeam.ClientE2E.LegGateway.process_command(pid) || "") =~ "beam.smp" and
              File.read_link("/proc/#{pid}/ns/user") not in [{:ok, own}, {:error, :enoent}]
          end)

        {:error, _} ->
          nil
      end

    {executable, args} =
      if gateway,
        do:
          {System.find_executable("nsenter"),
           [
             "--target",
             gateway,
             "--user",
             "--preserve-credentials",
             "--wd=" <> dir,
             "sleep",
             "900"
           ]},
        else: {System.find_executable("sleep"), ["900"]}

    port = Port.open({:spawn_executable, executable}, [:binary, args: args, cd: dir])
    {:os_pid, pid} = Port.info(port, :os_pid)
    Process.sleep(500)
    assert {_, 0} = System.cmd("kill", ["-0", to_string(pid)]), "the service did not start"
    pid
  end

  defp workdir(ctx, key) do
    digest = :crypto.hash(:sha256, key) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    Path.join([ctx.base_dir, "work", digest])
  end

  defp cli(ctx, args, cd \\ nil) do
    {out, code} =
      System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
        cd: cd || ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    assert code == 0, "tightbeam #{Enum.join(args, " ")} exited #{code}: #{out}"
    {:ok, JSON.decode!(out)}
  end

  defp cli_report(ctx, args) do
    {out, _code} =
      System.cmd(Path.join(ctx.base_dir, "bin/tightbeam"), args,
        cd: ctx.sandbox.dir,
        env: [
          {"HOME", ctx.sandbox.home},
          {"TMPDIR", ctx.sandbox.tmp},
          {"TIGHTBEAM_BASE_DIR", ctx.base_dir}
        ]
      )

    JSON.decode!(out)
  end

  defp status!(ctx, key) do
    {:ok, %{"cleanups" => [row]}} =
      cli(ctx, ["workspace-cleanup", "status", "--session", key, "--as-user", ctx.client.user_id])

    row
  end

  defp cleanup_row(ctx, key) do
    Substrate.query(
      ctx.base_dir,
      "SELECT completed, reason, archivePath, report FROM retired_workspace_cleanup WHERE sessionKey=#{q(key)}"
    )
  end

  defp await_cleanup(ctx, key, done?, timeout_ms \\ 300_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    Stream.repeatedly(fn ->
      row = List.first(cleanup_row(ctx, key))

      cond do
        row && done?.(Map.update(row, "report", "", &(&1 || ""))) ->
          row

        System.monotonic_time(:millisecond) > deadline ->
          flunk("cleanup of #{key} did not get there: #{inspect(row)}")

        true ->
          Process.sleep(1_000)
          nil
      end
    end)
    |> Enum.find(& &1)
  end

  defp restart(ctx, while_stopped, env) do
    client = SimClient.disconnect(ctx.client)
    {:ok, sandbox} = Sandbox.restart(ctx.sandbox, while_stopped, env)

    {:ok, client} = SimClient.reconnect(client)

    %{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}
  end

  # Thousands of retired sessions' cleanup rows and archived artifacts, as a
  # long-lived installation accumulates them: most finished by a release
  # whose reports did not say whether an archive was kept, a few hundred
  # stuck with long loss lists. Copies of a real session and artifact row.
  defp seed_backlog(ctx, template_session, template_artifact, archive_root) do
    losses =
      Enum.map(1..200, fn n ->
        %{
          "kind" => "git",
          "path" => "repo-#{n}",
          "detail" =>
            "unpushed_commits=1 stashes=0 modified=0 untracked=0 state=#{String.duplicate("a", 40)}"
        }
      end)

    stuck =
      JSON.encode!(%{
        "removed_count" => 0,
        "blockers" => ["cleanup_command_failed"],
        "losses" => losses,
        "stuck" => true,
        "held_archive" => true,
        "harness_history_moved" => true
      })

    finished = ~s({"removed_count":3,"blockers":[],"harness_history_moved":true})

    sql(ctx, """
    BEGIN;
    #{copy_rows(ctx, "sessions", "sessionKey", template_session, 8_000, %{"sessionKey" => "'e2e-backlog-' || n", "state" => "'retired'", "displayName" => "'Backlog ' || n"})}
    INSERT INTO retired_workspace_cleanup(sessionKey,completed,nextAt,archivePath,report,reason,attempts)
    WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n < 8000)
    SELECT 'e2e-backlog-' || n,
           CASE WHEN n % 20 = 0 THEN 0 ELSE 1 END,
           4102444800000,
           #{q(archive_root)} || '/backlog-' || n,
           CASE WHEN n % 20 = 0 THEN #{q(stuck)} ELSE #{q(finished)} END,
           CASE WHEN n % 20 = 0 THEN 'stuck: cleanup_command_failed' ELSE NULL END,
           3
    FROM seq;
    #{copy_rows(ctx, "artifacts", "artifactId", template_artifact, 90_000, %{"artifactId" => "'e2e-backlog-' || n", "state" => "'archived'", "home" => "#{q(archive_root)} || '/backlog-' || (n % 9000) || '/file-' || n"})}
    COMMIT;
    """)
  end

  defp copy_rows(ctx, table, key_column, template, count, overrides) do
    columns =
      Substrate.query(ctx.base_dir, "SELECT name, type, pk FROM pragma_table_info(#{q(table)})")

    unique =
      for %{"name" => index} <-
            Substrate.query(
              ctx.base_dir,
              "SELECT name FROM pragma_index_list(#{q(table)}) WHERE \"unique\"=1"
            ),
          %{"name" => column} <-
            Substrate.query(ctx.base_dir, "SELECT name FROM pragma_index_info(#{q(index)})"),
          into: MapSet.new(),
          do: column

    values =
      Enum.map_join(columns, ",", fn %{"name" => name, "type" => type, "pk" => pk} ->
        cond do
          Map.has_key?(overrides, name) ->
            overrides[name]

          pk > 0 and String.upcase(type) == "INTEGER" ->
            "NULL"

          MapSet.member?(unique, name) ->
            ~s(CASE WHEN "#{name}" IS NULL THEN NULL ELSE "#{name}" || '-' || n END)

          true ->
            ~s("#{name}")
        end
      end)

    names = Enum.map_join(columns, ",", &~s("#{&1["name"]}"))

    """
    INSERT INTO #{table}(#{names})
    WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n < #{count})
    SELECT #{values} FROM seq, #{table} AS template WHERE template."#{key_column}" = #{q(template)};
    """
  end

  defp sql(ctx, statements) do
    case System.cmd("sqlite3", [Path.join(ctx.base_dir, "state.db"), statements],
           stderr_to_stdout: true
         ) do
      {_, 0} -> :ok
      {out, code} -> flunk("sqlite3 exited #{code}: #{out}")
    end
  end

  defp count(text, needle), do: text |> String.split(needle) |> length() |> Kernel.-(1)

  defp q(value), do: "'" <> String.replace(value, "'", "''") <> "'"
end
