defmodule Tightbeam.EnzoWitnessWatchersTest do
  # The shipped GitHub and build watchers, the real CLI, HTTP router, launch
  # binding and evidence index run unchanged. Only GitHub's API answers and the
  # staging route's version endpoint are fixtures.
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, Identity, Model, Org, Placement, Schema}
  alias Tightbeam.{SentinelEvidence, SentinelLaunches}

  @head String.duplicate("a", 40)
  @merge String.duplicate("b", 40)
  @older String.duplicate("c", 40)

  setup do
    index = String.to_integer(System.get_env("GIT_CONFIG_COUNT", "0"))

    System.put_env(%{
      "GIT_CONFIG_COUNT" => Integer.to_string(index + 1),
      "GIT_CONFIG_KEY_#{index}" => "maintenance.auto",
      "GIT_CONFIG_VALUE_#{index}" => "false"
    })

    root = Path.join(System.tmp_dir!(), "tb-enzo-witness-#{System.unique_integer([:positive])}")
    bundles = Path.join(root, "kungfu")
    base = Path.join(root, "runtime")
    File.mkdir_p!(bundles)

    previous = Application.get_env(:tightbeam, :kungfu_bundle_root_dir)
    Application.put_env(:tightbeam, :kungfu_bundle_root_dir, bundles)

    db = start_supervised!({DB, path: ":memory:", name: :enzo_witness_watchers_test})
    :ok = Schema.ensure_all(db)
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',0,1)")
    Identity.init!(base)

    %{session_key: "watcher-owner"} =
      Org.create(db, %{
        session_key: "watcher-owner",
        display_name: "watcher-owner",
        owner_user_id: "owner",
        origin: "user:owner",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    enzo = Path.expand("../priv/kungfu/uncle-enzo", __DIR__)
    destination = Path.join(bundles, "uncle-enzo")
    File.mkdir_p!(destination)

    File.write!(
      Path.join(destination, "manifest.toml"),
      enzo
      |> Path.join("manifest.toml")
      |> File.read!()
      |> String.replace("uncle-enzo.exec", "default")
    )

    File.cp_r!(Path.join(enzo, "sentinels"), Path.join(destination, "sentinels"))
    {:ok, candidate} = Identity.learn!(base, "uncle-enzo", "test")
    {:ok, _revision} = Identity.publish_live!(base, candidate)

    scheduler = :"enzo_witness_scheduler_#{System.unique_integer([:positive])}"
    handlers = Gateway.handlers(%{db: db, base_dir: base, wake_scheduler: scheduler})
    Tightbeam.Rules.load!(base, Map.keys(handlers))

    router =
      Tightbeam.Wire.Router.init(
        db: db,
        base_dir: base,
        handlers: handlers,
        cli_token: "witness-fixture-token",
        session_status: fn _ -> nil end
      )

    server =
      start_supervised!(
        {Bandit,
         plug: {Tightbeam.Wire.Router, router}, port: 0, ip: {127, 0, 0, 1}, startup_log: false},
        id: :witness_router
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    binary = Path.expand("../cli/target/release/tightbeam", __DIR__)

    {:ok, [[token]]} =
      DB.query(db, "SELECT cliToken FROM sessions WHERE sessionKey='watcher-owner'")

    File.write!(
      Path.join(root, ".tightbeam-session"),
      JSON.encode!(%{url: "http://127.0.0.1:#{port}", token: token, sessionKey: "watcher-owner"})
    )

    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(binary, Path.join(bin, "tightbeam"))
    github = Path.join(root, "github.json")

    # Answers `gh api <path>` from a JSON map of path to response.
    File.write!(Path.join(bin, "gh"), """
    #!/usr/bin/env python3
    import json, os, sys
    path = sys.argv[2].split("?")[0]
    answers = json.load(open(os.environ["GITHUB_FIXTURE"]))
    if path not in answers:
        sys.stderr.write("no fixture for " + path)
        sys.exit(1)
    print(json.dumps(answers[path]))
    """)

    File.chmod!(Path.join(bin, "gh"), 0o755)

    env = [
      {"TIGHTBEAM_URL", nil},
      {"TIGHTBEAM_TOKEN", nil},
      {"TIGHTBEAM_BASE_DIR", base},
      {"TIGHTBEAM_AS_PROCESS", nil},
      {"TIGHTBEAM_SENTINEL_LAUNCH", nil}
    ]

    on_exit(fn ->
      if previous,
        do: Application.put_env(:tightbeam, :kungfu_bundle_root_dir, previous),
        else: Application.delete_env(:tightbeam, :kungfu_bundle_root_dir)

      File.rm_rf!(root)
    end)

    cli = fn args ->
      {output, status} = System.cmd(binary, args, cd: root, env: env)
      assert status == 0, output
      JSON.decode!(output)
    end

    %{
      db: db,
      root: root,
      enzo: destination,
      github: github,
      cli: cli,
      watcher_env:
        env ++
          [
            {"TIGHTBEAM_URL", "http://127.0.0.1:#{port}"},
            {"TIGHTBEAM_TOKEN", "witness-fixture-token"},
            {"PATH", bin <> ":" <> System.get_env("PATH")},
            {"GH_CONFIG_DIR", root},
            {"GITHUB_FIXTURE", github}
          ]
    }
  end

  test "github-watch reports a pull request head, its merge commit and each check attempt",
       ctx do
    pull = %{"repo" => "github.com/example/widget", "pull" => 7}

    check = %{
      "repo" => "github.com/example/widget",
      "commit" => @head,
      "app" => "github-actions",
      "job" => "linux"
    }

    head = %{event: "uncle-enzo/github-watch/pr.head", scope: SentinelEvidence.selection(pull)}
    merge = %{event: "uncle-enzo/github-watch/pr.merge", scope: head.scope}

    checks = %{
      event: "uncle-enzo/github-watch/check.attempt",
      scope: SentinelEvidence.selection(check)
    }

    for selection <- [head, merge, checks], do: subscribe!(ctx, selection)

    github!(ctx, %{
      "repos/example/widget/pulls/7" => %{
        "head" => %{"sha" => @head},
        "base" => %{"ref" => "main"},
        "state" => "open",
        "merged_at" => nil
      },
      "repos/example/widget/commits/#{@head}/check-runs" => %{
        "check_runs" => [
          run(11, "completed", "success"),
          # The same app and job on the same commit in a separate suite, and a
          # run whose suite GitHub does not name.
          run(13, "completed", "failure", 2),
          run(14, "in_progress", nil, nil),
          run(12, "queued", nil) |> Map.put("name", "macos")
        ]
      }
    })

    watch!(ctx, "github-watch", launch!(ctx, "uncle-enzo/github-watch"))

    assert {:ok, %{result: %{"head" => @head, "state" => "open", "base" => "refs/heads/main"}}, _} =
             SentinelEvidence.current(ctx.db, head)

    # The run list does not prove which attempt a run is; each run keeps its
    # own identity and its suite, so a run in another suite is not its rerun.
    assert %{
             result: %{"attempt" => nil, "suite" => 1, "conclusion" => "success"},
             order: %{value: 35}
           } = SentinelEvidence.occurrence(ctx.db, checks, "11/completed")

    assert %{result: %{"attempt" => nil, "suite" => 2, "conclusion" => "failure"}} =
             SentinelEvidence.occurrence(ctx.db, checks, "13/completed")

    assert %{result: %{"suite" => nil, "status" => "in_progress"}} =
             SentinelEvidence.occurrence(ctx.db, checks, "14/in_progress")

    assert length(SentinelEvidence.observations(ctx.db, checks)) == 3
    assert SentinelEvidence.observations(ctx.db, merge) == []

    # A head that cannot be read is reported as such, in order; the previous
    # head stays only as the last answer.
    github!(ctx, %{})
    assert {_output, status} = watch(ctx, "github-watch", launch!(ctx, "uncle-enzo/github-watch"))
    refute status == 0

    assert {:unknown, "read-unavailable", %{result: %{"head" => @head}}} =
             SentinelEvidence.current(ctx.db, head)

    merged = %{
      "repos/example/widget/pulls/7" => %{
        "head" => %{"sha" => @head},
        "base" => %{"ref" => "main"},
        "state" => "closed",
        "merged_at" => "2026-12-31T10:00:00Z",
        "merge_commit_sha" => @merge
      },
      "repos/example/widget/issues/7/timeline" => [
        %{
          "event" => "merged",
          "id" => 99,
          "commit_id" => @merge,
          "created_at" => "2026-12-31T10:00:00Z"
        }
      ],
      "repos/example/widget/commits/#{@head}/check-runs" => %{"check_runs" => []}
    }

    github!(ctx, merged)
    watch!(ctx, "github-watch", launch!(ctx, "uncle-enzo/github-watch"))

    assert {:ok, %{result: %{"state" => "merged"}}, _} = SentinelEvidence.current(ctx.db, head)

    assert %{result: %{"mergeCommit" => @merge, "observedHead" => @head}} =
             first_merge = SentinelEvidence.occurrence(ctx.db, merge, "99")

    first_check = SentinelEvidence.occurrence(ctx.db, checks, "11/completed")

    # A restarted watcher rereads the same merge and run 11, now listed beside
    # an earlier run 10: each stays the fact first reported, with the time it
    # was first read, and run 10 is recorded under its own identity.
    github!(ctx, %{
      merged
      | "repos/example/widget/commits/#{@head}/check-runs" => %{
          "check_runs" => [run(11, "completed", "success"), run(10, "completed", "failure")]
        }
    })

    watch!(ctx, "github-watch", launch!(ctx, "uncle-enzo/github-watch"))

    assert Map.take(SentinelEvidence.occurrence(ctx.db, merge, "99"), [:fact_id, :observed_at]) ==
             Map.take(first_merge, [:fact_id, :observed_at])

    assert Map.take(SentinelEvidence.occurrence(ctx.db, checks, "11/completed"), [
             :fact_id,
             :observed_at
           ]) == Map.take(first_check, [:fact_id, :observed_at])

    assert length(SentinelEvidence.observations(ctx.db, merge)) == 1
    assert length(SentinelEvidence.observations(ctx.db, checks)) == 4

    assert %{result: %{"suite" => 2}} =
             SentinelEvidence.occurrence(ctx.db, checks, "13/completed")

    assert %{result: %{"attempt" => nil, "conclusion" => "failure"}, order: %{value: 32}} =
             SentinelEvidence.occurrence(ctx.db, checks, "10/completed")
  end

  test "build-watch reports a rollback and an unreadable route as distinct readings", ctx do
    {:ok, version} = Agent.start_link(fn -> {200, build("v2", @head)} end)
    on_exit(fn -> if Process.alive?(version), do: Agent.stop(version) end)

    endpoint =
      start_supervised!(
        {Bandit,
         plug: {__MODULE__.VersionEndpoint, version},
         port: 0,
         ip: {127, 0, 0, 1},
         startup_log: false},
        id: :witness_version
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(endpoint)
    targets = JSON.encode!(%{"staging" => "http://127.0.0.1:#{port}/version"})
    route = %{event: "uncle-enzo/build-watch/route.build", scope: ~s({"route":"staging"})}
    assert route.scope == SentinelEvidence.selection(%{"route" => "staging"})
    subscribe!(ctx, route)

    watch!(ctx, "build-watch", launch!(ctx, "uncle-enzo/build-watch"), targets)

    assert {:ok, %{result: %{"state" => "serving", "build" => %{"tag" => "v2"}}}, _} =
             SentinelEvidence.current(ctx.db, route)

    Agent.update(version, fn _ -> {200, build("v1", @older)} end)
    watch!(ctx, "build-watch", launch!(ctx, "uncle-enzo/build-watch"), targets)

    assert {:ok, %{result: %{"build" => %{"tag" => "v1", "sourceCommit" => @older}}}, _} =
             SentinelEvidence.current(ctx.db, route)

    Agent.update(version, fn _ -> {503, %{}} end)
    watch!(ctx, "build-watch", launch!(ctx, "uncle-enzo/build-watch"), targets)

    assert {:unknown, "route-unavailable", %{result: %{"build" => %{"tag" => "v1"}}}} =
             SentinelEvidence.current(ctx.db, route)

    # Without the launch credential the same watcher's reading is no evidence.
    Agent.update(version, fn _ -> {200, build("v2", @head)} end)
    watch!(ctx, "build-watch", nil, targets)

    assert {:unknown, "route-unavailable", _} = SentinelEvidence.current(ctx.db, route)
  end

  defp run(id, status, conclusion, suite \\ 1) do
    %{
      "id" => id,
      "check_suite" => if(suite, do: %{"id" => suite}),
      "name" => "linux",
      "head_sha" => @head,
      "status" => status,
      "conclusion" => conclusion,
      "app" => %{"slug" => "github-actions"},
      "started_at" => "2026-12-31T09:00:00Z",
      "completed_at" => if(status == "completed", do: "2026-12-31T09:05:00Z")
    }
  end

  defp build(tag, commit), do: %{"product" => "widget", "tag" => tag, "sourceCommit" => commit}

  defp github!(ctx, answers), do: File.write!(ctx.github, JSON.encode!(answers))

  defp subscribe!(ctx, %{event: event, scope: scope}) do
    ctx.cli.(["sentinel", "subscribe", "--event", event, "--where", "scope=" <> scope])
  end

  defp launch!(ctx, sentinel) do
    {_launch, credential} =
      SentinelLaunches.open(ctx.db, %{
        host: Placement.local_host_name(),
        sentinel: sentinel,
        revision: nil,
        command_sha256: String.duplicate("0", 64),
        started_at: System.system_time(:millisecond)
      })

    credential
  end

  defp watch!(ctx, watcher, credential, targets \\ nil) do
    {output, status} = watch(ctx, watcher, credential, targets)
    assert status == 0, output
  end

  defp watch(ctx, watcher, credential, targets \\ nil) do
    env =
      ctx.watcher_env ++
        [
          {"TIGHTBEAM_AS_PROCESS", "sentinel:uncle-enzo/" <> watcher},
          {"TIGHTBEAM_SENTINEL_LAUNCH", credential}
        ] ++ if(targets, do: [{"BUILD_WATCH_TARGETS", targets}], else: [])

    System.cmd("python3", [Path.join([ctx.enzo, "sentinels", watcher]), "--once"],
      cd: ctx.root,
      env: env,
      stderr_to_stdout: true
    )
  end

  defmodule VersionEndpoint do
    def init(agent), do: agent

    def call(conn, agent) do
      {status, body} = Agent.get(agent, & &1)
      Plug.Conn.send_resp(conn, status, JSON.encode!(body))
    end
  end
end
