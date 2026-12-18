defmodule Tightbeam.DeployCliTest.VersionPlug do
  @moduledoc false
  # Serves the gateway's /version from a file when the test has written one, so a
  # test can show the CLI the build a restarted gateway reports. Every other
  # request goes to the real router.

  import Plug.Conn

  def init(opts), do: opts

  def call(%Plug.Conn{method: "GET", request_path: "/version"} = conn, opts) do
    case File.read(opts.version_file) do
      {:ok, body} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, body)

      {:error, :enoent} ->
        Tightbeam.Wire.Router.call(conn, opts.router_opts)
    end
  end

  def call(conn, opts), do: Tightbeam.Wire.Router.call(conn, opts.router_opts)
end

defmodule Tightbeam.DeployCliTest do
  # `tightbeam deploy` end to end: the real CLI binary against the real gateway
  # router, database and wake scheduler. Only the host's own tools are stand-ins:
  # `systemctl` and the release package's `tightbeam-select` are shell scripts
  # that log each call to one file, which the wake scheduler's delivery callback
  # also writes to, so the file shows the order of start record notice, host
  # changes, restart and result notice.
  use Tightbeam.TestCase, async: false

  @moduletag :cli_integration

  alias Tightbeam.{Archetypes, DB, Escalation, Gateway, Model, Org, Roles, Rules, Wakes}
  alias Tightbeam.Wire.Router

  @host "scratch-gateway"
  @service "tightbeam.service"
  @before_sha "1111111111111111111111111111111111111111"
  @release_commit "a1b2c3d"
  @release_sha "#{@release_commit}0000000000000000000000000000000000"

  setup_all do
    cli_dir = Path.expand("../cli", __DIR__)
    target_dir = Path.join(cli_dir, "target/cli-integration")
    binary = Path.join(target_dir, "release/tightbeam")

    {output, status} =
      System.cmd("cargo", ["build", "--release"],
        cd: cli_dir,
        env: [{"CARGO_TARGET_DIR", target_dir}],
        stderr_to_stdout: true
      )

    if status != 0, do: raise("CLI build failed:\n#{output}")
    {:ok, binary: binary}
  end

  setup %{binary: binary} do
    db = :"deploy_cli_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-deploy-cli-#{System.unique_integer([:positive])}")

    workdir = Path.join(base_dir, "work/session")
    outside = Path.join(base_dir, "outside")
    File.mkdir_p!(workdir)
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf!(base_dir) end)

    :ok = Tightbeam.Schema.ensure_all(db)
    register_hosts(db, %{"testhost" => %{ssh: nil, base_dir: base_dir, cli_bin: nil}})

    {:ok, _} =
      DB.query(db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 1, 1)")

    session_fields = %{
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    }

    owner_main = Org.personal_session_key("carla")

    Org.create(
      db,
      Map.merge(session_fields, %{session_key: owner_main, display_name: "Main", kind: "main"})
    )

    session =
      Org.create(
        db,
        Map.merge(session_fields, %{session_key: "deployer", display_name: "Deployer"})
      )

    Roles.create!(db, "deployer", "carla", session.session_key)

    blob_root = Path.join(base_dir, "artifact-blobs")

    blob_store =
      start_supervised!(
        {Tightbeam.ArtifactBlobStore,
         root: blob_root, budget_bytes: 10_000_000, floor_bytes: 0, floor_percent: 0}
      )

    gateway_config = %{
      db: db,
      base_dir: base_dir,
      cwd: base_dir,
      default_harness: :claude,
      default_model: Model.new("fable"),
      wake_tick_ms: 1_000,
      artifact_blob_root: blob_root,
      artifact_blob_store: blob_store
    }

    Archetypes.load!(base_dir)
    handlers = Gateway.handlers(gateway_config)
    Rules.load!(base_dir, Map.keys(handlers))

    router_opts =
      Router.init(
        db: db,
        base_dir: base_dir,
        handlers: handlers,
        artifact_blob_store: blob_store,
        cli_token: "tbc_deploy_cli",
        session_status: fn _ -> nil end
      )

    version_file = Path.join(outside, "version.json")

    bandit =
      start_supervised!(
        {Bandit,
         plug:
           {Tightbeam.DeployCliTest.VersionPlug,
            %{router_opts: router_opts, version_file: version_file}},
         port: 0,
         ip: {127, 0, 0, 1},
         startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)

    File.write!(
      Path.join(workdir, ".tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: session.cli_token,
        sessionKey: session.session_key
      })
    )

    host = fake_host!(outside, version_file)

    %{
      binary: binary,
      db: db,
      workdir: workdir,
      outside: outside,
      owner_main: owner_main,
      session: session,
      version_file: version_file,
      host: host
    }
  end

  test "a package deploy records the start, tells the owner, restarts, and records the result",
       ctx do
    deliver_notices(ctx)
    work = work_item!(ctx, "Deploy the release package")
    package = package!(ctx)

    approval =
      ruled_approval!(ctx, work, "approve", owner_ruling: true, block: change_block(package))

    {output, 0} = deploy(ctx, work.assignment, approval, package: package)

    readback = decode_last_json(output)
    [item] = readback["items"]
    assert item["result"] == "in-effect"
    assert item["sha256"] == package.sha256
    assert item["item"] == "v0.1.18/#{package.name}"

    # Who, what and hash, which host, whose approval: the start record.
    [[start_id, start_note, start_by, start_ts]] =
      rows(
        ctx,
        "SELECT id,note,bySession,ts FROM attests WHERE assignmentId=?1 AND note LIKE 'deploy-attempt %'",
        [work.assignment]
      )

    attempt = item["attemptId"]
    assert start_by == "deployer"

    assert start_note ==
             "deploy-attempt #{attempt} item=v0.1.18/#{package.name} sha256=#{package.sha256} " <>
               "host=#{@host} service=#{@service} path=- approval=#{approval} " <>
               "basisSha256=#{approval_basis(ctx, approval)} executor=deployer"

    # The result, pointing at the readback artifact that holds what the host reported.
    [[result_id, result_note, result_ts]] =
      rows(
        ctx,
        "SELECT id,note,ts FROM attests WHERE assignmentId=?1 AND note LIKE 'deploy-result %'",
        [work.assignment]
      )

    assert result_note =~
             ~r/^deploy-result #{attempt} result=in-effect occurredAtMs=\d+ readback=art_\S+$/

    [_, readback_id] = Regex.run(~r/readback=(\S+)$/, result_note)

    assert [[path, sha]] =
             rows(ctx, "SELECT originPath,contentSha256 FROM artifacts WHERE artifactId=?1", [
               readback_id
             ])

    assert sha == :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)
    assert JSON.decode!(File.read!(path)) == readback
    assert readback["version"]["sha"] == "#{@release_commit}0000000000000000000000000000000000"
    assert readback["versionBefore"]["sha"] == @before_sha
    assert start_ts <= item["itemChangedAtMs"]
    assert result_ts >= start_ts

    # The owner was told twice, on their own session, linked to the assignment.
    notices = owner_notices(ctx, attempt)

    assert [
             [_, start_prompt, _, _, _, start_fired],
             [_, result_prompt, _, _, result_created, _]
           ] = notices

    for [key, _, _, asg, _, _] <- notices do
      assert {key, asg} == {ctx.owner_main, work.assignment}
    end

    assert start_prompt =~ "has started; its start record is attest #{start_id}"
    assert result_prompt =~ "recorded result in-effect; result attest #{result_id}"

    # The start notice reached the owner before the restart; the result notice
    # follows the result.
    assert start_fired <= readback["restartAttemptedAtMs"]
    assert result_created >= result_ts

    delivered =
      rows(ctx, "SELECT content FROM messages WHERE sessionKey=?1", [ctx.owner_main])
      |> Enum.map(&hd/1)
      |> Enum.join("\n")

    assert delivered =~ start_prompt

    # The host changes, in order: stage and select the package, then one restart.
    root = Path.join(ctx.outside, "install-root")

    assert host_log(ctx) == [
             "select stage --root #{root} --package #{package.path} --checksums #{package.sums} --provenance #{package.provenance}",
             "select select --root #{root} --build sha256-#{package.sha256}",
             "systemctl restart #{@service}"
           ]
  end

  test "deploy --help states what the command checks and what it does not claim", ctx do
    {help, 0} = System.cmd(ctx.binary, ["deploy", "--help"])
    assert help =~ "checks that the approval and records exist and match"
    assert help =~ "does not\nprove or sign them"
    assert help =~ "does not stop someone who changes the host another way"
    refute help =~ ~r/prevents? unauthori[sz]ed/i
  end

  test "deploy refuses, changes nothing and records nothing unless the approval checks out",
       ctx do
    deliver_notices(ctx)
    work = work_item!(ctx, "Refused deploys")
    package = package!(ctx)
    good = change_block(package)
    owner = "user:carla"
    drop_in = drop_in!(ctx, work)

    approved_by = fn text ->
      "deploy-approval decision=approve approvedBy=#{owner} source=thread\n" <> text
    end

    cases = [
      {"an unknown decision request", "dr_00000000-0000-4000-8000-000000000000", [],
       "approval lookup failed"},
      {"another host", artifact_approval!(ctx, work, approved_by.(good)), [host: "other-host"],
       "approved host does not match --host"},
      {"another service", artifact_approval!(ctx, work, approved_by.(good)),
       [service: "other.service"], "approved service does not match --service"},
      {"a package the approval does not name",
       artifact_approval!(
         ctx,
         work,
         approved_by.(change_block(%{package | sha256: String.duplicate("c", 64)}))
       ), [], "package does not match an approved deploy-item line"},
      {"a package that differs from SHA256SUMS",
       artifact_approval!(ctx, work, approved_by.(good)),
       [package: %{package | sums: sums!(ctx, package.name, String.duplicate("d", 64))}],
       "does not match its SHA256SUMS entry"},
      {"an open decision request", ruled_approval!(ctx, work, nil, block: good), [],
       "the decision request is not ruled"},
      {"a reject ruling", ruled_approval!(ctx, work, "reject", owner_ruling: true, block: good),
       [], "the decision request was not ruled approve"},
      {"an approve ruled by a session, not the owner",
       ruled_approval!(ctx, work, "approve", owner_ruling: false, block: good), [],
       "was not ruled by the work item's owner"},
      {"restart=no",
       artifact_approval!(
         ctx,
         work,
         approved_by.(String.replace(good, "restart=yes", "restart=no"))
       ), [], "must say restart=yes"},
      {"no restart field",
       artifact_approval!(ctx, work, approved_by.(String.replace(good, " restart=yes", ""))), [],
       "deploy-change line must be"},
      {"a proposal with no deploy-approval line", artifact_approval!(ctx, work, good), [],
       "exactly one deploy-approval line"},
      {"a reject line",
       artifact_approval!(
         ctx,
         work,
         "deploy-approval decision=reject approvedBy=#{owner} source=thread\n" <> good
       ), [], "does not say approve"},
      {"a configuration item without reload=yes",
       artifact_approval!(ctx, work, approved_by.(good <> "\n" <> drop_in.line)),
       [package: nil, config: drop_in], "must say reload=yes"},
      {"a configuration item at another path",
       artifact_approval!(
         ctx,
         work,
         approved_by.(
           String.replace(good, "restart=yes", "restart=yes reload=yes") <>
             "\n" <> String.replace(drop_in.line, "limits.conf", "other.conf")
         )
       ), [package: nil, config: drop_in], "and path do not match an approved deploy-item line"}
    ]

    for {label, approval, overrides, message} <- cases do
      {output, status} =
        deploy(ctx, work.assignment, approval, Keyword.put_new(overrides, :package, package))

      assert status == 1, "#{label}: exited #{status}: #{output}"
      assert output =~ "deploy refused", "#{label}: #{output}"
      assert output =~ message, "#{label}: #{output}"
    end

    other = assign!(ctx, work, "cli-other")

    {output, 1} =
      deploy(ctx, other, artifact_approval!(ctx, work, approved_by.(good)), package: package)

    assert output =~ "deploy refused: assignment is not held by the caller"

    assert host_log(ctx) == []
    assert rows(ctx, "SELECT COUNT(*) FROM attests WHERE note LIKE 'deploy-%'", []) == [[0]]

    assert rows(ctx, "SELECT COUNT(*) FROM wakes WHERE prompt LIKE 'Deploy attempt %'", []) == [
             [0]
           ]
  end

  test "a drop-in deploy reloads once, restarts once and records the file in effect", ctx do
    deliver_notices(ctx)
    work = work_item!(ctx, "Deploy a service drop-in")
    drop_in = drop_in!(ctx, work)

    block =
      "deploy-change host=#{@host} service=#{@service} restart=yes reload=yes\n#{drop_in.line}"

    approval = ruled_approval!(ctx, work, "approve", owner_ruling: true, block: block)

    {output, 0} = deploy(ctx, work.assignment, approval, package: nil, config: drop_in)

    [item] = decode_last_json(output)["items"]
    assert item["result"] == "in-effect"
    assert item["path"] == drop_in.path
    assert File.read!(drop_in.path) == drop_in.bytes
    attempt = item["attemptId"]

    assert host_log(ctx) == ["systemctl daemon-reload", "systemctl restart #{@service}"]
    assert [[_, _, "fired" | _], [_, result_prompt | _]] = owner_notices(ctx, attempt)
    assert result_prompt =~ "recorded result in-effect"

    assert [[note]] =
             rows(ctx, "SELECT note FROM attests WHERE note LIKE 'deploy-attempt %'", [])

    assert note =~
             "item=#{drop_in.artifact} sha256=#{drop_in.sha256} host=#{@host} service=#{@service} path=#{drop_in.path} "
  end

  test "a restart refused for lack of privilege records not-in-effect", ctx do
    deliver_notices(ctx)
    File.write!(ctx.host.restart_exit, "1")
    work = work_item!(ctx, "Deploy without privilege")
    drop_in = drop_in!(ctx, work)

    block =
      "deploy-change host=#{@host} service=#{@service} restart=yes reload=yes\n#{drop_in.line}"

    approval = ruled_approval!(ctx, work, "approve", owner_ruling: true, block: block)

    {output, 0} = deploy(ctx, work.assignment, approval, package: nil, config: drop_in)

    assert [%{"result" => "not-in-effect"}] = decode_last_json(output)["items"]
    assert [[note]] = rows(ctx, "SELECT note FROM attests WHERE note LIKE 'deploy-result %'", [])
    assert note =~ "result=not-in-effect"
  end

  test "a configuration file that cannot be written records unchanged", ctx do
    deliver_notices(ctx)
    work = work_item!(ctx, "Deploy a drop-in before its directory exists")
    # The file was recorded on another work item, and its drop-in directory does
    # not exist yet, so the write fails and the host is left as it was.
    elsewhere = work_item!(ctx, "Where the drop-in was recorded")

    drop_in =
      drop_in!(ctx, elsewhere,
        dir: Path.join([ctx.outside, "systemd-new", "#{@service}.d"]),
        create_dir: false
      )

    block =
      "deploy-change host=#{@host} service=#{@service} restart=yes reload=yes\n#{drop_in.line}"

    approval = ruled_approval!(ctx, work, "approve", owner_ruling: true, block: block)

    {output, 0} = deploy(ctx, work.assignment, approval, package: nil, config: drop_in)

    assert output =~ "configuration write #{drop_in.path}"
    assert [%{"result" => "unchanged"}] = decode_last_json(output)["items"]
    refute File.exists?(drop_in.path)

    assert [[note]] = rows(ctx, "SELECT note FROM attests WHERE note LIKE 'deploy-result %'", [])
    assert note =~ ~r/result=unchanged occurredAtMs=\d+ /
  end

  test "a start notice that is not delivered leaves the service unrestarted", ctx do
    # No wake scheduler runs, so the owner's start notice stays pending.
    work = work_item!(ctx, "Deploy while notices are not delivered")
    package = package!(ctx)

    approval =
      ruled_approval!(ctx, work, "approve", owner_ruling: true, block: change_block(package))

    {output, 0} = deploy(ctx, work.assignment, approval, package: package, wait: "2s")

    assert output =~ "the restart is still owed"

    assert [%{"attemptId" => attempt, "result" => "not-in-effect"}] =
             decode_last_json(output)["items"]

    refute Enum.any?(host_log(ctx), &String.starts_with?(&1, "systemctl restart"))

    assert [[_, _, "pending" | _], [_, result_prompt, _ | _]] =
             rows(
               ctx,
               "SELECT sessionKey,prompt,state FROM wakes WHERE prompt LIKE ?1 ORDER BY createdAt",
               ["Deploy attempt #{attempt}%"]
             )

    assert result_prompt =~ "recorded result not-in-effect"
  end

  test "readback records the result of an attempt whose run could not tell, once", ctx do
    deliver_notices(ctx)
    # The restarted gateway answers without a build stamp, so the run cannot tell.
    File.write!(ctx.host.after_version, JSON.encode!(%{"version" => "0.1.18"}))
    work = work_item!(ctx, "Deploy then recover the result")
    package = package!(ctx)

    approval =
      ruled_approval!(ctx, work, "approve", owner_ruling: true, block: change_block(package))

    {output, 0} = deploy(ctx, work.assignment, approval, package: package)
    [%{"attemptId" => attempt, "result" => "unknown"}] = decode_last_json(output)["items"]

    [[unknown]] = rows(ctx, "SELECT note FROM attests WHERE note LIKE 'deploy-result %'", [])
    assert unknown =~ "result=unknown occurredAtMs=unknown"

    # A recovery principal files the result on its own open assignment.
    recovery = assign!(ctx, work, "deployer")

    File.write!(
      ctx.version_file,
      JSON.encode!(%{
        "version" => "0.1.18",
        "sha" => "#{@release_commit}0000000000000000000000000000000000"
      })
    )

    calls_before = host_log(ctx)

    {readback, 0} =
      System.cmd(
        ctx.binary,
        ["deploy", "--readback", attempt, "--work-item", work.id, "--assignment", recovery],
        cd: ctx.workdir,
        env: ctx.host.env,
        stderr_to_stdout: true
      )

    assert [%{"result" => "in-effect"}] = decode_last_json(readback)["items"]

    assert [[note]] =
             rows(
               ctx,
               "SELECT note FROM attests WHERE assignmentId=?1 AND note LIKE 'deploy-result %'",
               [
                 recovery
               ]
             )

    assert note =~ ~r/^deploy-result #{attempt} result=in-effect /
    # Readback reads the host; it changes nothing on it.
    assert host_log(ctx) == calls_before

    assert [_start, _unknown, [owner_main, recovered, _, ^recovery | _]] =
             owner_notices(ctx, attempt)

    assert owner_main == ctx.owner_main
    assert recovered =~ "recorded result in-effect"

    {refusal, 1} =
      System.cmd(
        ctx.binary,
        ["deploy", "--readback", attempt, "--work-item", work.id, "--assignment", recovery],
        cd: ctx.workdir,
        env: ctx.host.env,
        stderr_to_stdout: true
      )

    assert refusal =~ "deploy readback refused: attempt already has a determinate result"
  end

  # Fixtures

  # The gateway's own notice delivery: owner wakes go through the notice
  # batcher into the owner's session.
  defp deliver_notices(ctx) do
    start_supervised!({Tightbeam.ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    start_supervised!(
      {Wakes,
       db: ctx.db,
       delivery_opts: [conn_registry: Tightbeam.ConnRegistry, lane_manager: Tightbeam.LaneManager],
       deliver: fn _wake -> flunk("owner notices use the gateway's delivery path") end,
       tick_ms: 60_000,
       name: Tightbeam.WakeScheduler}
    )
  end

  # The owner's notices for an attempt, oldest first, once the first (the start
  # notice) is delivered. Later notices queue behind the owner's open turn, as
  # the notice batcher does for any session that is not idle.
  defp owner_notices(ctx, attempt) do
    sql =
      "SELECT sessionKey,prompt,state,assignmentId,createdAt,firedAt FROM wakes WHERE prompt LIKE ?1 ORDER BY createdAt"

    deadline = System.monotonic_time(:millisecond) + 10_000

    Stream.repeatedly(fn -> rows(ctx, sql, ["Deploy attempt #{attempt}%"]) end)
    |> Enum.find(fn notices ->
      match?([[_, _, "fired" | _] | _], notices) or
        System.monotonic_time(:millisecond) > deadline or (Process.sleep(100) && false)
    end)
  end

  # Stand-ins for the host's tools, on PATH ahead of the system's own. `systemctl
  # show` reports the service from a state directory; `systemctl restart` makes
  # the gateway's /version report the build in `after_version` and starts a new
  # main process. The release package carries a `tightbeam-select` that stages a
  # copy of itself into the install root.
  defp fake_host!(outside, version_file) do
    bin = Path.join(outside, "host-bin")
    state = Path.join(outside, "host-state")
    File.mkdir_p!(bin)
    File.mkdir_p!(state)
    log = Path.join(outside, "host-calls.log")
    File.write!(log, "")
    after_version = Path.join(state, "after-version.json")

    File.write!(
      version_file,
      JSON.encode!(%{"version" => "0.1.17", "sha" => @before_sha})
    )

    File.write!(
      after_version,
      JSON.encode!(%{
        "version" => "0.1.18",
        "sha" => "#{@release_commit}0000000000000000000000000000000000"
      })
    )

    File.write!(Path.join(state, "need-reload"), "no")
    File.write!(Path.join(state, "started"), "1")
    restart_exit = Path.join(state, "restart-exit")
    File.write!(restart_exit, "0")

    File.write!(Path.join(bin, "systemctl"), """
    #!/bin/sh
    state=#{state}
    case "$1" in
      show)
        printf 'NeedDaemonReload=%s\\n' "$(cat "$state/need-reload")"
        printf 'FragmentPath=/usr/lib/systemd/system/#{@service}\\n'
        printf 'DropInPaths=%s\\n' "$(cat "$state/drop-ins" 2>/dev/null)"
        printf 'ActiveState=active\\n'
        printf 'ExecMainStartTimestampMonotonic=%s\\n' "$(cat "$state/started")"
        exit 0 ;;
    esac
    printf 'systemctl %s\\n' "$*" >> #{log}
    case "$1" in
      daemon-reload)
        printf 'no' > "$state/need-reload"
        exit 0 ;;
      restart)
        code=$(cat #{restart_exit})
        [ "$code" = 0 ] || exit "$code"
        cp #{after_version} #{version_file}
        printf '99999999999999999' > "$state/started"
        exit 0 ;;
    esac
    exit 0
    """)

    File.chmod!(Path.join(bin, "systemctl"), 0o755)

    path = System.get_env("PATH")

    %{
      log: log,
      state: state,
      after_version: after_version,
      restart_exit: restart_exit,
      root: Path.join(outside, "install-root"),
      env: [{"PATH", "#{bin}:#{path}"}]
    }
  end

  defp host_log(ctx) do
    ctx.host.log |> File.read!() |> String.split("\n", trim: true)
  end

  defp package!(ctx) do
    dir = Path.join(ctx.outside, "release-#{System.unique_integer([:positive])}")
    tree = Path.join(dir, "tree")
    selector_dir = Path.join(tree, "tightbeam/bin")
    File.mkdir_p!(selector_dir)
    selector = Path.join(selector_dir, "tightbeam-select")

    File.write!(selector, """
    #!/bin/sh
    printf 'select %s\\n' "$*" >> #{ctx.host.log}
    if [ "$1" = stage ]; then
      root=$3
      build="$root/builds/sha256-$(shasum -a 256 "$5" 2>/dev/null | cut -d' ' -f1)"
      [ -n "${build##*sha256-}" ] || build="$root/builds/sha256-$(sha256sum "$5" | cut -d' ' -f1)"
      mkdir -p "$build/tightbeam/bin"
      cp "$0" "$build/tightbeam/bin/tightbeam-select"
    fi
    exit 0
    """)

    File.chmod!(selector, 0o755)
    name = "tightbeam-0.1.18-linux-x86_64-#{@release_commit}.tgz"
    path = Path.join(dir, name)
    {_, 0} = System.cmd("tar", ["-czf", path, "-C", tree, "tightbeam"])
    sha = :crypto.hash(:sha256, File.read!(path)) |> Base.encode16(case: :lower)
    provenance = Path.join(dir, "release-provenance.json")
    File.write!(provenance, JSON.encode!(%{"commit" => @release_sha}))

    %{
      name: name,
      path: path,
      sha256: sha,
      sums: sums!(ctx, name, sha),
      provenance: provenance
    }
  end

  defp sums!(ctx, name, sha) do
    path = Path.join(ctx.outside, "SHA256SUMS-#{System.unique_integer([:positive])}")
    File.write!(path, "#{sha}  #{name}\n")
    path
  end

  defp change_block(package) do
    "deploy-change host=#{@host} service=#{@service} restart=yes\n" <>
      "deploy-item package sha256=#{package.sha256}"
  end

  defp drop_in!(ctx, work, opts \\ []) do
    bytes = "[Service]\nLimitNOFILE=65536\n"
    source = Path.join(ctx.outside, "limits-#{System.unique_integer([:positive])}.conf")
    File.write!(source, bytes)
    artifact = record_artifact!(ctx, work, source, "Service drop-in")
    dir = Keyword.get(opts, :dir, Path.join([ctx.outside, "systemd", "#{@service}.d"]))
    path = Path.join(dir, "limits.conf")
    if Keyword.get(opts, :create_dir, true), do: File.mkdir_p!(dir)
    File.write!(Path.join(ctx.host.state, "drop-ins"), path)
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    %{
      artifact: artifact,
      path: path,
      bytes: bytes,
      sha256: sha,
      line: "deploy-item config sha256=#{sha} path=#{path}"
    }
  end

  defp work_item!(ctx, title) do
    {json, 0} = cli(ctx, ["work-item-create", "--title", title])
    id = JSON.decode!(json)["id"]
    %{id: id, assignment: assign!(ctx, %{id: id}, "deployer")}
  end

  defp assign!(ctx, work, holder) do
    if holder != "deployer" and Org.get(ctx.db, holder) == nil do
      Org.create(ctx.db, %{
        session_key: holder,
        display_name: holder,
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })
    end

    {json, 0} =
      cli(ctx, ["assign", "--subject", "Deploy", "--session", holder, "--work-item", work.id])

    JSON.decode!(json)["id"]
  end

  defp record_artifact!(ctx, work, path, title) do
    {json, 0} =
      cli(ctx, [
        "artifact-record",
        "--kind",
        "doc",
        "--title",
        title,
        "--path",
        path,
        "--work-item",
        work.id
      ])

    response = JSON.decode!(json)
    response["artifactId"] || get_in(response, ["artifact", "artifactId"])
  end

  defp artifact_approval!(ctx, work, text) do
    path = Path.join(ctx.outside, "approval-#{System.unique_integer([:positive])}.txt")
    File.write!(path, text <> "\n")
    record_artifact!(ctx, work, path, "Deploy approval")
  end

  # Files the approval question as the deployer does, then rules it: as the owner
  # (`owner_ruling: true`), as the deployer's session, or not at all (nil decision).
  defp ruled_approval!(ctx, work, decision, opts) do
    {json, 0} =
      cli(ctx, [
        "operator-ask",
        "--question",
        "Approve installing the release on #{@host} and restarting its service? " <>
          "(ask #{System.unique_integer([:positive])})",
        "--note",
        Keyword.fetch!(opts, :block),
        "--options",
        "approve,reject",
        "--assignment",
        work.assignment
      ])

    id = JSON.decode!(json)["id"] || JSON.decode!(json)["requestId"]

    cond do
      decision == nil ->
        :ok

      Keyword.fetch!(opts, :owner_ruling) ->
        _ =
          Escalation.operator_rule(ctx.db, %{
            origin: "user:carla",
            principal: {:user, "carla"},
            transport_session_key: ctx.session.session_key,
            params: %{request: id, decision: decision}
          })

      true ->
        {_, 0} =
          cli(ctx, [
            "operator-rule",
            id,
            "--decision",
            decision,
            "--rationale",
            "Carla said approve in the hallway"
          ])
    end

    id
  end

  defp approval_basis(ctx, id) do
    {json, 0} = cli(ctx, ["decision-request", "--request", id])
    request = JSON.decode!(json)["decisionRequest"]
    text = request["question"] <> "\n" <> request["context"]["note"]
    :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
  end

  defp deploy(ctx, assignment, approval, opts) do
    package = Keyword.get(opts, :package)
    config = Keyword.get(opts, :config)

    args =
      [
        "deploy",
        "--host",
        Keyword.get(opts, :host, @host),
        "--service",
        Keyword.get(opts, :service, @service),
        "--assignment",
        assignment,
        "--approval",
        approval,
        "--notice-wait",
        Keyword.get(opts, :wait, "10s")
      ] ++
        if(package,
          do: [
            "--release-tag",
            "v0.1.18",
            "--package",
            package.path,
            "--sums",
            package.sums,
            "--provenance",
            package.provenance,
            "--root",
            ctx.host.root
          ],
          else: []
        ) ++
        if(config, do: ["--config", "#{config.artifact}:#{config.path}"], else: [])

    System.cmd(ctx.binary, args, cd: ctx.workdir, env: ctx.host.env, stderr_to_stdout: true)
  end

  defp cli(ctx, args) do
    System.cmd(ctx.binary, args, cd: ctx.workdir, stderr_to_stdout: true)
  end

  defp rows(ctx, sql, params) do
    {:ok, rows} = DB.query(ctx.db, sql, params)
    rows
  end

  defp decode_last_json(output) do
    start = :binary.match(output, "{\n") |> elem(0)
    output |> binary_part(start, byte_size(output) - start) |> JSON.decode!()
  end
end
