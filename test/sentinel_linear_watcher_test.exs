defmodule Tightbeam.SentinelLinearWatcherTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, Identity, Model, Org, Schema}

  @bundles Path.expand("../priv/kungfu", __DIR__)
  @fixture Path.expand("sentinel_linear_watcher_test.py", __DIR__)
  @cli Path.expand("../cli/target/release/tightbeam", __DIR__)

  # Each watcher start can spend about 35 seconds binding its listener on hosted
  # macOS runners, and the Python fixture starts it up to three times. Its own
  # waits report a listener that never starts; this only has to outlast them.
  @moduletag timeout: 600_000

  setup do
    root =
      Path.join(System.tmp_dir!(), "tb-linear-watcher-#{System.unique_integer([:positive])}")

    base = Path.join(root, "runtime")
    previous = Application.get_env(:tightbeam, :kungfu_bundle_root_dir)
    Application.put_env(:tightbeam, :kungfu_bundle_root_dir, @bundles)

    db = start_supervised!({DB, path: ":memory:", name: :sentinel_linear_watcher_test})
    :ok = Schema.ensure_all(db)
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',1,1)")
    Identity.init!(base)

    Org.create(db, %{
      session_key: "answerer",
      display_name: "answerer",
      owner_user_id: "owner",
      origin: "user:owner",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:tightbeam, :kungfu_bundle_root_dir),
        else: Application.put_env(:tightbeam, :kungfu_bundle_root_dir, previous)

      Tightbeam.Rules.load!(Path.join(root, "empty"), [])
      File.rm_rf!(root)
    end)

    %{root: root, base: base, db: db}
  end

  test "learn, enable, discover and deliver signed webhooks through the actual CLI", ctx do
    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.base,
        wake_scheduler: :missing_linear_scheduler
      })

    Tightbeam.Rules.load!(ctx.base, Map.keys(handlers))

    router =
      Tightbeam.Wire.Router.init(
        db: ctx.db,
        base_dir: ctx.base,
        handlers: handlers,
        cli_token: "route-fixture-token",
        session_status: fn _ -> nil end
      )

    server =
      start_supervised!(
        {Bandit,
         plug: {Tightbeam.Wire.Router, router}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    {:ok, [[token]]} =
      DB.query(ctx.db, "SELECT cliToken FROM sessions WHERE sessionKey='answerer'")

    File.write!(
      Path.join(ctx.root, ".tightbeam-session"),
      JSON.encode!(%{url: "http://127.0.0.1:#{port}", token: token, sessionKey: "answerer"})
    )

    env = [
      {"TIGHTBEAM_URL", nil},
      {"TIGHTBEAM_TOKEN", nil},
      {"TIGHTBEAM_BASE_DIR", ctx.base},
      {"TIGHTBEAM_AS_PROCESS", nil}
    ]

    cli = fn args ->
      {output, status} = System.cmd(@cli, args, cd: ctx.root, env: env)
      assert status == 0, output
      JSON.decode!(output)
    end

    cli.(["learn", "sentinels"])
    events = cli.(["sentinel", "events"])
    assert JSON.encode!(events) =~ "sentinels/linear/comment.profile_link"

    {missing, status} =
      System.cmd(@cli, ["sentinel", "enable", "sentinels/linear"],
        cd: ctx.root,
        env: env,
        stderr_to_stdout: true
      )

    assert status != 0
    assert missing =~ "LINEAR_WEBHOOK_PORT"
    cli.(["host-env-set", "--sentinel", "sentinels/linear", "LINEAR_WEBHOOK_PORT=12345"])

    cli.([
      "host-env-set",
      "--sentinel",
      "sentinels/linear",
      "LINEAR_WEBHOOK_SECRET=fixture-secret"
    ])

    cli.(["sentinel", "enable", "sentinels/linear"])
    cli.(["sentinel", "list"])

    cli.([
      "sentinel",
      "subscribe",
      "--event",
      "sentinels/linear/issue.created",
      "--where",
      "team=ENG"
    ])

    cli.([
      "sentinel",
      "subscribe",
      "--event",
      "sentinels/linear/issue.state_changed",
      "--mode",
      "once",
      "--where",
      "state=Done",
      "--where",
      "state=Canceled"
    ])

    {:ok, [[0]]} =
      DB.query(
        ctx.db,
        "SELECT count(*) FROM condition_facts WHERE kind LIKE 'sentinels/linear/%'"
      )

    cli.([
      "sentinel",
      "subscribe",
      "--event",
      "sentinels/linear/comment.profile_link",
      "--where",
      "profile_url=https://linear.app/acme/profiles/Alex"
    ])

    bin = Path.join(ctx.root, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(@cli, Path.join(bin, "tightbeam"))

    producer_env =
      env ++
        [
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{port}"},
          {"TIGHTBEAM_TOKEN", "route-fixture-token"},
          {"TIGHTBEAM_AS_PROCESS", "sentinel:sentinels/linear"},
          {"PATH", bin <> ":" <> System.get_env("PATH")}
        ]

    {output, status} =
      System.cmd("python3", [@fixture, "--live-cli"],
        cd: ctx.root,
        env: producer_env,
        stderr_to_stdout: true
      )

    assert status == 0, output

    {:ok, facts} =
      DB.query(
        ctx.db,
        "SELECT kind,payload FROM condition_facts WHERE kind LIKE 'sentinels/linear/%'"
      )

    assert length(facts) == 5

    assert Enum.any?(facts, fn [kind, payload] ->
             kind == "sentinels/linear/issue.state_changed" and
               JSON.decode!(payload)["state"] == "Done"
           end)

    {:ok, wakes} = DB.query(ctx.db, "SELECT prompt FROM wakes WHERE sessionKey='answerer'")
    assert length(wakes) == 5
    demand = cli.(["sentinel", "demand"])
    refute JSON.encode!(demand) =~ "issue.state_changed"
  end

  test "synthetic routing and recovery matrix" do
    {output, status} = System.cmd("python3", [@fixture], stderr_to_stdout: true)
    assert status == 0, output
  end
end
