defmodule Tightbeam.DiscordDailyReportTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Gateway, Identity, Model, Org, Schema}
  @bundles Path.expand("../priv/kungfu", __DIR__)
  @cli System.get_env("DISCORD_REPORTER_TEST_CLI") ||
         Path.expand("../cli/target/release/tightbeam", __DIR__)
  @reporter System.get_env("DISCORD_REPORTER_TEST_PATH") ||
              Path.expand("../priv/tools/discord_daily_report.py", __DIR__)
  @stand_in Path.expand("support/fixtures/discord_daily/harklight-agent", __DIR__)
  @runner """
  import importlib.util, sys
  from datetime import datetime
  path, now, *args = sys.argv[1:]
  spec = importlib.util.spec_from_file_location('reporter', path)
  reporter = importlib.util.module_from_spec(spec)
  spec.loader.exec_module(reporter)
  native_run = reporter.subprocess.run
  def traced_run(*a, **kw):
      result = native_run(*a, **kw)
      if not result.stdout.strip():
          print(result.stderr, file=sys.stderr)
      return result
  reporter.subprocess.run = traced_run
  sys.exit(reporter.main(args, now=datetime.fromisoformat(now)))
  """
  setup do
    root =
      Path.join(System.tmp_dir!(), "tb-discord-report-#{System.unique_integer([:positive])}")

    base = Path.join(root, "runtime")
    previous = Application.get_env(:tightbeam, :kungfu_bundle_root_dir)
    Application.put_env(:tightbeam, :kungfu_bundle_root_dir, @bundles)

    db = start_supervised!({DB, path: ":memory:", name: :sentinel_daily_report_test})
    :ok = Schema.ensure_all(db)
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',0,1)")
    Identity.init!(base)
    {:ok, candidate} = Identity.learn!(base, "sentinels", "test")
    {:ok, _revision} = Identity.publish_live!(base, candidate)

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

    fake_server = Path.join(root, "fake-harklight")
    File.mkdir_p!(fake_server)

    runner = fn args ->
      System.cmd("python3", [@stand_in, "--state-dir", Path.join(root, "fake-agent")] ++ args,
        env: [
          {"HARKLIGHT_STAND_IN_SERVER", fake_server},
          {"HARKLIGHT_API_VERSION",
           String.trim(File.read!(Path.expand("../priv/harklight-api-version", __DIR__)))}
        ],
        stderr_to_stdout: true
      )
    end

    handlers =
      Gateway.handlers(%{
        db: db,
        base_dir: base,
        wake_scheduler: :missing_report_scheduler,
        harklight_send_runner: runner
      })

    Tightbeam.Rules.load!(base, Map.keys(handlers))

    router =
      Tightbeam.Wire.Router.init(
        db: db,
        base_dir: base,
        handlers: handlers,
        cli_token: "fixture-route-token",
        session_status: fn _ -> nil end
      )

    server =
      start_supervised!(
        {Bandit,
         plug: {Tightbeam.Wire.Router, router}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    {:ok, [[token]]} = DB.query(db, "SELECT cliToken FROM sessions WHERE sessionKey='answerer'")

    File.write!(
      Path.join(root, ".tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: token,
        sessionKey: "answerer"
      })
    )

    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(@cli, Path.join(bin, "tightbeam"))

    env = [
      {"TIGHTBEAM_URL", nil},
      {"TIGHTBEAM_TOKEN", nil},
      {"TIGHTBEAM_BASE_DIR", base},
      {"TIGHTBEAM_AS_PROCESS", nil},
      {"PATH", bin <> ":" <> System.get_env("PATH")}
    ]

    %{root: root, base: base, db: db, env: env, port: port, fake_server: fake_server}
  end

  test "synthetic Discord ingress reaches the aggregate and a counts-only native FYI", ctx do
    fixture = Path.expand("sentinel_discord_watcher_test.py", __DIR__)

    code = """
    import importlib.util, sys
    path = sys.argv[1]
    spec = importlib.util.spec_from_file_location('fixture', path)
    f = importlib.util.module_from_spec(spec); spec.loader.exec_module(f)
    dispatches = [('READY', {'user': {'id': f.BOT}}),
                  ('MESSAGE_CREATE', f.message('2', '<@100> private-question', mentions=[f.BOT]))]
    fake = f.FakeDiscord(dispatches, expected_posts=0)
    try:
        status, error = f.run_watcher(fake, {'DISCORD_BOT_TOKEN':'fixture-bot-token'})
        assert status == 1 and 'fixture done' in error and not fake.errors, error
        assert not [r for r in fake.requests if r[0] == 'POST']
    finally:
        fake.close()
    """

    start = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()

    {out, status} =
      System.cmd("python3", ["-c", code, fixture],
        cd: ctx.root,
        env:
          ctx.env ++
            [
              {"TIGHTBEAM_URL", "http://127.0.0.1:#{ctx.port}"},
              {"TIGHTBEAM_TOKEN", "fixture-route-token"},
              {"TIGHTBEAM_AS_PROCESS", "sentinel:sentinels/discord"}
            ],
        stderr_to_stdout: true
      )

    assert status == 0, out

    {:ok, [[filed]]} =
      DB.query(ctx.db, "SELECT ts FROM condition_facts WHERE kind='sentinels/discord/message'")

    {:ok, _, _} = DateTime.from_iso8601(start)
    # Two days later is after 08:00 PT regardless of the current local hour;
    # later empty windows are suppressed.
    now =
      DateTime.from_unix!(filed, :millisecond)
      |> DateTime.add(2 * 86400)
      |> then(&DateTime.new!(DateTime.to_date(&1), ~T[20:00:00], "Etc/UTC"))
      |> DateTime.to_iso8601()

    assert_ok(report(ctx, start, now))
    assert [%{"message" => %{"message_type" => "fyi", "body" => body}}] = messages(ctx)
    assert body =~ "1 messages observed"
    assert body =~ "Channel 200: 1"
    refute body =~ "private-question"
    refute body =~ "Carla"
    refute File.read!(journal(ctx)) =~ "private-question"
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM sentinel_subscriptions")
  end

  test "partial first day, repeated and missed runs, all channels and zero suppression", ctx do
    start = "2027-01-02T20:00:00Z"
    seed(ctx, "2027-01-02T19:59:59Z", "a", "before")
    seed(ctx, start, "a", "one")
    seed(ctx, "2027-01-02T21:00:00Z", "b", "two")
    seed(ctx, "2027-01-02T21:00:00Z", "a", "one", "mention")
    seed(ctx, "2027-01-03T19:00:00Z", "c", "three")
    # 07:00 PT, no send
    assert_ok(report(ctx, start, "2027-01-03T15:00:00Z"))
    assert messages(ctx) == []
    assert_ok(report(ctx, start, "2027-01-05T16:00:00Z"))
    assert length(messages(ctx)) == 2
    state = state(ctx)
    assert state["windows"]["2027-01-02"]["partial"]
    assert state["windows"]["2027-01-02"]["total"] == 2
    assert state["windows"]["2027-01-04"]["status"] == "zero"
    assert_ok(report(ctx, start, "2027-01-05T17:00:00Z"))
    assert length(messages(ctx)) == 2
    refute File.read!(journal(ctx)) =~ "private fixture"
    refute File.read!(journal(ctx)) =~ "private-author"
  end

  for {day, midnight, next_midnight, now, hours} <- [
        {"2027-03-14", "2027-03-14T08:00:00Z", "2027-03-15T07:00:00Z", "2027-03-15T15:00:00Z",
         23},
        {"2027-11-07", "2027-11-07T07:00:00Z", "2027-11-08T08:00:00Z", "2027-11-08T16:00:00Z", 25}
      ] do
    test "calendar window spans #{hours} hours across DST on #{day}", ctx do
      seed(ctx, unquote(midnight), "a", "lower")
      seed(ctx, unquote(next_midnight), "a", "upper")
      assert_ok(report(ctx, unquote(midnight), unquote(now)))
      entry = state(ctx)["windows"][unquote(day)]
      assert entry["until"] - entry["from"] == unquote(hours) * 3_600_000
      assert entry["total"] == 1
      assert length(messages(ctx)) == 1
    end
  end

  test "known uncertain send settles its original native operation after restart", ctx do
    start = "2027-01-02T20:00:00Z"
    seed(ctx, start, "a", "one")
    File.touch!(Path.join(ctx.fake_server, "fail-execute-once"))
    {out, status} = report(ctx, start, "2027-01-03T16:00:00Z")
    assert status != 0, out
    entry = state(ctx)["windows"]["2027-01-02"]
    assert entry["status"] == "uncertain"
    assert is_binary(entry["op_id"])
    assert_ok(report(ctx, start, "2027-01-03T17:00:00Z"))
    assert state(ctx)["windows"]["2027-01-02"]["op_id"] == entry["op_id"]
    assert length(messages(ctx)) == 1
    calls = File.read!(Path.join(ctx.fake_server, "calls.log"))
    assert calls =~ ~s("retry")
    assert calls =~ entry["op_id"]
  end

  test "lost send IDs block a second FYI until independently reconciled", ctx do
    start = "2027-01-02T20:00:00Z"
    seed(ctx, start, "a", "one")
    assert_ok(report(ctx, start, "2027-01-03T16:00:00Z"))
    state = state(ctx)
    op = state["windows"]["2027-01-02"]["op_id"]

    entry =
      state["windows"]["2027-01-02"]
      |> Map.drop(["op_id", "handle", "message_id"])
      |> Map.put("status", "sending")

    state = put_in(state, ["windows", "2027-01-02"], entry)
    File.write!(journal(ctx), JSON.encode!(state))
    {out, status} = report(ctx, start, "2027-01-03T17:00:00Z")
    assert status != 0
    assert out =~ "reconcile before another send"
    assert length(messages(ctx)) == 1

    assert_ok(
      report(ctx, start, "2027-01-03T17:00:00Z", [
        "--reconcile",
        "2027-01-02",
        "--operation-id",
        op
      ])
    )

    assert length(messages(ctx)) == 1
    assert state(ctx)["windows"]["2027-01-02"]["status"] == "committed"
  end

  test "definite new-send refusal leaves counts prepared for a later attempt", ctx do
    start = "2027-01-02T20:00:00Z"
    seed(ctx, start, "a", "one")
    File.touch!(Path.join(ctx.fake_server, "refuse-next"))
    {out, status} = report(ctx, start, "2027-01-03T16:00:00Z")
    assert status != 0, out
    assert state(ctx)["windows"]["2027-01-02"]["status"] == "prepared"
    assert messages(ctx) == []
    assert_ok(report(ctx, start, "2027-01-03T17:00:00Z"))
    assert length(messages(ctx)) == 1
  end

  test "an aggregate error is pending, not a zero report", ctx do
    :ok = DB.execute(ctx.db, "ALTER TABLE condition_facts RENAME TO report_fixture_unavailable")
    {out, status} = report(ctx, "2027-01-02T20:00:00Z", "2027-01-03T16:00:00Z")
    assert status != 0, out
    assert state(ctx)["windows"]["2027-01-02"]["status"] == "pending"
    assert messages(ctx) == []
  end

  defp journal(ctx), do: Path.join(ctx.root, "report.json")
  defp state(ctx), do: ctx |> journal() |> File.read!() |> JSON.decode!()

  defp report(ctx, start, now, more \\ []) do
    System.cmd(
      "python3",
      [
        "-c",
        @runner,
        @reporter,
        now,
        "--journal",
        journal(ctx),
        "--guild",
        "10",
        "--observed-start",
        start,
        "--sender-id",
        "fixture/sender"
      ] ++ more,
      cd: ctx.root,
      env: ctx.env,
      stderr_to_stdout: true
    )
  end

  defp assert_ok({out, status}), do: assert(status == 0, out)

  defp seed(ctx, at, channel, message, kind \\ "message") do
    {:ok, time, _} = DateTime.from_iso8601(at)

    payload =
      JSON.encode!(%{
        guild: "10",
        channel: channel,
        message: message,
        author: "private-author",
        author_name: "Private Name",
        text: "private fixture text"
      })

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO condition_facts(ts,kind,origin,payload) VALUES(?1,?2,'process:fixture',?3)",
        [DateTime.to_unix(time, :millisecond), "sentinels/discord/" <> kind, payload]
      )
  end

  defp messages(ctx) do
    file = Path.join(ctx.fake_server, "server.json")
    if File.exists?(file), do: JSON.decode!(File.read!(file))["messages"], else: []
  end
end
