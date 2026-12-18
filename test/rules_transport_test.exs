defmodule Tightbeam.RulesTransportTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  import Plug.Conn
  import Plug.Test

  alias Tightbeam.{ConnRegistry, DB, Devices, EventLog, Org, Roles, Rules}
  alias Tightbeam.Wire.Router

  setup do
    db = :"rules_transport_db_#{System.unique_integer([:positive])}"
    registry = :"rules_transport_registry_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({ConnRegistry, name: registry})
    :ok = Tightbeam.Schema.ensure_all(db)
    {:ok, _} = DB.query(db, "CREATE TABLE domain_mutations (transport TEXT NOT NULL)")

    base_dir =
      Path.join(
        System.tmp_dir!(),
        "tightbeam-rule-transports-#{System.unique_integer([:positive])}"
      )

    rules_dir = Path.join(base_dir, "identity/rules")
    File.mkdir_p!(rules_dir)

    File.write!(Path.join(rules_dir, "denials.toml"), """
    [[rule]]
    name = "post-denial"
    verb = "post"
    archetypes = ["*"]
    text = "post denied"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "user" }]

    [[rule]]
    name = "rest-denial"
    verb = "spawn"
    archetypes = ["*"]
    text = "rest denied"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "user" }]

    [[rule]]
    name = "agent-denial"
    verb = "inspect"
    archetypes = ["*"]
    text = "agent denied"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "agent" }]
    """)

    Tightbeam.Archetypes.load!(base_dir)
    Rules.load!(base_dir, ["post", "spawn", "inspect"])
    parent = self()

    handlers =
      Map.new(["post", "spawn", "inspect", "tune"], fn verb ->
        {verb,
         fn _call ->
           send(parent, {:handler_invoked, verb})
           {:ok, _} = DB.query(db, "INSERT INTO domain_mutations VALUES (?1)", [verb])
           %{ok: true}
         end}
      end)

    {:paired, device} =
      Devices.pair(db, %{device_id: "d1", claimed_name: "Carla", platform: nil, model: nil})

    main =
      Org.create(db, %{
        session_key: Org.personal_session_key(device.user_id),
        display_name: "Main",
        kind: "main",
        is_built_in: true,
        owner_user_id: device.user_id,
        origin: "user:#{device.user_id}",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    actor =
      Org.create(db, %{
        session_key: "actor",
        display_name: "Actor",
        owner_user_id: device.user_id,
        origin: "user:#{device.user_id}",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Roles.create!(db, "operator", device.user_id, actor.session_key)

    on_exit(fn ->
      File.rm_rf!(base_dir)
      Rules.load!(System.tmp_dir!() <> "/missing-rules-reset", [])
    end)

    router_opts = [
      db: db,
      base_dir: base_dir,
      handlers: handlers,
      cli_token: "tbc_test",
      session_status: fn _ -> nil end
    ]

    %{
      db: db,
      device: device,
      main: main,
      router_opts: router_opts
    }
  end

  test "a human post, REST, and agent dispatch each deny before handlers with one audit row",
       ctx do
    post_request =
      conn(
        :post,
        "/agent/dispatch",
        JSON.encode!(%{
          verb: "post",
          sessionKey: ctx.main.session_key,
          asUser: ctx.device.user_id,
          params: %{
            clientMessageId: "c_denied",
            deviceId: ctx.device.device_id,
            content: "no mutation"
          }
        })
      )
      |> put_req_header("authorization", "Bearer tbc_test")
      |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())

    post_response = Router.call(post_request, Router.init(ctx.router_opts))
    assert post_response.status == 400

    assert %{"code" => "rule_denied", "message" => "post-denial: post denied"} =
             JSON.decode!(post_response.resp_body)["error"]

    rest_request =
      conn(
        :post,
        "/api/streams",
        JSON.encode!(%{displayName: "Denied", idempotencyKey: "idem-1"})
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")

    rest_response = Router.call(rest_request, Router.init(ctx.router_opts))
    assert rest_response.status == 400
    assert JSON.decode!(rest_response.resp_body)["error"]["code"] == "rule_denied"

    agent_request =
      conn(:post, "/agent/dispatch", JSON.encode!(%{verb: "inspect", as: "operator"}))
      |> put_req_header("authorization", "Bearer tbc_test")
      |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())

    agent_response = Router.call(agent_request, Router.init(ctx.router_opts))
    assert agent_response.status == 400

    assert JSON.decode!(agent_response.resp_body)["error"]["message"] ==
             "agent-denial: agent denied"

    refute_received {:handler_invoked, _}
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM domain_mutations")

    events = EventLog.events_after(ctx.db, 0, 10)

    assert Enum.map(events, &{&1.kind, &1.verb}) == [
             {"denied", "post"},
             {"denied", "spawn"},
             {"denied", "inspect"}
           ]
  end

  test "control responses retain the existing 200-with-error convention", ctx do
    path = Path.join(ctx.router_opts[:base_dir], "identity/rules/control.toml")

    File.write!(path, """
    [[rule]]
    name = "control-denial"
    verb = "tune"
    archetypes = ["*"]
    text = "control denied"
    deny_when = [{ fact = "caller.origin_class", op = "eq", value = "user" }]
    """)

    Rules.load!(ctx.router_opts[:base_dir], ["post", "spawn", "inspect", "tune"])

    request =
      conn(
        :post,
        "/api/session-control",
        JSON.encode!(%{
          sessionKey: ctx.main.session_key,
          action: "set_model",
          model: "anything"
        })
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")

    response = Router.call(request, Router.init(ctx.router_opts))
    assert response.status == 200

    assert %{
             "ok" => false,
             "code" => "rule_denied",
             "message" => "control-denial: control denied"
           } = JSON.decode!(response.resp_body)

    refute_received {:handler_invoked, "tune"}
    assert [%{kind: "denied", verb: "tune"}] = EventLog.events_after(ctx.db, 0, 10)
  end
end
