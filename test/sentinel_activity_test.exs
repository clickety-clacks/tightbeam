defmodule Tightbeam.SentinelActivityTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.{DB, Gateway, Identity, Model, Org, Schema}
  @cli Path.expand("../cli/target/release/tightbeam", __DIR__)

  setup do
    root =
      Path.join(System.tmp_dir!(), "tb-discord-activity-#{System.unique_integer([:positive])}")

    base = Path.join(root, "runtime")

    db = start_supervised!({DB, path: ":memory:", name: :sentinel_activity_test})
    :ok = Schema.ensure_all(db)
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('owner',0,1)")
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
      Tightbeam.Rules.load!(Path.join(root, "empty"), [])
      File.rm_rf!(root)
    end)

    %{root: root, base: base, db: db}
  end

  test "CLI returns only scoped first-message counts and distinguishes empty from errors", ctx do
    handlers =
      Gateway.handlers(%{db: ctx.db, base_dir: ctx.base, wake_scheduler: :no_activity_scheduler})

    Tightbeam.Rules.load!(ctx.base, Map.keys(handlers))

    router =
      Tightbeam.Wire.Router.init(
        db: ctx.db,
        base_dir: ctx.base,
        handlers: handlers,
        cli_token: "fixture-route",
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

    cli = fn args -> System.cmd(@cli, args, cd: ctx.root, env: env, stderr_to_stdout: true) end

    read = fn more ->
      {out, status} =
        cli.(["sentinel", "activity", "--guild", "g", "--from", "100", "--until", "200"] ++ more)

      assert status == 0, out
      JSON.decode!(out)
    end

    # Synthetic retained events: no live watcher, Discord server or subscription.
    for {ts, kind, guild, channel, message, owner} <- [
          {99, "message", "g", "a", "ancient", nil},
          {100, "message", "g", "a", "ancient", nil},
          {100, "message", "g", "a", "one", nil},
          {150, "message", "g", "a", "one", nil},
          {199, "message", "g", "b", "two", nil},
          {180, "message", "g", "a", "own", "owner"},
          {181, "message", "g", "a", "hidden", "other"},
          {200, "message", "g", "a", "next", nil},
          {120, "message", "elsewhere", "a", "else", nil},
          {125, "mention", "g", "a", "one", nil},
          {126, "reply", "g", "a", "reply", nil}
        ] do
      payload =
        JSON.encode!(%{
          guild: guild,
          channel: channel,
          message: message,
          text: "private fixture text",
          author: "private-author",
          author_name: "Private Name"
        })

      {:ok, _} =
        DB.query(
          ctx.db,
          "INSERT INTO condition_facts(ts,kind,origin,ownerUserId,payload) VALUES(?1,?2,'process:fixture',?3,?4)",
          [ts, "sentinels/discord/" <> kind, owner, payload]
        )
    end

    {:ok, before_rows} = DB.query(ctx.db, "SELECT COUNT(*) FROM condition_facts")

    assert read.([]) == %{
             "event" => "sentinels/discord/message",
             "window" => %{"from" => 100, "until" => 200},
             "scope" => %{"guild" => "g", "channels" => []},
             "total" => 3,
             "channels" => [%{"channel" => "a", "count" => 2}, %{"channel" => "b", "count" => 1}]
           }

    assert read.(["--channel", "a"])["total"] == 2
    assert read.(["--channel", "b", "--channel", "a", "--channel", "a"])["total"] == 3
    assert read.(["--channel", "missing"])["total"] == 0
    {next, 0} = cli.(["sentinel", "activity", "--guild", "g", "--from", "200", "--until", "300"])
    assert JSON.decode!(next)["total"] == 1
    {empty, 0} = cli.(["sentinel", "activity", "--guild", "g", "--from", "100", "--until", "100"])
    assert JSON.decode!(empty)["total"] == 0
    assert {:ok, ^before_rows} = DB.query(ctx.db, "SELECT COUNT(*) FROM condition_facts")

    for args <- [
          ["--guild", "g", "--from", "bad", "--until", "200"],
          ["--guild", "g", "--from", "200", "--until", "100"],
          ["--from", "100", "--until", "200"],
          [
            "--guild",
            "g",
            "--from",
            "100",
            "--until",
            "200",
            "--event",
            "sentinels/discord/mention"
          ]
        ] do
      {out, status} = cli.(["sentinel", "activity"] ++ args)
      assert status != 0, out
    end

    # A broken query must fail through the actual HTTP/CLI error path, never return zero.
    :ok = DB.execute(ctx.db, "ALTER TABLE condition_facts RENAME TO activity_fixture_unavailable")

    {error, status} =
      cli.(["sentinel", "activity", "--guild", "g", "--from", "100", "--until", "200"])

    assert status != 0, error
  end
end
