defmodule Tightbeam.WitnessedCommandTest do
  # The real CLI asks a real router to admit the run, the gateway opens the
  # real supervisor on its launch channel, and the supervisor reports what it
  # measured. Only harmless synthetic commands run.
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{Archetypes, DB, Gateway, Model, Org, Roles, Rules}
  alias Tightbeam.CommandExecutions.{Witness, WitnessLaunch}
  alias Tightbeam.Wire.Router

  @binary Path.expand("../cli/target/release/tightbeam", __DIR__)

  setup do
    assert File.exists?(@binary),
           "build the CLI first: cargo build --release --manifest-path cli/Cargo.toml"

    db = :"witnessed_command_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    tasks = start_supervised!({Task.Supervisor, []})

    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-witness-#{System.unique_integer([:positive])}")

    workdir = Path.join(base_dir, "work/session/repo")
    File.mkdir_p!(workdir)
    on_exit(fn -> File.rm_rf!(base_dir) end)

    :ok = Tightbeam.Schema.ensure_all(db)
    host = Tightbeam.Placement.local_host_name()
    ssh = fake_ssh!(base_dir)

    register_hosts(db, %{
      host => %{ssh: nil, base_dir: base_dir, cli_bin: nil},
      "witness-satellite" => %{
        ssh: "satellite.invalid",
        base_dir: base_dir,
        cli_bin: Path.dirname(@binary)
      },
      "witness-bare-satellite" => %{ssh: "bare.invalid", base_dir: base_dir, cli_bin: nil}
    })

    {:ok, _} =
      DB.query(db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 1, 1)")

    session =
      Org.create(db, %{
        session_key: "witness-holder",
        display_name: "Witness Holder",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: host,
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Roles.create!(db, "witness-holder", "carla", session.session_key)

    config = %{
      db: db,
      base_dir: base_dir,
      cwd: base_dir,
      cli_bin: Path.dirname(@binary),
      default_harness: :claude,
      default_model: Model.new("fable"),
      wake_tick_ms: 1_000,
      witness_launcher: &WitnessLaunch.start(&1, &2, task_supervisor: tasks),
      witness_ssh: ssh.path
    }

    Archetypes.load!(base_dir)
    handlers = Gateway.handlers(config)
    Rules.load!(base_dir, Map.keys(handlers))

    router =
      Router.init(
        db: db,
        base_dir: base_dir,
        handlers: handlers,
        cli_token: "tbc_witness",
        session_status: fn _ -> nil end
      )

    bandit =
      start_supervised!(
        {Bandit, plug: {Router, router}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)

    File.write!(
      Path.join(base_dir, "work/session/.tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: session.cli_token,
        sessionKey: session.session_key
      })
    )

    ctx = %{
      db: db,
      workdir: workdir,
      base_dir: base_dir,
      url: "http://127.0.0.1:#{port}",
      ssh: ssh
    }

    {created, 0} = cli(ctx, ["work-item-create", "--title", "witnessed run"])
    item = JSON.decode!(created)["id"]

    {assigned, 0} =
      cli(ctx, [
        "assign",
        "--session",
        "witness-holder",
        "--subject",
        "run the checks",
        "--effect-kind",
        "evidence",
        "--work-item",
        item
      ])

    Map.put(ctx, :assignment, JSON.decode!(assigned)["id"])
  end

  test "a supervised run measures argv, directory, exit and both streams", ctx do
    script =
      ~s(printf out; printf err >&2; printf x >> runs; [ -z "$1" ] && [ "$2" = b ] && exit 3)

    argv = ["sh", "-c", script, "zero", "", "b"]

    assert {"out", 3} = cli(ctx, ["run", "--witness", "--key", "k1", "--"] ++ argv)
    row = only_row(ctx)

    assert row.state == "finished"
    assert row.exit_code == 3 and is_nil(row.signal)
    assert row.assignment_id == ctx.assignment

    # The CLI and the gateway agree on the canonical digest, and the
    # supervisor measured the argv the gateway authorized.
    digest = Witness.argv_sha256(argv)

    assert row.request["argv"] == %{
             "encoding" => "tightbeam-argv-v1",
             "count" => 6,
             "sha256" => digest
           }

    assert row.measurement["argv"]["sha256"] == digest
    assert row.measurement["argv"]["count"] == 6
    assert row.measurement["cwd"] == real(ctx.workdir)

    assert row.measurement["streams"] == %{
             "stdout" => %{"state" => "complete", "bytes" => 3, "sha256" => sha("out")},
             "stderr" => %{"state" => "complete", "bytes" => 3, "sha256" => sha("err")}
           }

    # Outside any repository git refuses to answer; that is a git failure
    # with a fixed reason, not an observation that there is no working tree.
    outside = %{
      "state" => "unavailable",
      "reason" => "git rev-parse --is-inside-work-tree failed"
    }

    assert %{"before" => ^outside, "after" => ^outside} =
             drop_times(row.measurement["workingTree"])

    # Raw arguments and output stay out of the record.
    {:ok, [[stored]]} =
      DB.query(
        ctx.db,
        "SELECT commandJson || witnessRequest || witnessMeasurement FROM command_executions"
      )

    refute stored =~ "printf"

    # The same key and request returns the same execution without running it.
    assert {"", 3} = cli(ctx, ["run", "--witness", "--key", "k1", "--"] ++ argv)
    assert File.read!(Path.join(ctx.workdir, "runs")) == "x"
    assert [_] = rows(ctx)

    # The same key with a different command is a conflict and runs nothing.
    assert {"", 125} = cli(ctx, ["run", "--witness", "--key", "k1", "--", "sh", "-c", "exit 0"])
    assert File.read!(Path.join(ctx.workdir, "runs")) == "x"

    {receipt, 0} = cli(ctx, ["run", "--witness", "--receipt", row.execution_id])
    receipt = JSON.decode!(receipt)
    assert receipt["state"] == "finished"
    assert receipt["measured"]["exitCode"] == 3
    refute Map.has_key?(receipt["request"], "command")
  end

  test "a signal, a missing program and a late background stream stay distinct", ctx do
    assert {"", 143} = cli(ctx, ["run", "--witness", "--", "sh", "-c", "kill -TERM $$"])
    signaled = only_row(ctx)
    assert signaled.state == "finished" and signaled.signal == 15 and is_nil(signaled.exit_code)

    assert {"", 125} = cli(ctx, ["run", "--witness", "--", "tightbeam-witness-no-such-program"])
    assert %{state: "not_started", last_error: "exec failed: " <> _} = newest(ctx)

    # The direct child exits while a background process still holds stdout.
    # The exit is known at once; the stream completes later on the same row.
    {_output, 0} =
      cli(ctx, ["run", "--witness", "--", "sh", "-c", "(sleep 1; printf late) & printf early"])

    late = newest(ctx)
    assert late.state == "finished" and late.exit_code == 0

    completed =
      eventually(fn ->
        row = get(ctx, late.execution_id)
        row.measurement["streams"]["stdout"]["state"] == "complete" && row
      end)

    assert completed.measurement["streams"]["stdout"] ==
             %{"state" => "complete", "bytes" => 9, "sha256" => sha("earlylate")}

    assert completed.finished_at == late.finished_at
  end

  test "accounting is optional; a bad assignment or step refuses before launch", ctx do
    assert {"", 125} =
             cli(ctx, ["run", "--witness", "--assignment", "asg_missing", "--", "true"])

    assert {"", 125} = cli(ctx, ["run", "--witness", "--step", "no-such-step", "--", "true"])
    assert rows(ctx) == []

    # Holding two open assignments leaves none unambiguous: the run belongs
    # to the holder session alone, and only that session reads it back.
    {_, 0} =
      cli(ctx, [
        "assign",
        "--session",
        "witness-holder",
        "--subject",
        "second",
        "--effect-kind",
        "evidence"
      ])

    assert {"", 0} = cli(ctx, ["run", "--witness", "--", "true"])
    session_only = only_row(ctx)
    assert session_only.state == "finished" and is_nil(session_only.assignment_id)

    {receipt, 0} = cli(ctx, ["run", "--witness", "--receipt", session_only.execution_id])

    assert %{"assignmentId" => nil, "holderSessionKey" => "witness-holder"} =
             JSON.decode!(receipt)
  end

  test "an identical retry returns its execution after its accounting changes", ctx do
    runs = Path.join(ctx.workdir, "runs")
    explicit = ["run", "--witness", "--assignment", ctx.assignment, "--key", "explicit", "--"]
    assert {"", 0} = cli(ctx, explicit ++ ["sh", "-c", "printf x >> runs"])

    # The explicit assignment ends; the retry still names the same request.
    {_, 0} = cli(ctx, ["revoke-assignment", ctx.assignment, "--reason", "done"])
    assert {"", 0} = cli(ctx, explicit ++ ["sh", "-c", "printf x >> runs"])
    assert File.read!(runs) == "x"

    # With no open assignment the run belongs to the session alone. Opening
    # one afterwards would change automatic accounting for a new run, not
    # for this retry.
    automatic = ["run", "--witness", "--key", "automatic", "--", "sh", "-c", "printf y >> runs"]
    assert {"", 0} = cli(ctx, automatic)
    {_, 0} = cli(ctx, ["assign", "--session", "witness-holder", "--subject", "later"])
    assert {"", 0} = cli(ctx, automatic)
    assert File.read!(runs) == "xy"

    assert [%{assignment_id: assigned}, %{assignment_id: nil}] = rows(ctx)
    assert assigned == ctx.assignment

    # A changed request under a used key is still refused and runs nothing.
    assert {"", 125} = cli(ctx, ["run", "--witness", "--key", "automatic", "--", "true"])
    assert length(rows(ctx)) == 2
  end

  test "another session cannot read a session-only receipt", ctx do
    {_, 0} = cli(ctx, ["revoke-assignment", ctx.assignment, "--reason", "done"])
    assert {"", 0} = cli(ctx, ["run", "--witness", "--", "true"])
    %{execution_id: id, assignment_id: nil} = only_row(ctx)

    other = other_session(ctx)
    assert {_, status} = cli(other, ["run", "--witness", "--receipt", id])
    assert status != 0
  end

  test "a lost launch channel is unknown; one that never opened did not start", ctx do
    {_, 0} = cli(ctx, ["run", "--witness", "--", "true"])
    row = only_row(ctx)
    rewind(ctx, row.execution_id, "started")

    # A coordinator restart inside the same gateway leaves a channel that
    # gateway still owns alone.
    :ok = Witness.reconcile(ctx.db)
    assert get(ctx, row.execution_id).state == "started"

    # After a gateway restart the channel belonged to an earlier gateway.
    {:ok, _} =
      DB.query(
        ctx.db,
        """
        UPDATE command_executions
           SET witnessRequest = json_set(witnessRequest, '$.launchOwner', 'gateway-earlier')
         WHERE executionId = ?1
        """,
        [row.execution_id]
      )

    :ok = Witness.reconcile(ctx.db)
    unknown = get(ctx, row.execution_id)
    assert unknown.state == "started_unknown"
    assert unknown.last_error =~ "launch channel ended"
    assert is_nil(unknown.exit_code)

    # A supervisor that could not be spawned provably never ran.
    {_, 0} = cli(ctx, ["run", "--witness", "--", "true"])
    second = newest(ctx)
    rewind(ctx, second.execution_id, "prepared")

    :ok =
      WitnessLaunch.run(ctx.db, %{
        execution_id: second.execution_id,
        command: [Path.join(ctx.workdir, "no-such-supervisor")],
        manifest: %{}
      })

    assert %{state: "not_started", last_error: "launch channel could not open" <> _} =
             get(ctx, second.execution_id)
  end

  test "a satellite run launches its own supervisor over the host's ssh destination", ctx do
    satellite = session_on(ctx, "witness-satellite-holder", "witness-satellite")

    script = "printf out; printf err >&2; printf x >> runs; exit 3"
    run = ["run", "--witness", "--key", "s1", "--", "sh", "-c", script]
    assert {"out", 3} = cli(satellite, run)

    assert File.read!(ctx.ssh.destinations) == "satellite.invalid\n"
    %{execution_id: id} = row = only_row(ctx)
    assert row.state == "finished" and row.exit_code == 3

    assert row.request["placement"] == %{"kind" => "satellite", "host" => "witness-satellite"}
    assert row.request["channel"] == "gateway-ssh"

    # The satellite's supervisor measured the caller's directory and both
    # streams, as a local run does.
    assert row.measurement["cwd"] == real(satellite.workdir)

    assert row.measurement["streams"] == %{
             "stdout" => %{"state" => "complete", "bytes" => 3, "sha256" => sha("out")},
             "stderr" => %{"state" => "complete", "bytes" => 3, "sha256" => sha("err")}
           }

    {receipt, 0} = cli(satellite, ["run", "--witness", "--receipt", id])

    assert %{
             "state" => "finished",
             "holderSessionKey" => "witness-satellite-holder",
             "measured" => %{"exitCode" => 3}
           } = JSON.decode!(receipt)

    # The same key and request is the same execution: it returns the
    # recorded exit and opens no second ssh connection.
    assert {"", 3} = cli(satellite, run)
    assert File.read!(Path.join(satellite.workdir, "runs")) == "x"
    assert File.read!(ctx.ssh.destinations) == "satellite.invalid\n"
    assert [_] = rows(ctx)
  end

  test "a satellite whose acknowledgement is lost still has its committed exit", ctx do
    satellite = session_on(ctx, "witness-satellite-holder", "witness-satellite")
    File.write!(ctx.ssh.mode, "drop-ack")

    script = "printf x >> runs; printf ok; exit 4"
    run = ["run", "--witness", "--key", "ack", "--", "sh", "-c", script]

    {output, 4} = cli(satellite, run, stderr_to_stdout: true)

    assert output =~ "ok"
    assert output =~ "has not confirmed it recorded this result"
    assert %{state: "finished", exit_code: 4, execution_id: id} = only_row(ctx)

    # Retrying after the caller saw no confirmation returns the committed
    # exit; the command is not run a second time.
    File.write!(ctx.ssh.mode, "normal")
    assert {"", 4} = cli(satellite, run)
    assert File.read!(Path.join(satellite.workdir, "runs")) == "x"
    assert [%{execution_id: ^id}] = rows(ctx)

    {receipt, 0} = cli(satellite, ["run", "--witness", "--receipt", id])
    assert %{"state" => "finished", "measured" => %{"exitCode" => 4}} = JSON.decode!(receipt)
  end

  test "a satellite that could not start the command differs from one never reached", ctx do
    satellite = session_on(ctx, "witness-satellite-holder", "witness-satellite")

    # The satellite's supervisor ran and reported that the program could not
    # be executed: the run provably did not start.
    assert {"", 125} =
             cli(satellite, ["run", "--witness", "--", "tightbeam-witness-no-such-program"])

    assert %{state: "not_started", last_error: "exec failed: " <> _} = only_row(ctx)

    # An ssh connection that fails before the supervisor reports anything
    # cannot show that nothing ran, so the receipt is unknown, never
    # not_started. The caller waits for an attach that never comes, so it
    # is stopped once the gateway's record is read.
    File.write!(ctx.ssh.mode, "unreachable")

    caller =
      Task.async(fn ->
        cli(satellite, ["run", "--witness", "--", "sh", "-c", "printf x >> runs"])
      end)

    unreached =
      eventually(fn ->
        row = newest(ctx)
        row.state == "started_unknown" && row
      end)

    Task.shutdown(caller, :brutal_kill)
    assert unreached.last_error =~ "launch channel"
    assert is_nil(unreached.exit_code) and is_nil(unreached.finished_at)
    refute File.exists?(Path.join(satellite.workdir, "runs"))
    assert File.read!(ctx.ssh.destinations) == "satellite.invalid\nsatellite.invalid\n"

    # A satellite with no registered CLI is refused before any connection.
    bare = session_on(ctx, "witness-bare-holder", "witness-bare-satellite")
    assert {"", 125} = cli(bare, ["run", "--witness", "--", "true"])
    assert length(rows(ctx)) == 2
    refute File.read!(ctx.ssh.destinations) =~ "bare.invalid"
  end

  test "a satellite transport lost mid-run is unknown and is never run again", ctx do
    satellite = session_on(ctx, "witness-satellite-holder", "witness-satellite")
    File.write!(ctx.ssh.mode, "lose")
    script = "sleep 1; printf done >> runs; printf done"
    run = ["run", "--witness", "--key", "lost", "--", "sh", "-c", script]

    # The command itself still runs to its end in the caller's terminal.
    {output, 0} = cli(satellite, run, stderr_to_stdout: true)
    assert output =~ "done"
    assert output =~ "has not confirmed it recorded this result"

    %{execution_id: id} = only_row(ctx)
    unknown = eventually(fn -> (row = get(ctx, id)).state == "started_unknown" && row end)
    assert is_nil(unknown.exit_code) and is_nil(unknown.finished_at)

    # The same request under the same key is the same execution, still unknown.
    File.write!(ctx.ssh.mode, "normal")
    assert {"", 124} = cli(satellite, run)
    assert File.read!(Path.join(satellite.workdir, "runs")) == "done"
    assert [_] = rows(ctx)
  end

  defp rewind(ctx, id, state) do
    {:ok, _} =
      DB.query(
        ctx.db,
        """
        UPDATE command_executions SET state=?2, exitCode=NULL, signal=NULL, finishedAt=NULL
         WHERE executionId=?1
        """,
        [id, state]
      )
  end

  defp other_session(ctx),
    do: session_on(ctx, "witness-other", Tightbeam.Placement.local_host_name())

  defp session_on(ctx, key, host) do
    session =
      Org.create(ctx.db, %{
        session_key: key,
        display_name: key,
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: host,
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    dir = Path.join([ctx.base_dir, "work", key])
    File.mkdir_p!(Path.join(dir, "repo"))

    File.write!(
      Path.join(dir, ".tightbeam-session"),
      JSON.encode!(%{url: ctx.url, token: session.cli_token, sessionKey: session.session_key})
    )

    %{ctx | workdir: Path.join(dir, "repo")}
  end

  # Stands in for ssh on this machine. Like ssh, it drops its options and the
  # destination and hands the remote command line to a shell. "drop-ack"
  # passes only the manifest to the remote side, so the gateway's
  # acknowledgement never arrives; "lose" relays the first two frames and
  # then ends, as a dropped connection does while the command still runs;
  # "unreachable" exits 255 at once, as ssh does when it cannot connect.
  defp fake_ssh!(base_dir) do
    dir = Path.join(base_dir, "fake-ssh")
    File.mkdir_p!(dir)
    path = Path.join(dir, "ssh")
    mode = Path.join(dir, "mode")
    destinations = Path.join(dir, "destinations")
    File.write!(mode, "normal")

    File.write!(path, """
    #!/bin/sh
    while [ $# -gt 0 ]; do
      case "$1" in
        -o) shift 2 ;;
        -*) shift ;;
        *) break ;;
      esac
    done
    printf '%s\\n' "$1" >> '#{destinations}'
    shift
    case "$(cat '#{mode}')" in
      drop-ack)
        IFS= read -r manifest
        printf '%s\\n' "$manifest" | sh -c "$*" &
        remote=$!
        cat > /dev/null &
        wait "$remote"
        ;;
      lose)
        ( sh -c "$*" <&3 & ) 3<&0 | {
          IFS= read -r first; printf '%s\\n' "$first"
          IFS= read -r second; printf '%s\\n' "$second"
        }
        ;;
      unreachable)
        exit 255
        ;;
      *)
        exec sh -c "$*"
        ;;
    esac
    """)

    File.chmod!(path, 0o755)
    %{path: path, mode: mode, destinations: destinations}
  end

  defp drop_times(tree),
    do: Map.new(tree, fn {side, seen} -> {side, Map.delete(seen, "observedAt")} end)

  test "a run in a repository records a before and after working-tree observation", ctx do
    repo = ctx.workdir
    git!(repo, ["init", "-q"])
    git!(repo, ["remote", "add", "origin", "https://reader:hunter2@example.invalid/org/repo.git"])
    File.write!(Path.join(repo, "tracked.txt"), "one\n")
    File.write!(Path.join(repo, ".gitignore"), "*.log\n")
    git!(repo, ["add", "tracked.txt", ".gitignore"])
    identity = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid"]
    git!(repo, identity ++ ["commit", "-qm", "c"])
    commit = String.trim(git!(repo, ["rev-parse", "HEAD"]))
    File.write!(Path.join(repo, "build.log"), "ignored")
    nested = Path.join(repo, "vendor/inner")
    File.mkdir_p!(nested)
    git!(nested, ["init", "-q"])
    index = File.read!(Path.join(repo, ".git/index"))

    script = "printf two >> tracked.txt; printf new > new.txt"
    assert {"", 0} = cli(ctx, ["run", "--witness", "--", "sh", "-c", script])

    {receipt, 0} = cli(ctx, ["run", "--witness", "--receipt", only_row(ctx).execution_id])
    tree = JSON.decode!(receipt)["measured"]["workingTree"]

    # The remote label keeps no user information, and the commit is the one
    # seen before the command ran.
    assert tree["repo"] == "https://example.invalid/org/repo.git"
    assert tree["commit"] == commit

    assert tree["coverage"] == %{
             "tracked" => "content",
             "staged" => "content",
             "untracked" => "content",
             "ignored" => "count",
             "nested" => "count"
           }

    %{"before" => earlier, "after" => later} = tree
    assert earlier["state"] == "observed" and later["state"] == "observed"
    assert earlier["root"] == real(repo) and later["commit"] == commit
    assert is_integer(earlier["observedAt"]) and later["observedAt"] >= earlier["observedAt"]

    # The edit to a tracked file and the new untracked file are seen; the
    # index, the ignored file and the nested repository are unchanged.
    assert earlier["tracked"]["changed"] == false and later["tracked"]["changed"] == true
    assert earlier["tracked"]["sha256"] != later["tracked"]["sha256"]
    assert %{"state" => "complete", "files" => 0} = earlier["untracked"]
    assert %{"state" => "complete", "files" => 1} = later["untracked"]
    assert earlier["untracked"]["sha256"] != later["untracked"]["sha256"]
    assert earlier["index"] == later["index"] and earlier["index"]["entries"] == 2
    assert earlier["staged"] == later["staged"] and earlier["staged"]["changed"] == false
    assert earlier["ignored"] == %{"entries" => 1} and later["ignored"] == %{"entries" => 1}
    assert earlier["nested"] == %{"submodules" => 0, "repositories" => 1}

    # Observing wrote nothing to the repository, and no credential reached
    # the record.
    assert File.read!(Path.join(repo, ".git/index")) == index
    {:ok, [[stored]]} = DB.query(ctx.db, "SELECT witnessMeasurement FROM command_executions")
    refute stored =~ "hunter2"
  end

  test "the observed repository is the command's own directory, trailing space included",
       ctx do
    identity = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid"]

    [plain, spaced] =
      for {name, file} <- [{"app", "plain.txt"}, {"app ", "spaced.txt"}] do
        dir = Path.join(ctx.workdir, name)
        File.mkdir_p!(dir)
        git!(dir, ["init", "-q"])
        File.write!(Path.join(dir, file), name)
        git!(dir, ["add", file])
        git!(dir, identity ++ ["commit", "-qm", name])
        %{dir: dir, commit: String.trim(git!(dir, ["rev-parse", "HEAD"]))}
      end

    assert plain.commit != spaced.commit
    in_spaced = %{ctx | workdir: spaced.dir}
    assert {"", 0} = cli(in_spaced, ["run", "--witness", "--", "true"])

    {receipt, 0} = cli(ctx, ["run", "--witness", "--receipt", only_row(ctx).execution_id])
    measured = JSON.decode!(receipt)["measured"]

    assert measured["cwd"] == real(spaced.dir)
    assert measured["workingTree"]["commit"] == spaced.commit
    assert measured["workingTree"]["before"]["root"] == real(spaced.dir)
    assert measured["workingTree"]["after"]["commit"] == spaced.commit
  end

  test "git's own answer, not a failure, says there is no working tree", ctx do
    repo = ctx.workdir
    git!(repo, ["init", "-q"])
    inside_git = %{ctx | workdir: Path.join(repo, ".git")}
    assert {"", 0} = cli(inside_git, ["run", "--witness", "--", "true"])

    none = %{"state" => "no_working_tree"}

    assert %{"before" => ^none, "after" => ^none} =
             drop_times(only_row(ctx).measurement["workingTree"])
  end

  test "an untracked file that cannot be read leaves no untracked digest", ctx do
    repo = ctx.workdir
    git!(repo, ["init", "-q"])
    secret = Path.join(repo, "unreadable.txt")
    File.write!(secret, "x")
    File.chmod!(secret, 0o000)
    on_exit(fn -> File.chmod(secret, 0o600) end)

    assert File.read(secret) == {:error, :eacces},
           "this fixture needs a runner that file permissions apply to (not root)"

    assert {"", 0} = cli(ctx, ["run", "--witness", "--", "true"])
    tree = only_row(ctx).measurement["workingTree"]

    for side <- ["before", "after"] do
      assert %{"state" => "observed", "untracked" => untracked} = tree[side]
      assert untracked == %{"state" => "unreadable", "files" => 1, "sha256" => nil}
    end
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir)
    output
  end

  # git stops searching at the test's own directory, so a temporary root
  # inside some enclosing repository never stands in for the test's own.
  defp cli(ctx, args, opts \\ []) do
    System.cmd(
      @binary,
      args,
      [
        cd: ctx.workdir,
        env: [
          {"TIGHTBEAM_URL", nil},
          {"TIGHTBEAM_TOKEN", nil},
          {"GIT_CEILING_DIRECTORIES", Path.dirname(ctx.workdir)}
        ]
      ] ++ opts
    )
  end

  defp rows(ctx) do
    {:ok, rows} =
      DB.query(ctx.db, "SELECT executionId FROM command_executions ORDER BY preparedAt, rowid")

    Enum.map(rows, fn [id] -> get(ctx, id) end)
  end

  defp only_row(ctx) do
    assert [row] = rows(ctx)
    row
  end

  defp newest(ctx), do: List.last(rows(ctx))

  defp get(ctx, id) do
    {:ok, [[state, exit_code, signal, assignment, finished, error, request, measurement]]} =
      DB.query(
        ctx.db,
        """
        SELECT state, exitCode, signal, assignmentId, finishedAt, lastError,
               witnessRequest, witnessMeasurement
        FROM command_executions WHERE executionId=?1
        """,
        [id]
      )

    %{
      execution_id: id,
      state: state,
      exit_code: exit_code,
      signal: signal,
      assignment_id: assignment,
      finished_at: finished,
      last_error: error,
      request: request && JSON.decode!(request),
      measurement: measurement && JSON.decode!(measurement)
    }
  end

  defp eventually(fun, attempts \\ 100) do
    case fun.() do
      result when result not in [nil, false] ->
        result

      _ when attempts > 0 ->
        Process.sleep(50)
        eventually(fun, attempts - 1)

      _ ->
        flunk("condition not reached")
    end
  end

  defp real(path) do
    {resolved, 0} = System.cmd("pwd", ["-P"], cd: path)
    String.replace_suffix(resolved, "\n", "")
  end

  defp sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
