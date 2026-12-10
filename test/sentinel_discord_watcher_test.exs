defmodule Tightbeam.SentinelDiscordWatcherTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Gateway, Identity, Model, Org, Schema}

  @bundles Path.expand("../priv/kungfu", __DIR__)
  @fixture Path.expand("sentinel_discord_watcher_test.py", __DIR__)
  @cli Path.expand("../cli/target/release/tightbeam", __DIR__)

  setup do
    root =
      Path.join(System.tmp_dir!(), "tb-discord-watcher-#{System.unique_integer([:positive])}")

    base = Path.join(root, "runtime")
    previous = Application.get_env(:tightbeam, :kungfu_bundle_root_dir)
    Application.put_env(:tightbeam, :kungfu_bundle_root_dir, @bundles)

    db = start_supervised!({DB, path: ":memory:", name: :sentinel_discord_watcher_test})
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

    %{root: root, base: base, db: db}
  end

  test "a mention and the reply a subscriber asks for traverse the real CLI and gateway", ctx do
    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.base,
        wake_scheduler: :missing_discord_scheduler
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

    cli.(["sentinel", "subscribe", "--event", "sentinels/discord/mention"])

    reply_text = "Run the installer, then:\nname=value works too."

    reply =
      cli.([
        "sentinel",
        "subscribe",
        "--event",
        "sentinels/discord/reply",
        "--mode",
        "once",
        "--where",
        "channel=200",
        "--where",
        "reply_to=2",
        "--where",
        "text=" <> reply_text
      ])

    assert reply["mode"] == "once"

    bin = Path.join(ctx.root, "bin")
    File.mkdir_p!(bin)
    File.ln_s!(@cli, Path.join(bin, "tightbeam"))

    producer_env =
      env ++
        [
          {"TIGHTBEAM_URL", "http://127.0.0.1:#{port}"},
          {"TIGHTBEAM_TOKEN", "route-fixture-token"},
          {"TIGHTBEAM_AS_PROCESS", "sentinel:sentinels/discord"},
          {"PATH", bin <> ":" <> System.get_env("PATH")}
        ]

    {output, status} =
      System.cmd("python3", [@fixture, "--live-cli"],
        cd: Path.dirname(ctx.root),
        env: producer_env,
        stderr_to_stdout: true
      )

    assert status == 0, output
    run = output |> String.split("\n", trim: true) |> List.last() |> JSON.decode!()

    assert run["posts"] == [
             %{
               "content" => reply_text,
               "message_reference" => %{"message_id" => "2", "fail_if_not_exists" => false}
             }
           ]

    {:ok, facts} =
      DB.query(
        ctx.db,
        "SELECT kind, payload FROM condition_facts WHERE kind LIKE 'sentinels/discord/%' ORDER BY id"
      )

    facts = Enum.map(facts, fn [kind, payload] -> {kind, JSON.decode!(payload)} end)

    assert {"sentinels/discord/reply",
            %{
              "channel" => "200",
              "reply_to" => "2",
              "text" => ^reply_text,
              "message" => "9001",
              "error" => ""
            }} = List.keyfind(facts, "sentinels/discord/reply", 0)

    mention = %{
      "guild" => "10",
      "channel" => "200",
      "message" => "2",
      "author" => "300",
      "author_name" => "Carla",
      "text" => "<@100> how do I install?"
    }

    assert {"sentinels/discord/message", mention} in facts
    assert {"sentinels/discord/mention", mention} in facts

    refute Enum.any?(facts, fn {_kind, payload} ->
             payload |> JSON.encode!() =~ "fixture-bot-token"
           end)

    {:ok, prompts} =
      DB.query(ctx.db, "SELECT prompt FROM wakes WHERE sessionKey='answerer' ORDER BY createdAt")

    prompts = List.flatten(prompts)
    assert Enum.any?(prompts, &(&1 =~ "Sentinel event sentinels/discord/mention"))
    assert Enum.any?(prompts, &(&1 =~ "Sentinel event sentinels/discord/reply"))
    refute Enum.any?(prompts, &(&1 =~ "fixture-bot-token"))

    # The fulfilled once subscription is no longer demand, so nothing is posted twice.
    assert %{"demand" => [%{"kind" => "sentinels/discord/mention"}]} =
             cli.(["sentinel", "demand"])
  end
end
