defmodule Tightbeam.Wire.RouterTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model
  import Plug.Test
  import Plug.Conn

  alias Tightbeam.{
    Assignments,
    Assets,
    ConditionFacts,
    Credentials,
    DB,
    Devices,
    Dispatch,
    EventLog,
    Gateway,
    HarnessHealth,
    Org,
    Placement,
    Roles,
    Wakes,
    WorkItems,
    WorkState
  }

  alias Tightbeam.Firehose.Hub
  alias Tightbeam.Wire.{CommandContract, Router, UnknownParams}
  alias Tightbeam.TestSupport.DBFailureReportingFixture

  # Reads reach the real database; every write transaction is refused the way
  # an overloaded database owner refuses it.
  defmodule WriterOverloadedDB do
    use GenServer
    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, db}

    def handle_call({:transaction, _fun}, _from, db),
      do: {:reply, {:error, %Tightbeam.DB.Overloaded{}}, db}

    def handle_call({:transaction_until, _fun, _deadline}, _from, db),
      do: {:reply, {:error, %Tightbeam.DB.Overloaded{}}, db}

    def handle_call(request, _from, db), do: {:reply, GenServer.call(db, request), db}

    def handle_cast(request, db) do
      GenServer.cast(db, request)
      {:noreply, db}
    end
  end

  @nonterminal_operator_detail_keys ~w(
    actionKey assignmentId consumedAt context currentExpecterSessionKey currentRaiserSessionKey
    deadlineAt deadlineWakeId decision
    effortGeneration expecterSessionKey expecterUserId id kind lineageRung options
    ownerUserId parkWakeId question raiserId raiserSessionKey raisedAt rationale
    ruledAt ruledBy ruledViaSessionKey rulingFactId statuteName status withdrawnAt
    withdrawnBy withdrawnReason project projectAttribution projectUnresolvedReason
    workItemId associationStatus rowVersion
  )

  defmodule NudgeSink do
    use GenServer

    def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)
    def init(:ok), do: {:ok, :ok}
    def handle_call({:fire_matching, _fact_id}, _from, state), do: {:reply, :ok, state}
  end

  test "the CLI dispatch route returns the HolderProd report for an admin", ctx do
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    response =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "holder-prod-report",
        asUser: ctx.device.user_id,
        params: %{since: 90_000, until: 100_000}
      })

    assert response.status == 200

    assert %{
             "result" => %{
               "since" => 90_000,
               "until" => 100_000,
               "prods" => [],
               "noise" => %{"delivered" => 0},
               "cost" => %{"turnFinish" => %{"count" => 0}}
             }
           } = JSON.decode!(response.resp_body)
  end

  @tag prod_id_replacement: true
  test "wake prod id crosses the wire parameter boundary", ctx do
    assert %{prod_id: "page", prompt: "revised"} =
             Router.atomize_params_for_test("wake", %{
               "prodId" => "page",
               "prompt" => "revised"
             })

    target = create_session(ctx.db, "prod-target", ctx.device.user_id)
    config = %{base_dir: ctx.base_dir, db: ctx.db, port: 0}
    handlers = Gateway.handlers(config)
    opts = Keyword.put(ctx.opts, :handlers, handlers)
    ctx = %{ctx | opts: opts}

    params = %{
      prompt: "first",
      at: System.system_time(:millisecond) + 60_000,
      prodId: "page",
      idempotencyKey: "prod-first"
    }

    send_wake = fn params ->
      response =
        dispatch_cli(ctx, "tbc_test", %{
          verb: "wake",
          asProcess: "bridge",
          sessionKey: target.session_key,
          params: params
        })

      assert response.status == 200
      JSON.decode!(response.resp_body)["result"]
    end

    first = send_wake.(params)
    assert first["replacedWakeIds"] == []
    second_params = %{params | prompt: "second", idempotencyKey: "prod-second"}
    second = send_wake.(second_params)
    assert second["replacedWakeIds"] == [first["wakeId"]]
    assert send_wake.(second_params) == second
    third = send_wake.(%{params | prompt: "third", idempotencyKey: "prod-third"})
    assert third["replacedWakeIds"] == [second["wakeId"]]
    ordinary = send_wake.(Map.drop(params, [:prodId, :idempotencyKey]))
    refute Map.has_key?(ordinary, "replacedWakeIds")
  end

  defmodule ColdDiscoveryCoordinatorStub do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)
    def init(parent), do: {:ok, parent}

    def handle_call({:ready_adapter, key}, _from, parent) do
      send(parent, {:discovery_ready_lookup, key})
      {:reply, {:error, :adapter_not_ready}, parent}
    end

    def handle_call({:adapter_for, key}, _from, parent) do
      send(parent, {:discovery_cold_checkout, key})
      {:reply, {:error, :unexpected_cold_checkout}, parent}
    end
  end

  test "unknown keys cannot create atoms or borrow another verb's parameters" do
    key = "unrecognized_wire_key_#{System.unique_integer([:positive])}"
    assert_raise ArgumentError, fn -> String.to_existing_atom(key) end

    assert Router.atomize_params_for_test("wake", %{
             key => true,
             "prompt" => "hello",
             "artifactId" => "a"
           }) == %{:prompt => "hello", key => true, "artifactId" => "a"}

    assert_raise ArgumentError, fn -> String.to_existing_atom(key) end

    assert Router.atomize_params_for_test("unknown-verb", %{"prompt" => "hello"}) == %{
             "prompt" => "hello"
           }

    assert Router.atomize_params_for_test("tune", %{
             "fastMode" => "on",
             "reasoningLevel" => "high"
           }) == %{fastMode: "on", reasoningLevel: "high"}

    assert Router.atomize_params_for_test("retire", %{
             "keepOpenDescendants" => true,
             "idempotencyKey" => "retry-retire"
           }) == %{keep_open_descendants: true, idempotency_key: "retry-retire"}

    assert Router.atomize_params_for_test("retire", %{"acknowledgeLoss" => true}) ==
             %{acknowledge_loss: true}
  end

  test "onboard and health parameters preserve accepted aliases" do
    assert Router.atomize_params_for_test("onboard", %{"ownerUserId" => "carla"}) ==
             %{owner_user_id: "carla"}

    assert Router.atomize_params_for_test("harness-health-observe-other", %{
             "acceptedAt" => 123,
             "sessionKey" => "source"
           }) == %{accepted_at: 123, session_key: "source"}
  end

  test "harklight send atomizes the answer UI path without changing its value" do
    assert Router.atomize_params_for_test("harklight-send", %{
             "answerUi" => "/tmp/cover assets/answer-ui.json"
           }) == %{answer_ui: "/tmp/cover assets/answer-ui.json"}
  end

  test "changes route refuses missing upgrade or unsupported protocol before authentication" do
    hub = :"router_refused_changes_hub_#{System.unique_integer([:positive])}"
    start_supervised!({Tightbeam.Firehose.Hub, name: hub})
    hub_before = :sys.get_state(hub)

    for {path, upgrade} <- [
          {"/ws/changes", false},
          {"/ws/changes?protocolVersion=1", false},
          {"/ws/changes?protocolVersion=1", true},
          {"/ws/changes?protocolVersion=2", false},
          {"/ws/changes?protocolVersion=3", true},
          {"/ws/changes?protocolVersion=0", true}
        ] do
      request = conn(:get, path)
      request = if upgrade, do: put_req_header(request, "upgrade", "websocket"), else: request
      response = Router.call(request, Router.init(firehose_hub: hub))
      assert response.status == 426
      assert response.resp_body == ""
    end

    assert :sys.get_state(hub) == hub_before
  end

  defmodule ReadConnAdapter do
    # A body read consumes the adapter state, just as a real HTTP connection does.
    def read_req_body({adapter, payload, false}, opts) do
      {status, body, next} = adapter.read_req_body(payload, opts)
      {status, body, {adapter, next, true}}
    end

    def send_resp({adapter, payload, true}, status, headers, body),
      do: adapter.send_resp(payload, status, headers, body)
  end

  test "JSON and validation errors respond with the connection returned by the body read", ctx do
    create_session(ctx.db, "body-conn-session", ctx.device.user_id)

    for {method, path, token, body} <- [
          {:post, "/agent/dispatch", "tbc_test", "{"},
          {:post, "/agent/dispatch", "tbc_test", "[]"},
          {:post, "/agent/dispatch", "tbc_test", ~s({"verb":"unsupported"})},
          {:post, "/api/streams", ctx.device.token, "{}"},
          {:patch, "/api/streams/body-conn-session", ctx.device.token, "{}"},
          {:delete, "/api/streams/missing", ctx.device.token, "{"},
          {:post, "/api/session-control", ctx.device.token, "{}"}
        ] do
      request =
        conn(method, path, body)
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("content-type", "application/json")
        |> put_req_header(
          "x-tightbeam-cli-version",
          Tightbeam.CliCompatibility.required_version()
        )

      {adapter, payload} = request.adapter
      request = %{request | adapter: {ReadConnAdapter, {adapter, payload, false}}}
      response = Router.call(request, Router.init(ctx.opts))
      assert response.status in [400, 404]
      assert is_map(JSON.decode!(response.resp_body)["error"])
    end
  end

  setup tags do
    if tags[:people_messaging],
      do: Application.put_env(:tightbeam, :people_messaging_enabled, true)

    db = :"router_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = Tightbeam.Schema.ensure_all(db)
    scheduler = :"router_wakes_#{System.unique_integer([:positive])}"
    start_supervised!({NudgeSink, scheduler})

    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-router-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(base_dir) end)

    {:paired, device} =
      Devices.pair(db, %{device_id: "d1", claimed_name: "Carla", platform: nil, model: nil})

    parent = self()

    handlers = %{
      "wake" => fn call ->
        send(parent, {:call, call})
        %{wake_id: "w_test"}
      end,
      "inspect" => fn call ->
        send(parent, {:call, call})
        %{sessions: [], wakes: []}
      end,
      "tune" => fn call ->
        send(parent, {:call, call})
        %{ok: false, code: "not_found", message: "session not found"}
      end,
      "assign" => fn call ->
        send(parent, {:call, call})
        %{id: "asg_test"}
      end,
      "attest" => fn call ->
        send(parent, {:call, call})
        %{code: call.params["returnCode"] || "not_holder"}
      end,
      "revoke-assignment" => fn call ->
        send(parent, {:call, call})
        %{code: call.params["returnCode"] || "not_authorized"}
      end,
      "assignments" => fn call ->
        send(parent, {:call, call})
        %{assignments: []}
      end,
      "work-item-create" => fn call ->
        send(parent, {:call, call})
        %{id: "wi_test", title: call.params.title}
      end,
      "work-item-handoff" => fn call ->
        send(parent, {:call, call})
        %{id: call.params[:work_item_id] || "wi_test"}
      end,
      "work-item-get" => fn call ->
        send(parent, {:call, call})

        if call.params["returnCode"],
          do: %{code: call.params["returnCode"]},
          else: %{workItem: %{id: call.params.work_item_id}, assignments: []}
      end,
      "work-item-trace" => fn call ->
        send(parent, {:call, call})
        %{workItem: %{id: call.params.work_item_id}, assignments: [], timeline: []}
      end,
      "work-item-list" => fn call ->
        send(parent, {:call, call})
        %{workItems: []}
      end,
      "work-item-update" => fn call ->
        send(parent, {:call, call})

        if call.params[:body] && call.params[:title],
          do: %{code: "invalid_body_patch"},
          else: %{id: call.params.work_item_id, title: call.params[:title]}
      end,
      "artifact-record" => fn call ->
        send(parent, {:call, call})
        %{artifact_id: "art_12345678", created_by_session: call.session_key}
      end,
      "artifact-get" => fn call ->
        send(parent, {:call, call})

        if call.params["returnCode"],
          do: %{code: call.params["returnCode"]},
          else: %{artifact_id: call.params.artifact_id}
      end,
      "artifact-content-fetch" => fn call ->
        Tightbeam.ArtifactContent.fetch_call(db, call)
      end,
      "artifacts" => fn call ->
        send(parent, {:call, call})
        %{artifacts: []}
      end,
      "identity-status" => fn call ->
        send(parent, {:call, call})
        %{live: "abc123", conflict: false}
      end,
      "kungfu-scaffold" => fn call ->
        send(parent, {:call, call})
        %{kungfu: call.params.name}
      end,
      "kungfu-list" => fn call ->
        send(parent, {:call, call})

        %{
          bundles: [
            %{
              name: "agentic-engineering",
              purpose: "Turn ideas into reviewed software.",
              phrases: ["I want someone to check the work before it goes out."],
              root_archetype: "product-owner"
            }
          ]
        }
      end
    }

    %{
      db: db,
      scheduler: scheduler,
      base_dir: base_dir,
      device: device,
      opts: [
        db: db,
        base_dir: base_dir,
        handlers: handlers,
        cli_token: "tbc_test",
        session_status: fn _ -> nil end
      ]
    }
  end

  test "D2 artifact and nested attest collection routes dispatch through the read plane", ctx do
    artifacts = get_device(ctx, ctx.device, "/api/artifacts")
    assert artifacts.status == 200, artifacts.resp_body
    assert JSON.decode!(artifacts.resp_body)["resource"] == "artifacts"

    missing_parent = get_device(ctx, ctx.device, "/api/assignments/asg_missing/attests")
    assert missing_parent.status == 404
    assert JSON.decode!(missing_parent.resp_body)["resource"] == "attests"
    assert JSON.decode!(missing_parent.resp_body)["error"]["code"] == "not_found"
  end

  test "organization identity reads every selected-session history collection", ctx do
    session = create_session(ctx.db, "selected-session", ctx.device.user_id)

    catalog = %{
      {"testhost", "claude"} => [
        %{family: "fable", context: nil, efforts: ["medium"], provider: :anthropic}
      ]
    }

    opts = ctx.opts ++ [model_catalog: catalog]

    request = fn path, token ->
      conn(:get, path)
      |> put_req_header("authorization", "Bearer " <> token)
      |> Router.call(Router.init(opts))
    end

    for suffix <- ["/messages", "/wakes", "/turns"] do
      path = "/api/sessions/#{session.session_key}#{suffix}"
      implicit = request.(path, "tbc_test")
      attributed = request.(path <> "?asUser=#{ctx.device.user_id}", "tbc_test")

      assert implicit.status == 200, implicit.resp_body
      assert is_list(JSON.decode!(implicit.resp_body)["items"])
      assert attributed.status == 200, attributed.resp_body
      assert is_list(JSON.decode!(attributed.resp_body)["items"])
    end

    messages =
      request.(
        "/api/sessions/#{session.session_key}/messages?sessionKey=#{session.session_key}",
        ctx.device.token
      )

    assert messages.status == 200
    assert JSON.decode!(messages.resp_body)["resource"] == "transcript messages"
  end

  test "older message pages preserve canonical attachment order", ctx do
    session = create_session(ctx.db, "attachment-history", ctx.device.user_id)

    first_attachment = %{
      "assetId" => "a_first",
      "mimeType" => "image/png",
      "filename" => "first.png",
      "size" => 4
    }

    second_attachment = %{
      "assetId" => "a_second",
      "mimeType" => "image/jpeg",
      "filename" => "second.jpg",
      "size" => 8
    }

    attachment_only = %{
      "assetId" => "a_only",
      "mimeType" => "image/png",
      "filename" => "only.png",
      "size" => 12
    }

    {:appended, _} =
      Tightbeam.Projection.append(ctx.db, %{
        session_key: session.session_key,
        role: "user",
        content: "text and two images",
        attachments: [first_attachment, second_attachment]
      })

    {:appended, _} =
      Tightbeam.Projection.append(ctx.db, %{
        session_key: session.session_key,
        role: "user",
        content: "",
        attachments: [attachment_only]
      })

    latest =
      conn(:get, "/api/sessions/#{session.session_key}/messages?limit=1")
      |> put_req_header("authorization", "Bearer tbc_test")
      |> Router.call(Router.init(ctx.opts))

    assert latest.status == 200
    latest_body = JSON.decode!(latest.resp_body)
    assert [latest_item] = latest_body["items"]
    assert latest_item["content"] == ""
    assert latest_item["attachments"] == [attachment_only]
    assert latest_body["page"]["hasMoreBefore"]

    older =
      conn(
        :get,
        "/api/sessions/#{session.session_key}/messages?limit=1&before=#{latest_body["page"]["oldestCursor"]}"
      )
      |> put_req_header("authorization", "Bearer tbc_test")
      |> Router.call(Router.init(ctx.opts))

    assert older.status == 200

    assert [%{"content" => "text and two images", "attachments" => attachments}] =
             JSON.decode!(older.resp_body)["items"]

    assert attachments == [first_attachment, second_attachment]
  end

  test "canonical session collection uses visible rows and the shared item serializer", ctx do
    {:pending, _device} =
      Devices.pair(ctx.db, %{
        device_id: "collection-reader-device",
        claimed_name: "Collection reader",
        platform: nil,
        model: nil
      })

    reader = Devices.approve(ctx.db, "collection-reader-device", "collection-reader")
    visible = create_session(ctx.db, "collection-visible", "collection-reader")
    _hidden = create_session(ctx.db, "collection-hidden", ctx.device.user_id)

    catalog = %{
      {"testhost", "claude"} => [
        %{family: "fable", context: nil, efforts: ["medium"], provider: :anthropic}
      ]
    }

    response =
      conn(:get, "/api/sessions")
      |> put_req_header("authorization", "Bearer " <> reader.token)
      |> Router.call(Router.init(ctx.opts ++ [model_catalog: catalog]))

    assert response.status == 200

    body = JSON.decode!(response.resp_body)
    assert body["schemaVersion"] == 1
    assert body["resource"] == "sessions"
    assert Enum.map(body["items"], & &1["sessionKey"]) == [visible.session_key]
    assert body["items"] == [Tightbeam.StateResources.session(visible)]
  end

  test "setup readiness is available to the paired administrator", ctx do
    report = %{ready: true, lines: ["READY: fixture can run turns."]}
    opts = Keyword.put(ctx.opts, :setup_readiness, fn -> report end)

    assert conn(:get, "/api/setup-readiness")
           |> Router.call(Router.init(opts))
           |> Map.fetch!(:status) == 401

    response =
      conn(:get, "/api/setup-readiness")
      |> put_req_header("authorization", "Bearer " <> ctx.device.token)
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert JSON.decode!(response.resp_body) == %{"ready" => true, "lines" => report.lines}
  end

  test "core device detail preserves authorization order and canonical envelope", ctx do
    opts = ctx.opts ++ [model_catalog: %{}]

    request = fn path, token, options ->
      conn(:get, path)
      |> put_req_header("authorization", "Bearer " <> token)
      |> Router.call(Router.init(options))
    end

    response = request.("/api/devices/d1", ctx.device.token, opts)
    assert response.status == 200

    expected =
      Tightbeam.StateResources.query_device(ctx.db, "d1") |> Tightbeam.StateResources.device()

    assert JSON.decode!(response.resp_body) ==
             %{"schemaVersion" => 1, "resource" => "devices", "item" => expected}

    assert get_resp_header(response, "cache-control") == ["no-store"]
    refute response.resp_body =~ ctx.device.token

    probe_opts =
      opts ++ [core_detail_probe: fn _, _ -> flunk("unauthorized request reached lookup") end]

    denied = request.("/api/devices/d1?bad=%ZZ", "invalid-token", probe_opts)
    assert denied.status == 401
    assert JSON.decode!(denied.resp_body)["error"]["code"] == "auth_failed"
    invalid = request.("/api/devices/d1?asUser=other", ctx.device.token, probe_opts)
    assert invalid.status == 400
    assert JSON.decode!(invalid.resp_body)["error"]["code"] == "invalid_as_user"
    missing = request.("/api/devices/missing", ctx.device.token, opts)
    assert missing.status == 404
    assert JSON.decode!(missing.resp_body)["error"]["code"] == "not_found"
  end

  test "agent dispatch renders invalid body patches as HTTP 400", ctx do
    response =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "work-item-update",
        params: %{workItemId: "wi_test", body: "x", title: "metadata"}
      })

    assert response.status == 400
    assert JSON.decode!(response.resp_body)["error"]["code"] == "invalid_message"
  end

  test "work-item body verbs preserve credential-specific identity authorization", ctx do
    session = create_session(ctx.db, "body-auth-session", ctx.device.user_id)
    Roles.create!(ctx.db, "body-auth-role", ctx.device.user_id, session.session_key)

    item =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        verb: "work-item-create",
        origin: "user:carla",
        principal: {:user, "carla"},
        session_key: nil,
        params: %{title: "Body authorization"}
      })

    id = item.id

    assert %{bodyUpdate: %{state: "present"}} =
             WorkItems.__handle__(ctx.db, "work-item-update", %{
               verb: "work-item-update",
               origin: "user:carla",
               principal: {:user, "carla"},
               session_key: nil,
               params: %{work_item_id: id, body: "initial-body"}
             })

    parent = self()
    real_handlers = Gateway.handlers(%{db: ctx.db})

    handlers =
      ctx.opts[:handlers]
      |> Map.put("work-item-get", fn call ->
        send(parent, {:body_auth_handler, call.verb, call.origin, call.principal})
        real_handlers["work-item-get"].(call)
      end)
      |> Map.put("work-item-update", fn call ->
        send(parent, {:body_auth_handler, call.verb, call.origin, call.principal})
        real_handlers["work-item-update"].(call)
      end)

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    _final_body =
      Enum.reduce(
        [
          {"tbc_test", %{asUser: "carla"}, "user:carla", {:user, "carla"}, "org-user-body"},
          {session.cli_token, %{asUser: "carla"}, "agent:#{session.session_key}",
           {:session, session.session_key}, "session-user-body"},
          {session.cli_token, %{as: "body-auth-role"}, "agent:body-auth-role",
           {:session, session.session_key}, "session-role-body"}
        ],
        "initial-body",
        fn {bearer, selector, origin, principal, body}, previous_body ->
          get =
            dispatch_cli(
              ctx,
              bearer,
              %{
                verb: "work-item-get",
                params: %{workItemId: id}
              }
              |> Map.merge(selector)
            )

          assert get.status == 200, get.resp_body
          assert JSON.decode!(get.resp_body)["result"]["workItem"]["body"] == previous_body
          assert_receive {:body_auth_handler, "work-item-get", ^origin, ^principal}

          update =
            dispatch_cli(
              ctx,
              bearer,
              %{
                verb: "work-item-update",
                params: %{workItemId: id, body: body}
              }
              |> Map.merge(selector)
            )

          assert update.status == 200, update.resp_body
          update_result = JSON.decode!(update.resp_body)["result"]
          refute Map.has_key?(update_result["workItem"], "body")
          assert update_result["bodyUpdate"]["state"] == "present"
          assert_receive {:body_auth_handler, "work-item-update", ^origin, ^principal}
          body
        end
      )

    stored_body = "session-process-body"

    for {bearer, selector, verb, body} <- [
          {"tbc_test", %{asProcess: "cron"}, "work-item-get", nil},
          {"tbc_test", %{asProcess: "cron"}, "work-item-update", "org-process-body"}
        ] do
      params = if body, do: %{workItemId: id, body: body}, else: %{workItemId: id}
      response = dispatch_cli(ctx, bearer, Map.merge(%{verb: verb, params: params}, selector))
      assert response.status == 200, response.resp_body
      assert_receive {:body_auth_handler, ^verb, "process:cron", {:process, "cron"}}
    end

    for verb <- ["work-item-get", "work-item-update"] do
      body = if verb == "work-item-update", do: "session-process-body", else: nil
      params = if body, do: %{workItemId: id, body: body}, else: %{workItemId: id}

      response =
        dispatch_cli(ctx, session.cli_token, %{verb: verb, asProcess: "cron", params: params})

      assert response.status == 200, response.resp_body
      session_key = session.session_key
      assert_receive {:body_auth_handler, ^verb, "process:cron", {:session, ^session_key}}
    end

    for {verb, body} <- [{"work-item-get", nil}, {"work-item-update", "denied-held-role"}] do
      params = if body, do: %{workItemId: id, body: body}, else: %{workItemId: id}

      response =
        dispatch_cli(ctx, "tbc_test", %{verb: verb, as: "body-auth-role", params: params})

      assert response.status == 403
      assert JSON.decode!(response.resp_body)["error"]["code"] == "principal_required"
      assert_receive {:body_auth_handler, ^verb, "agent:body-auth-role", nil}
    end

    for verb <- ["work-item-get", "work-item-update"] do
      params =
        if verb == "work-item-update",
          do: %{workItemId: id, body: "missing-org-identity"},
          else: %{workItemId: id}

      response = dispatch_cli(ctx, "tbc_test", %{verb: verb, params: params})
      assert response.status == 400
      assert JSON.decode!(response.resp_body)["error"]["code"] == "invalid_message"
      refute_receive {:body_auth_handler, _, _, _}
    end

    assert WorkItems.__handle__(ctx.db, "work-item-get", %{
             verb: "work-item-get",
             origin: "user:carla",
             principal: {:user, "carla"},
             session_key: nil,
             params: %{work_item_id: id}
           }).workItem.body == stored_body
  end

  test "closed wake and artifact projections reject malformed public shapes without altering internal rows",
       ctx do
    create_session(ctx.db, "shape-holder", ctx.device.user_id)

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: "shape-holder",
        origin: "user:carla",
        prompt: "shape",
        due_at: System.system_time(:millisecond) + 60_000
      })

    work =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        principal: {:user, ctx.device.user_id},
        params: %{title: "Shape parent"}
      })

    artifact =
      Tightbeam.Artifacts.record(ctx.db, %{
        principal: {:session, "shape-holder"},
        session_key: "shape-holder",
        params: %{
          kind: "report",
          title: "Shape",
          origin_path: "reports/shape.md",
          work_item_id: work.id
        }
      })

    wake_row = Tightbeam.StateResources.query_wake(ctx.db, wake.wake_id)
    artifact_row = Tightbeam.StateResources.query_artifact(ctx.db, artifact.artifact_id)

    for {resource, serializer, row, internal_key, public_key} <- [
          {"wakes", :wake, wake_row, :owner_user_id, "ownerUserId"},
          {"artifacts", :artifact, artifact_row, :produced_by_assignment_id,
           "producedByAssignmentId"}
        ] do
      assert Map.has_key?(row, internal_key)
      public = apply(Tightbeam.StateResources, serializer, [row])
      refute Map.has_key?(public, public_key)
      assert apply(Tightbeam.StateResources, serializer, [public]) == public

      for malformed <- [Map.put(public, public_key, "not-wire"), Map.delete(public, "rowVersion")] do
        assert_raise ArgumentError, fn ->
          apply(Tightbeam.StateResources, serializer, [malformed])
        end

        assert_raise ArgumentError, fn ->
          Tightbeam.StateResources.encode_item(resource, malformed, %{})
        end
      end
    end

    assert Tightbeam.StateResources.query_wake(ctx.db, wake.wake_id) == wake_row
    assert Tightbeam.StateResources.query_artifact(ctx.db, artifact.artifact_id) == artifact_row
  end

  test "remaining core resources preserve ordered bytes and projection refusal", ctx do
    create_session(ctx.db, "core-positive", ctx.device.user_id)

    catalog = %{
      {"testhost", "claude"} => [
        %{family: "fable", context: nil, efforts: ["medium"], provider: :anthropic}
      ]
    }

    opts = ctx.opts ++ [model_catalog: catalog]

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: "core-positive",
        origin: "user:carla",
        prompt: "synthetic",
        due_at: System.system_time(:millisecond) + 60_000,
        creator_session_key: "core-positive"
      })

    {:ok, seq} =
      Tightbeam.Ledger.enqueue(ctx.db, %{
        session_key: "core-positive",
        message_id: "core-positive-message",
        origin: "user:carla",
        prompt: "synthetic"
      })

    item =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        principal: {:user, ctx.device.user_id},
        params: %{title: "Artifact parent"}
      })

    artifact =
      Tightbeam.Artifacts.record(ctx.db, %{
        principal: {:session, "core-positive"},
        session_key: "core-positive",
        params: %{
          kind: "report",
          title: "Synthetic",
          origin_path: "reports/synthetic.md",
          work_item_id: item.id
        }
      })

    {:ok, true, _} =
      Tightbeam.ReadMarkers.set(ctx.db, ctx.device.user_id, "core-positive", "cursor")

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO decision_requests
          (id, kind, raiserId, ownerUserId, raisedAt, deadlineAt, statuteName,
           actionKey, question, context, status)
        VALUES ('dr_positive', 'statute', 'user:carla', ?1, ?2, ?3, 'core-positive',
                'read', 'Synthetic?', '{}', 'open')
        """,
        [
          ctx.device.user_id,
          System.system_time(:millisecond),
          System.system_time(:millisecond) + 60_000
        ]
      )

    wake_row =
      Tightbeam.StateResources.query_wake(ctx.db, %{
        key: wake.wake_id,
        principal: %{kind: "user", id: ctx.device.user_id, is_admin: true}
      })

    wake_item = Tightbeam.StateResources.wake(wake_row)
    assert is_binary(Tightbeam.StateResources.encode_item("wakes", wake_item, catalog))

    for {resource, path, key, value} <- [
          {"wakes", "/api/wakes/#{wake.wake_id}", "wakeId", wake.wake_id},
          {"turns", "/api/turns/#{seq}", "seq", seq},
          {"sessions", "/api/sessions/core-positive", "sessionKey", "core-positive"},
          {"artifacts", "/api/artifacts/#{artifact.artifact_id}", "artifactId",
           artifact.artifact_id},
          {"read markers", "/api/read-markers/core-positive", "scopeKey", "core-positive"},
          {"decision requests", "/api/decision-requests/dr_positive", "id", "dr_positive"}
        ] do
      response =
        conn(:get, path)
        |> put_req_header("authorization", "Bearer #{ctx.device.token}")
        |> Router.call(Router.init(opts))

      assert response.status == 200, "#{path}: #{response.resp_body}"

      assert %{"schemaVersion" => 1, "resource" => ^resource, "item" => public} =
               JSON.decode!(response.resp_body)

      assert public[key] == value
      assert is_integer(public["rowVersion"])
      bytes = Tightbeam.StateResources.encode_item(resource, public, catalog)

      assert response.resp_body ==
               ~s({"schemaVersion":1,"resource":#{JSON.encode!(resource)},"item":#{bytes}})

      assert get_resp_header(response, "cache-control") == ["no-store"]

      for failure_stage <- [:schema, :serializer, :encoder, :envelope] do
        failing =
          opts ++
            [
              core_detail_probe: fn actual_resource, stage ->
                assert actual_resource == resource

                if stage == failure_stage,
                  do: raise(ArgumentError, "synthetic projection failure")

                :ok
              end
            ]

        refused =
          conn(:get, path)
          |> put_req_header("authorization", "Bearer #{ctx.device.token}")
          |> Router.call(Router.init(failing))

        assert refused.status == 500

        assert JSON.decode!(refused.resp_body) == %{
                 "schemaVersion" => 1,
                 "resource" => resource,
                 "error" => %{"code" => "projection_invalid"}
               }

        assert get_resp_header(refused, "cache-control") == ["no-store"]
      end
    end
  end

  test "core detail inventory rejects malformed requests before lookup and keeps missing envelopes",
       ctx do
    inventory = [
      {"work-items", "work items", "missing"},
      {"assignments", "assignments", "missing"},
      {"wakes", "wakes", "missing"},
      {"turns", "turns", "9223372036854775807"},
      {"decision-requests", "decision requests", "missing"},
      {"sessions", "sessions", "missing"},
      {"devices", "devices", "missing"},
      {"artifacts", "artifacts", "missing"},
      {"read-markers", "read markers", "missing"}
    ]

    opts = ctx.opts ++ [model_catalog: %{}]
    guarded = opts ++ [core_detail_probe: fn _, _ -> flunk("invalid request reached lookup") end]

    request = fn path, token, options ->
      conn(:get, path)
      |> put_req_header("authorization", "Bearer " <> token)
      |> Router.call(Router.init(options))
    end

    for {path, resource, key} <- inventory do
      url = "/api/#{path}/#{key}"
      missing = request.(url, ctx.device.token, opts)
      assert missing.status == 404

      assert JSON.decode!(missing.resp_body) ==
               %{
                 "schemaVersion" => 1,
                 "resource" => resource,
                 "error" => %{"code" => "not_found"}
               }

      assert get_resp_header(missing, "cache-control") == ["no-store"]

      observer_read? = resource in ["sessions", "read markers"]

      {invalid_bearer_status, invalid_bearer_code} =
        if observer_read?,
          do: {400, "malformed_query"},
          else: {401, "auth_failed"}

      {repeated_as_user_status, repeated_as_user_code} =
        if observer_read?, do: {404, "not_found"}, else: {400, "invalid_as_user"}

      for {query, token, status, code, request_options} <- [
            {"?bad=%ZZ", "invalid", invalid_bearer_status, invalid_bearer_code, guarded},
            {"?bad=%ZZ", ctx.device.token, 400, "malformed_query", guarded},
            {"?filter=unknown", ctx.device.token, 400, "invalid_filter", guarded},
            {"?asUser=carla&asUser=other", "tbc_test", repeated_as_user_status,
             repeated_as_user_code, if(observer_read?, do: opts, else: guarded)}
          ] do
        refusal = request.(url <> query, token, request_options)
        assert refusal.status == status
        assert JSON.decode!(refusal.resp_body)["error"]["code"] == code
      end
    end

    for key <- ["0", "-1", "01", "1x", "9223372036854775808"] do
      refusal = request.("/api/turns/" <> key, ctx.device.token, guarded)
      assert refusal.status == 404
      assert JSON.decode!(refusal.resp_body)["error"]["code"] == "not_found"
    end
  end

  test "obsolete delivery commands follow ordinary unknown-verb refusal", ctx do
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    for verb <-
          ~w(delivery-responsibility-get work-item-delivery-scope-set delivery-scope-owner-set) do
      refute Map.has_key?(handlers, verb)

      response =
        dispatch_cli(ctx, "tbc_test", %{
          verb: verb,
          asUser: ctx.device.user_id,
          params: %{workItemId: "wi_absent"}
        })

      assert response.status == 400

      assert JSON.decode!(response.resp_body) == %{
               "error" => %{"code" => "invalid_message", "message" => "verb not allowed: #{verb}"}
             }
    end
  end

  test "server and CLI agree on agent dispatch verbs", ctx do
    attributes = Router.__info__(:attributes)
    agent_verbs = attributes |> Keyword.fetch!(:agent_verbs) |> List.flatten()
    read_marker_verbs = attributes |> Keyword.fetch!(:read_marker_verbs) |> List.flatten()

    # The router handles Chat's post separately from the allowlist.
    server_verbs = MapSet.new(agent_verbs ++ read_marker_verbs ++ ["post"])

    handler_verbs =
      Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
      |> Map.keys()
      |> MapSet.new()

    # Chat and attachment clients use the first four verbs. The rest are
    # gateway operations outside the CLI surface, which the CLI parser tests pin.
    http_only_verbs =
      MapSet.new(~w(
        post read-marker-set read-marker-clear assess_attachments
        approve-device artifact-get critical deny-device kungfu-scaffold promote-user
        revoke-device revoke-waiver role-create role-list role-rm rule waive withdraw work-item-list
      ))

    cli_verbs =
      Path.expand("fixtures/cli_dispatch_contract.json", __DIR__)
      |> File.read!()
      |> JSON.decode!()
      |> Map.keys()
      |> MapSet.new()

    assert_same_verbs(cli_verbs, cli_dispatch_verbs(), "CLI fixtures", "CLI source")

    assert_same_verbs(
      server_verbs,
      MapSet.union(cli_verbs, http_only_verbs),
      "HTTP router",
      "CLI plus HTTP-only verbs"
    )

    assert MapSet.disjoint?(cli_verbs, http_only_verbs)

    assert_same_verbs(
      server_verbs,
      MapSet.delete(handler_verbs, "clear-stranded"),
      "HTTP router",
      "Gateway handlers (excluding terminal-only clear-stranded)"
    )
  end

  test "holder prod report reaches the real handler through agent dispatch", ctx do
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    response =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "holder-prod-report",
        asProcess: "report-test",
        params: %{since: 1000, until: 2000}
      })

    assert response.status == 200

    assert %{"result" => %{"since" => 1000, "until" => 2000, "prods" => []}} =
             JSON.decode!(response.resp_body)
  end

  # Declared once: a verb added to the allow-list after the wire command description
  # existed must be described there, and strict. The earlier verbs are frozen by
  # hash, so the list cannot grow; a verb removed from the router simply drops out.
  @verbs_before_description_sha256 "c47204fe2ea5a5ba0d87c7997da6a22de912f3f52bbe41eff127a58ca27fba79"

  test "every verb added after the description existed is described and strict" do
    attributes = Router.__info__(:attributes)

    allowed =
      (persisted_list(attributes, :agent_verbs) ++ persisted_list(attributes, :read_marker_verbs))
      |> Enum.uniq()

    frozen = File.read!(Path.expand("fixtures/wire_verbs_before_description.json", __DIR__))

    assert Base.encode16(:crypto.hash(:sha256, frozen), case: :lower) ==
             @verbs_before_description_sha256,
           "the verbs that predate the description are frozen; describe a new verb instead"

    assert new_verb_violations(allowed, JSON.decode!(frozen), CommandContract.commands()) == []
  end

  defp new_verb_violations(allowed, frozen, commands) do
    (allowed -- frozen)
    |> Enum.sort()
    |> Enum.flat_map(fn verb ->
      case Map.fetch(commands, verb) do
        :error ->
          [{verb, "describe it in priv/wire_commands.json"}]

        {:ok, %{strict: false}} ->
          [{verb, ~s(new verbs are strict from birth: set "strict": true)}]

        {:ok, %{strict: true}} ->
          []
      end
    end)
  end

  test "each described wire command matches the router, handler table and CLI fixture", ctx do
    attributes = Router.__info__(:attributes)
    agent_verbs = persisted_list(attributes, :agent_verbs)
    read_marker_verbs = persisted_list(attributes, :read_marker_verbs)

    untargeted =
      persisted_list(attributes, :non_target_verbs) ++ persisted_list(attributes, :people_verbs)

    param_keys = persisted_map(attributes, :param_keys)
    aliases = persisted_map(attributes, :param_aliases)
    substrate_only = persisted_map(attributes, :substrate_only_params)
    effects = Gateway.handler_effects(%{db: ctx.db, base_dir: ctx.base_dir})
    fixture_verbs = cli_dispatch_fixture() |> Map.keys()

    commands = CommandContract.commands()
    assert map_size(commands) > 0

    for {verb, command} <- commands do
      assert :session in command.callers == verb in agent_verbs,
             "#{verb}: session callers disagree with the router allow-list"

      assert :organization in command.callers == verb in (agent_verbs ++ read_marker_verbs),
             "#{verb}: organization callers disagree with the router allow-list"

      assert :device in command.callers == verb in read_marker_verbs,
             "#{verb}: device callers disagree with the router allow-list"

      assert command.target == :none == verb in untargeted,
             "#{verb}: target disagrees with the router's untargeted verbs"

      described_keys =
        command.params |> Map.values() |> MapSet.new(&CommandContract.router_key(&1.wire))

      assert MapSet.new(Map.keys(Map.fetch!(param_keys, verb))) == described_keys,
             "#{verb}: parameters disagree with the router's parameter keys"

      for param <- Map.values(command.params) do
        router_atom =
          Map.fetch!(param_keys, verb) |> Map.fetch!(CommandContract.router_key(param.wire))

        handler = aliases |> Map.get(verb, %{}) |> Map.get(router_atom, router_atom)

        assert handler == param.handler, "#{verb}.#{param.wire}: handler key disagrees"

        assert router_atom in Map.get(substrate_only, verb, []) == param.substrate_only,
               "#{verb}.#{param.wire}: substrate-only disagrees"
      end

      assert Map.fetch!(effects, verb) == command.effects,
             "#{verb}: effects disagree with the gateway handler table"

      assert command.surface == :cli == verb in fixture_verbs,
             "#{verb}: surface disagrees with the CLI dispatch fixture"
    end
  end

  test "each described wire command round-trips through agent dispatch as described", ctx do
    parent = self()
    session = create_session(ctx.db, "described-command-caller", ctx.device.user_id)

    for {verb, command} <- CommandContract.commands() do
      # Targeted commands bring their own round trip when the first one is described.
      assert command.target == :none, "#{verb}: extend this round trip for typed targets"

      handlers =
        Map.put(ctx.opts[:handlers], verb, fn call ->
          send(parent, {:described_call, call.verb, call.params})
          %{}
        end)

      ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

      for {params, expected} <- described_param_choices(command) do
        response = dispatch_cli(ctx, session.cli_token, %{verb: verb, params: params})
        assert response.status == 200, "#{verb} #{inspect(params)}: #{response.resp_body}"
        assert_receive {:described_call, ^verb, ^expected}

        if :organization in command.callers do
          response =
            dispatch_cli(ctx, "tbc_test", %{verb: verb, asProcess: "contract", params: params})

          assert response.status == 200, "#{verb} as process: #{response.resp_body}"
          assert_receive {:described_call, ^verb, ^expected}
        end

        response =
          dispatch_cli(ctx, session.cli_token, %{
            verb: verb,
            sessionKey: session.session_key,
            params: params
          })

        assert response.status == 400
        assert JSON.decode!(response.resp_body)["error"]["message"] =~ "takes no typed target"

        unless :device in command.callers do
          response = dispatch_cli(ctx, ctx.device.token, %{verb: verb, params: params})
          assert response.status == 401
        end

        refute_receive {:described_call, _, _}
      end

      # A parameter the verb does not know: a lenient verb keeps it and counts it,
      # logging its name but never its value; a strict verb refuses it.
      {params, expected} = hd(described_param_choices(command))
      sent = Map.put(params, "notADescribedParam", "unlogged-value")
      before = Map.get(UnknownParams.counts(), verb, 0)

      {response, log} =
        ExUnit.CaptureLog.with_log(fn ->
          dispatch_cli(ctx, session.cli_token, %{verb: verb, params: sent})
        end)

      if command.strict do
        assert response.status == 400
        assert JSON.decode!(response.resp_body)["error"]["code"] == "unknown_params"
        refute_receive {:described_call, _, _}
      else
        assert response.status == 200, response.resp_body
        expected = Map.put(expected, "notADescribedParam", "unlogged-value")
        assert_receive {:described_call, ^verb, ^expected}
        assert UnknownParams.counts()[verb] == before + 1
      end

      refute log =~ "unlogged-value"
    end
  end

  test "the two dedicated Chat paths keep an unexpected parameter and report it", ctx do
    # Both paths read keys by exact spelling, so an underscored spelling of a known
    # key is ignored, and reported, like any other unexpected key.
    parent = self()
    session = create_session(ctx.db, "chat-report-target", ctx.device.user_id)

    handlers =
      ctx.opts[:handlers]
      |> Map.put("post", fn call ->
        send(parent, {:chat_call, call.verb, call.params})
        %{}
      end)
      |> Map.put("assess_attachments", fn call ->
        send(parent, {:chat_call, call.verb, call.params})
        %{"attachments" => []}
      end)

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    for {verb, params} <- [
          {"post",
           %{"deviceId" => ctx.device.device_id, "content" => "hello", "attachments" => []}},
          {"assess_attachments", %{"assetIds" => ["asset-1"]}}
        ] do
      send_chat = fn client_message_id, extra ->
        dispatch_cli(ctx, "tbc_test", %{
          verb: verb,
          asUser: ctx.device.user_id,
          sessionKey: session.session_key,
          params: params |> Map.put("clientMessageId", client_message_id) |> Map.merge(extra)
        })
      end

      plain = send_chat.("c_plain_#{verb}", %{})
      assert_receive {:chat_call, ^verb, plain_params}
      before = Map.get(UnknownParams.counts(), verb, 0)

      {reported, log} =
        ExUnit.CaptureLog.with_log(fn ->
          send_chat.("c_extra_#{verb}", %{
            "notAChatParam" => "unlogged-value",
            "client_message_id" => "c_unlogged_shadow"
          })
        end)

      assert_receive {:chat_call, ^verb, reported_params}

      assert {reported.status, JSON.decode!(reported.resp_body)} ==
               {plain.status, JSON.decode!(plain.resp_body)}

      assert Map.delete(reported_params, :client_message_id) ==
               Map.delete(plain_params, :client_message_id)

      assert UnknownParams.counts()[verb] == before + 1
      assert reported_params.client_message_id == "c_extra_#{verb}"
      assert log =~ ~s(verb=#{verb} keys="client_message_id","notAChatParam")
      refute log =~ "unlogged-value"
      refute log =~ "c_unlogged_shadow"
    end
  end

  # One parameter map per exactlyOne choice, each with every required parameter,
  # paired with the handler map the router should deliver.
  defp described_param_choices(command) do
    callable = command.params |> Map.values() |> Enum.reject(& &1.substrate_only)
    required = Enum.filter(callable, & &1.required)

    choices =
      Enum.reduce(command.exactly_one, [[]], fn group, acc ->
        for chosen <- acc, wire <- group, do: [Map.fetch!(command.params, wire) | chosen]
      end)

    for chosen <- choices do
      sent = Map.new(required ++ chosen, &{&1.wire, described_sample(&1.type)})
      {sent, Map.new(required ++ chosen, &{&1.handler, described_sample(&1.type)})}
    end
  end

  defp described_sample(:string), do: "fixture"
  defp described_sample(:boolean), do: true
  defp described_sample(:integer), do: 1
  defp described_sample(:object), do: %{"fixture" => true}
  defp described_sample(:array), do: ["fixture"]

  defp persisted_list(attributes, name), do: attributes |> Keyword.fetch!(name) |> List.flatten()

  defp persisted_map(attributes, name) do
    case Keyword.fetch!(attributes, name) do
      [map] when is_map(map) -> map
      map when is_map(map) -> map
    end
  end

  defp cli_dispatch_fixture do
    Path.expand("fixtures/cli_dispatch_contract.json", __DIR__)
    |> File.read!()
    |> JSON.decode!()
  end

  defp cli_dispatch_verbs do
    dispatch = cli_source("dispatch.rs")
    args = cli_source("args.rs")

    # request/4 is the CLI's wire request builder. PeopleMessage and
    # ToplineMutation forward verbs selected by the parser instead.
    literal_requests =
      Regex.scan(~r/(?<![.\w])request\(\s*[^,]+,\s*"([\w-]+)"/, dispatch, capture: :all_but_first)
      |> List.flatten()

    forwarded_groups =
      Regex.scan(~r/\bverb @ \(([^)]+)\)\s*=>/, args, capture: :all_but_first)
      |> Enum.flat_map(fn [group] ->
        Regex.scan(~r/"([\w-]+)"/, group, capture: :all_but_first) |> List.flatten()
      end)

    forwarded_literals =
      Regex.scan(~r/\bverb:\s*"([\w-]+)"\.to_owned\(\)/, args, capture: :all_but_first)
      |> List.flatten()

    # The CLI parses and sends described commands straight from the description.
    described = for {verb, %{surface: :cli}} <- CommandContract.commands(), do: verb

    MapSet.new(literal_requests ++ forwarded_groups ++ forwarded_literals ++ described)
  end

  defp cli_source(file) do
    Path.expand("../cli/src/#{file}", __DIR__)
    |> File.read!()
    |> String.split("#[cfg(test)]\nmod ", parts: 2)
    |> hd()
  end

  defp assert_same_verbs(left, right, left_name, right_name) do
    only_left = left |> MapSet.difference(right) |> Enum.sort()
    only_right = right |> MapSet.difference(left) |> Enum.sort()

    assert left == right,
           "Only in #{left_name}: #{inspect(only_left)}\n" <>
             "Only in #{right_name}: #{inspect(only_right)}"
  end

  test "people messaging defaults off before storage and refuses both agent and relay verbs",
       ctx do
    session = create_session(ctx.db, "people-disabled", ctx.device.user_id)
    Application.put_env(:tightbeam, :people_message_relay_session, session.session_key)
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT name FROM sqlite_master WHERE name GLOB 'people_*'")

    verbs =
      ~w(people-send people-update people-reply people-withdraw people-status people-collect people-report people-event people-lookup people-wait)

    for verb <- verbs do
      response = dispatch_cli(ctx, session.cli_token, %{verb: verb})
      assert response.status == 403

      assert %{"error" => %{"code" => "people_messaging_not_enabled"}} =
               JSON.decode!(response.resp_body)
    end

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT name FROM sqlite_master WHERE name GLOB 'people_*'")
  end

  @tag people_messaging: true
  test "people messaging uses the authenticated session and preserves relay acknowledgments",
       ctx do
    sender = create_session(ctx.db, "people-sender", ctx.device.user_id)
    relay = create_session(ctx.db, "people-relay", ctx.device.user_id)
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}
    previous = Application.fetch_env(:tightbeam, :people_message_relay_session)
    Application.put_env(:tightbeam, :people_message_relay_session, relay.session_key)

    on_exit(fn ->
      case previous do
        {:ok, session} -> Application.put_env(:tightbeam, :people_message_relay_session, session)
        :error -> Application.delete_env(:tightbeam, :people_message_relay_session)
      end
    end)

    work = "wi-people-wire"

    {:ok, []} =
      DB.query(
        ctx.db,
        """
        INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt)
        VALUES(?1,'Fixture work',?2,?2,1)
        """,
        [work, ctx.device.user_id]
      )

    response =
      dispatch_cli(ctx, sender.cli_token, %{
        verb: "people-send",
        params: %{title: "News", body: "Message", work_item_id: work}
      })

    assert response.status == 200

    assert %{"result" => %{"relay_configured" => true, "record" => record}} =
             JSON.decode!(response.resp_body)

    assert record["sender_session"] == sender.session_key
    assert record["addresses"] == ["user:" <> ctx.device.user_id]

    assert dispatch_cli(ctx, sender.cli_token, %{verb: "people-collect"}).status == 403
    assert dispatch_cli(ctx, relay.cli_token, %{verb: "people-collect"}).status == 200

    wait = %{verb: "people-wait", params: %{timeout_ms: 0}}
    assert dispatch_cli(ctx, sender.cli_token, wait).status == 403
    response = dispatch_cli(ctx, relay.cli_token, wait)
    assert response.status == 200
    assert %{"result" => %{"records" => [^record]}} = JSON.decode!(response.resp_body)

    report = %{
      verb: "people-report",
      params: %{
        id: record["id"],
        outcomes: [
          %{address: hd(record["addresses"]), status: "reached"}
        ],
        server_id: "service",
        remote_conversation_id: "conversation",
        remote_revision: 1
      }
    }

    assert %{"result" => %{"accepted" => true, "duplicate" => false}} =
             dispatch_cli(ctx, relay.cli_token, report).resp_body |> JSON.decode!()

    assert %{"result" => %{"accepted" => true, "duplicate" => true}} =
             dispatch_cli(ctx, relay.cli_token, report).resp_body |> JSON.decode!()
  end

  test "existing sentinel unsubscribe remains available through agent dispatch", ctx do
    session = create_session(ctx.db, "sentinel-unsubscribe-wire", ctx.device.user_id)
    subscription_id = "sub_router_allowlist"

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO sentinel_subscriptions(subscriptionId,sessionKey,event,filter,createdAt) VALUES(?1,?2,?3,?4,?5)",
               [subscription_id, session.session_key, "example/event", "[]", 1]
             )

    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    response =
      dispatch_cli(ctx, session.cli_token, %{
        verb: "sentinel-unsubscribe",
        params: %{subscriptionId: subscription_id}
      })

    assert response.status == 200, response.resp_body
    assert JSON.decode!(response.resp_body)["result"] == %{"unsubscribed" => subscription_id}
  end

  test "fact producer verbs cross agent dispatch for sessions, users and processes", ctx do
    session = create_session(ctx.db, "fact-wire-reader", ctx.device.user_id)
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    for kind <- ["acme.done", "other.done"] do
      Wakes.schedule(ctx.db, %{
        session_key: session.session_key,
        origin: "user:#{ctx.device.user_id}",
        prompt: "Read the result",
        due_at: System.system_time(:millisecond) + 60_000,
        condition_kind: kind,
        condition_scope: "job-7"
      })
    end

    for {name, bearer, identity} <- [
          {"session", session.cli_token, %{}},
          {"user", "tbc_test", %{asUser: ctx.device.user_id}},
          {"process", "tbc_test", %{asProcess: "fact-feed"}}
        ] do
      request = fn verb, params ->
        dispatch_cli(ctx, bearer, Map.merge(identity, %{verb: verb, params: params}))
      end

      producer = "feed-#{name}"

      claim =
        request.("fact-producer-claim", %{
          producer: producer,
          kinds: ["acme.done"],
          liveForMs: 60_000
        })

      assert claim.status == 200, claim.resp_body

      assert %{"producer" => ^producer, "kinds" => ["acme.done"], "liveUntil" => until} =
               JSON.decode!(claim.resp_body)["result"]

      assert until > System.system_time(:millisecond)

      listed = request.("fact-producers", %{})
      assert listed.status == 200, listed.resp_body
      producers = JSON.decode!(listed.resp_body)["result"]["producers"]

      assert Enum.find(producers, &(&1["producer"] == producer)) == %{
               "producer" => producer,
               "kinds" => ["acme.done"],
               "liveUntil" => until,
               "live" => true
             }

      demand = request.("fact-demand", %{kindPrefixes: ["acme."]})
      assert demand.status == 200, demand.resp_body

      assert JSON.decode!(demand.resp_body)["result"] == %{
               "demand" => [%{"kind" => "acme.done", "scope" => "job-7"}]
             }
    end
  end

  test "other health review and evidence cross agent dispatch with their existing authorization",
       ctx do
    owner = ctx.device.user_id
    source = create_session(ctx.db, "health-wire-source", owner)
    stranger = create_session(ctx.db, "health-wire-stranger", owner)
    Roles.create!(ctx.db, "coder:health-wire-source", owner, source.session_key)
    Roles.create!(ctx.db, "coder:health-wire-stranger", owner, stranger.session_key)
    at = System.system_time(:millisecond)

    assert {:opened, incident} =
             HarnessHealth.observe_other(ctx.db, %{
               harness: "claude",
               host: "testhost",
               source_session_key: source.session_key,
               principal: {:session, source.session_key},
               description: "unclassified transport failure",
               evidence_mode: "exact_error",
               observed_state: "provider connection unavailable",
               exact_observed_error: "transport reset by peer",
               exact_probe: "provider health probe",
               recovery_condition: "a normal provider turn completes",
               not_known_class_reason: "neither authentication nor quota failure",
               observed_at: at,
               accepted_at: at,
               valid_until: at + 500,
               world_status: "UNKNOWN",
               redaction_confirmed: true,
               idempotency_key: "health-wire-observation"
             })

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, Gateway.handlers(%{db: ctx.db}))}

    evidence = %{
      verb: "harness-health-evidence-other",
      as: "coder:health-wire-source",
      params: %{incidentId: incident.id}
    }

    review = %{
      verb: "harness-health-review-other",
      as: "coder:health-wire-source",
      params: %{
        incidentId: incident.id,
        outcome: "confirmed_other",
        cause: "the observed failure has no named class",
        idempotencyKey: "health-wire-review"
      }
    }

    for body <- [evidence, review] do
      accepted =
        dispatch_cli(ctx, stranger.cli_token, %{body | as: "coder:health-wire-stranger"})

      assert accepted.status == 200, accepted.resp_body
    end

    read = dispatch_cli(ctx, source.cli_token, evidence)
    assert read.status == 200
    assert JSON.decode!(read.resp_body)["result"]["evidence"]["incident"]["id"] == incident.id

    missing =
      dispatch_cli(ctx, source.cli_token, %{evidence | params: %{incidentId: "hh_missing"}})

    assert missing.status == 400
    assert JSON.decode!(missing.resp_body)["error"]["code"] == "evidence_not_found"

    reviewed = dispatch_cli(ctx, stranger.cli_token, %{review | as: "coder:health-wire-stranger"})
    assert reviewed.status == 200
    assert JSON.decode!(reviewed.resp_body)["result"]["review"]["outcome"] == "confirmed_other"
  end

  test "repair-assignment crosses the agent wire across owners with no-incident refusal and replay",
       ctx do
    owner = ctx.device.user_id
    holder = create_session(ctx.db, "repair-wire-holder", owner)

    assignment =
      Assignments.__handle__(ctx.db, "assign", %{
        principal: {:user, owner},
        session_key: holder.session_key,
        target_role: nil,
        role_fallback: false,
        supervision_interval_ms: 1_000,
        params: %{subject: "repair wire", work_item_id: nil}
      })

    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    request = %{
      verb: "repair-assignment",
      asUser: owner,
      params: %{
        assignmentId: assignment.id,
        action: "restart",
        idempotencyKey: "repair-wire-no-incident"
      }
    }

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignment_repair_attempts WHERE assignmentId=?1",
               [assignment.id]
             )

    cross_owner =
      request
      |> Map.put(:asUser, "not-the-opener")
      |> put_in([:params, :idempotencyKey], "repair-wire-cross-owner")
      |> then(&dispatch_cli(ctx, "tbc_test", &1))

    assert cross_owner.status == 400
    assert JSON.decode!(cross_owner.resp_body)["error"]["code"] == "no_open_incident"

    assert {:ok, [["user:not-the-opener"]]} =
             DB.query(
               ctx.db,
               "SELECT principal FROM assignment_repair_attempts WHERE assignmentId=?1",
               [assignment.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignment_repair_attempts WHERE assignmentId=?1",
               [assignment.id]
             )

    refused = dispatch_cli(ctx, "tbc_test", request)
    assert refused.status == 400

    assert JSON.decode!(refused.resp_body) == %{
             "error" => %{
               "code" => "no_open_incident",
               "message" =>
                 "no open harness incident covers this assignment; use relaunch only for a holder with no turn"
             }
           }

    replay = dispatch_cli(ctx, "tbc_test", request)
    assert replay.status == 400
    assert JSON.decode!(replay.resp_body) == JSON.decode!(refused.resp_body)

    assert {:ok, [[2]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM assignment_repair_attempts WHERE assignmentId=?1",
               [assignment.id]
             )

    for {token, selector, principal} <- [
          {holder.cli_token, %{}, "session:" <> holder.session_key},
          {"tbc_test", %{asProcess: "automation"}, "process:automation"}
        ] do
      own_request =
        request
        |> Map.delete(:asUser)
        |> Map.merge(selector)
        |> put_in([:params, :idempotencyKey], "repair-" <> principal)

      own_response = dispatch_cli(ctx, token, own_request)
      assert own_response.status == 400
      assert JSON.decode!(own_response.resp_body)["error"]["code"] == "no_open_incident"

      assert {:ok, [[^principal]]} =
               DB.query(
                 ctx.db,
                 "SELECT principal FROM assignment_repair_attempts WHERE assignmentId=?1 AND principal=?2",
                 [assignment.id, principal]
               )
    end

    assert {:ok, [["open", nil]]} =
             DB.query(ctx.db, "SELECT state,outcome FROM assignments WHERE id=?1", [assignment.id])
  end

  test "an inline memento escalation rolls back completion and requests a ruling", ctx do
    owner = ctx.device.user_id
    {ctx, holder} = memento_ruling_fixture(ctx)

    assigned =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "assign",
        asUser: owner,
        sessionKey: holder.session_key,
        params: %{subject: "Record evidence"}
      })

    assert assigned.status == 200, assigned.resp_body
    id = JSON.decode!(assigned.resp_body)["result"]["id"]

    completion = %{
      verb: "attest",
      params: %{
        assignmentId: id,
        kind: "completion",
        note: "Evidence recorded",
        mementos: [
          %{name: "example/receipt", value: "first"},
          %{name: "example/guarded", value: "second"}
        ]
      }
    }

    pending = dispatch_cli(ctx, holder.cli_token, completion)
    assert pending.status == 202, pending.resp_body

    assert %{"decisionPending" => %{"code" => "decision_pending", "decisionRequestId" => request}} =
             JSON.decode!(pending.resp_body)

    assert {:ok, [["open", ^id]]} =
             DB.query(
               ctx.db,
               "SELECT status,assignmentId FROM decision_requests WHERE id=?1 AND statuteName=?2",
               [request, "guarded-memento-needs-a-ruling"]
             )

    assert {:ok, [["open"]]} = DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [id])
    assert {:ok, []} = DB.query(ctx.db, "SELECT id FROM attests WHERE assignmentId=?1", [id])
    assert {:ok, []} = DB.query(ctx.db, "SELECT id FROM memento_history")

    retry = dispatch_cli(ctx, holder.cli_token, completion)
    assert retry.status == 202
    assert JSON.decode!(retry.resp_body) == JSON.decode!(pending.resp_body)

    ruling =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "rule",
        asUser: owner,
        params: %{request: request, decision: "allow"}
      })

    assert ruling.status == 200, ruling.resp_body

    start_supervised!({Hub, name: Hub})

    :ok =
      Hub.register(Hub, self(), %{mode: :filtered, db: ctx.db, user_id: owner, is_admin: true})

    :ok =
      Hub.subscribe(Hub, self(), "memento-consumption", %{
        "classes" => ["decision_request.consumed"]
      })

    :ok =
      DB.execute(ctx.db, """
      CREATE TRIGGER refuse_fixture_memento BEFORE INSERT ON memento_history
      WHEN NEW.name = 'example/guarded'
      BEGIN SELECT RAISE(ABORT, 'fixture write failure'); END
      """)

    failed = dispatch_cli(ctx, holder.cli_token, completion)
    assert failed.status == 500, failed.resp_body

    assert {:ok, [["ruled"]]} =
             DB.query(ctx.db, "SELECT status FROM decision_requests WHERE id=?1", [request])

    assert {:ok, [["open"]]} = DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [id])
    assert {:ok, []} = DB.query(ctx.db, "SELECT id FROM attests WHERE assignmentId=?1", [id])
    assert {:ok, []} = DB.query(ctx.db, "SELECT id FROM memento_history")
    refute_receive {:firehose_notice, _}
    refute Enum.any?(Wakes.list_pending(ctx.db), &(&1.prompt == "Memento approval consumed"))

    :ok = DB.execute(ctx.db, "DROP TRIGGER refuse_fixture_memento")

    completed = dispatch_cli(ctx, holder.cli_token, completion)
    assert completed.status == 200, completed.resp_body
    attest = JSON.decode!(completed.resp_body)["result"]["attest"]["id"]

    assert {:ok, [["closed"]]} =
             DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [id])

    assert Tightbeam.Mementos.current(ctx.db, "attest", attest) == %{
             "example/receipt" => ["first"],
             "example/guarded" => ["second"]
           }

    assert_receive {:firehose_notice, consumed}
    assert consumed["class"] == "decision_request.consumed"
    assert consumed["refs"] == %{"decisionRequestId" => request}
    assert consumed["payload"]["status"] == "consumed"
    Hub.delivered(Hub, self())
    refute_receive {:firehose_notice, _}

    assert [notice] =
             Enum.filter(Wakes.list_pending(ctx.db), &(&1.prompt == "Memento approval consumed"))

    assert [event] =
             Enum.filter(EventLog.lifecycle_events(ctx.db), fn event ->
               event.kind == "rule_notice" and event.subject == notice.wake_id
             end)

    assert %{
             "edge" => "row-commit",
             "cause" => %{
               "domain" => "decision_request",
               "row_id" => ^request,
               "field" => %{"name" => "status", "old" => "ruled", "new" => "consumed"}
             }
           } = JSON.decode!(event.detail)
  end

  test "standalone memento-set uses one ruling and stores the approved value", ctx do
    owner = ctx.device.user_id
    {ctx, holder} = memento_ruling_fixture(ctx)

    created =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "work-item-create",
        asUser: owner,
        params: %{title: "Record metadata"}
      })

    assert created.status == 200, created.resp_body
    record = "work_item:" <> JSON.decode!(created.resp_body)["result"]["id"]

    write = %{
      verb: "memento-set",
      params: %{record: record, name: "example/guarded", values: ["approved"]}
    }

    pending = dispatch_cli(ctx, holder.cli_token, write)
    assert pending.status == 202, pending.resp_body

    assert %{"decisionPending" => %{"decisionRequestId" => request}} =
             JSON.decode!(pending.resp_body)

    retry = dispatch_cli(ctx, holder.cli_token, write)
    assert retry.status == 202
    assert JSON.decode!(retry.resp_body) == JSON.decode!(pending.resp_body)
    assert {:ok, []} = DB.query(ctx.db, "SELECT id FROM memento_history")

    ruling =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "rule",
        asUser: owner,
        params: %{request: request, decision: "allow"}
      })

    assert ruling.status == 200, ruling.resp_body

    completed = dispatch_cli(ctx, holder.cli_token, write)
    assert completed.status == 200, completed.resp_body
    read = dispatch_cli(ctx, holder.cli_token, %{verb: "mementos", params: %{record: record}})
    assert read.status == 200, read.resp_body
    assert JSON.decode!(completed.resp_body) == JSON.decode!(read.resp_body)

    assert JSON.decode!(read.resp_body) == %{
             "result" => %{"record" => record, "mementos" => %{"example/guarded" => ["approved"]}}
           }

    assert {:ok, [[^request, "consumed"]]} =
             DB.query(ctx.db, "SELECT id,status FROM decision_requests WHERE kind='statute'")
  end

  test "a refused transactional memento write still emits its elected notice", ctx do
    owner = ctx.device.user_id
    {ctx, holder} = memento_ruling_fixture(ctx)

    created =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "work-item-create",
        asUser: owner,
        params: %{title: "Record metadata"}
      })

    assert created.status == 200, created.resp_body
    record = "work_item:" <> JSON.decode!(created.resp_body)["result"]["id"]

    File.write!(Path.join([ctx.base_dir, "identity", "rules", "memento.toml"]), """
    [[rule]]
    name = "observe-guarded-write"
    verb = "memento-set"
    archetypes = ["*"]
    effect = "notice"
    text = "Observe a guarded write"
    deny_when = [{ fact = "call.has_memento.example/guarded", op = "eq", value = true }]

    [rule.notice]
    target_session = "#{holder.session_key}"
    prompt = "Guarded write observed."

    [[rule]]
    name = "refuse-guarded-write"
    verb = "memento-set"
    archetypes = ["*"]
    text = "Refuse a guarded write"
    deny_when = [{ fact = "call.has_memento.example/guarded", op = "eq", value = true }]
    """)

    handlers = Keyword.fetch!(ctx.opts, :handlers)
    Tightbeam.Rules.load!(ctx.base_dir, Map.keys(handlers), revision: "test-identity-revision")

    for _ <- 1..2 do
      refused =
        dispatch_cli(ctx, holder.cli_token, %{
          verb: "memento-set",
          params: %{record: record, name: "example/guarded", values: ["refused"]}
        })

      assert refused.status in 400..499, refused.resp_body
      assert refused.resp_body =~ "refuse-guarded-write"
      assert {:ok, []} = DB.query(ctx.db, "SELECT id FROM memento_history")
    end

    assert {:ok, [[first, "Guarded write observed."], [second, "Guarded write observed."]]} =
             DB.query(
               ctx.db,
               "SELECT wakeId,prompt FROM wakes WHERE origin='remedy:observe-guarded-write'"
             )

    assert first != second
  end

  # The seam gh#11 named: operator-ask/-rule/-withdraw had a working Escalation
  # implementation, a CLI that sent them, and unit tests that called Escalation
  # DIRECTLY — but the wire router omitted them from @agent_verbs (rejected as
  # "verb not allowed") and the Gateway handler table had no entry (unknown_verb).
  # The unit tests never crossed the router, so the dead seam shipped. This test
  # drives the whole operator lifecycle THROUGH /agent/dispatch against the REAL
  # Gateway handlers, so the allowlist and the handler table must both carry the
  # verbs for it to pass.
  test "agent full-ID read and targetless return cross the wire", ctx do
    owner = ctx.device.user_id
    asker = create_session(ctx.db, "agent-wire-asker", owner, is_built_in: true)
    reader = create_session(ctx.db, "agent-wire-reader", owner, is_built_in: true)

    handlers =
      Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir, wake_scheduler: ctx.scheduler})

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    ask =
      dispatch_cli(ctx, asker.cli_token, %{
        verb: "ask",
        sessionKey: reader.session_key,
        params: %{question: "Need details?"}
      })

    assert ask.status == 200
    id = JSON.decode!(ask.resp_body)["result"]["id"]
    assert is_binary(id)

    detail =
      dispatch_cli(ctx, reader.cli_token, %{verb: "decision-request", params: %{request: id}})

    assert detail.status == 200
    assert JSON.decode!(detail.resp_body)["result"]["decisionRequest"]["id"] == id

    refused =
      dispatch_cli(ctx, reader.cli_token, %{
        verb: "return",
        sessionKey: asker.session_key,
        params: %{request: id, reason: "Missing proof"}
      })

    assert refused.status == 400

    returned =
      dispatch_cli(ctx, reader.cli_token, %{
        verb: "return",
        params: %{request: id, reason: "Missing proof"}
      })

    assert returned.status == 200
    assert JSON.decode!(returned.resp_body)["result"]["status"] == "returned"
  end

  test "operator decision lifecycle crosses the wire router: ask -> list -> rule -> withdraw",
       ctx do
    owner = ctx.device.user_id
    raiser = create_session(ctx.db, "operator-raiser", owner, is_built_in: true)

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.base_dir,
        wake_scheduler: ctx.scheduler
      })

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    # ask — as the raiser session (a session principal, which operator-ask requires)
    ask =
      dispatch_cli(ctx, raiser.cli_token, %{
        verb: "operator-ask",
        params:
          linked_operator_params(ctx, %{
            question: "ship 0.1.8?",
            options: [%{label: "ship"}, %{label: "hold"}]
          })
      })

    assert ask.status == 200
    asked = JSON.decode!(ask.resp_body)["result"]
    assert asked["status"] == "open"
    assert is_binary(dr_id = asked["id"])

    open_detail =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "decision-request",
        asUser: owner,
        params: %{request: dr_id}
      })

    assert open_detail.status == 200
    open_row = JSON.decode!(open_detail.resp_body)["result"]["decisionRequest"]
    assert Enum.sort(Map.keys(open_row)) == Enum.sort(@nonterminal_operator_detail_keys)
    assert is_integer(open_row["rowVersion"]) and open_row["rowVersion"] > 0
    assert open_row["currentRaiserSessionKey"] == raiser.session_key
    assert open_row["currentExpecterSessionKey"] == open_row["expecterSessionKey"]
    refute Map.has_key?(open_row, "ruledViaPrincipal")
    refute Map.has_key?(open_row, "ruledViaSessionState")
    refute Map.has_key?(open_row, "rulingAttribution")

    # list — as the owner over the org transport; the open request appears
    listed =
      dispatch_cli(ctx, "tbc_test", %{verb: "decision-requests", asUser: owner, params: %{}})

    assert listed.status == 200

    ids = JSON.decode!(listed.resp_body)["result"]["decisionRequests"] |> Enum.map(& &1["id"])

    assert dr_id in ids

    # Rule as the owner over the org transport. This path has no presenting session.
    ruled =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "operator-rule",
        asUser: owner,
        params: %{request: dr_id, decision: "ship"}
      })

    assert ruled.status == 200
    ruled_row = JSON.decode!(ruled.resp_body)["result"]
    assert ruled_row["status"] == "ruled"
    assert ruled_row["ruledViaSessionKey"] == nil

    ruled_list =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "decision-requests",
        asUser: owner,
        params: %{status: "ruled"}
      })

    exact =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "decision-request",
        asUser: owner,
        params: %{request: dr_id}
      })

    assert ruled_list.status == 200
    assert exact.status == 200

    [listed_row] = JSON.decode!(ruled_list.resp_body)["result"]["decisionRequests"]
    exact_row = JSON.decode!(exact.resp_body)["result"]["decisionRequest"]

    parity_fields = ~w(
      id kind status question options raiserId raiserSessionKey ownerUserId
      assignmentId raisedAt deadlineAt decision rationale ruledBy
      ruledViaSessionKey ruledAt rulingFactId consumedAt rulingAttribution
    )

    assert exact_row["rowVersion"] > open_row["rowVersion"]
    assert Map.take(listed_row, parity_fields) == Map.take(exact_row, parity_fields)

    assert Map.keys(Map.take(listed_row, parity_fields)) |> Enum.sort() ==
             Enum.sort(parity_fields)

    assert exact_row["context"] == %{
             "note" => nil,
             "supersedes" => nil,
             "project" => "Fixture product",
             "workItemId" => asked["context"]["workItemId"]
           }

    assert is_binary(exact_row["context"]["workItemId"])
    assert is_binary(exact_row["actionKey"])

    assert exact_row["rulingAttribution"] == %{
             "onBehalfOf" => "user:#{owner}",
             "performer" => %{
               "principal" => %{"state" => "known", "value" => "user:#{owner}"},
               "session" => %{"state" => "none"}
             }
           }

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO lifecycle_events (ts, kind, subject, detail) VALUES (?1, 'decision_request_ruled', ?2, NULL)",
               [System.system_time(:millisecond), dr_id]
             )

    refused =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "decision-request",
        asUser: owner,
        params: %{request: dr_id}
      })

    assert refused.status == 500

    assert JSON.decode!(refused.resp_body) == %{
             "error" => %{
               "code" => "decision_request_integrity_invalid",
               "message" => "decision request integrity check failed",
               "requestId" => dr_id
             }
           }

    partial =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "decision-requests",
        asUser: owner,
        params: %{status: "ruled"}
      })

    assert partial.status == 200

    assert JSON.decode!(partial.resp_body)["result"] == %{
             "decisionRequests" => [],
             "partial" => true,
             "omissions" => [%{"requestId" => dr_id, "fields" => ["rulingLifecycleEvent"]}]
           }

    # withdraw — needs an open request, so open a second and withdraw it, closing
    # the fourth verb through the same seam
    ask2 =
      dispatch_cli(ctx, raiser.cli_token, %{
        verb: "operator-ask",
        params:
          linked_operator_params(ctx, %{
            question: "cut 0.1.9?",
            options: [%{label: "cut"}, %{label: "wait"}]
          })
      })

    assert is_binary(dr2 = JSON.decode!(ask2.resp_body)["result"]["id"])

    withdrawn =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "operator-withdraw",
        asUser: owner,
        params: %{request: dr2, reason: "moot after ship"}
      })

    assert withdrawn.status == 200
    assert JSON.decode!(withdrawn.resp_body)["result"]["status"] == "withdrawn"

    withdrawn_detail =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "decision-request",
        asUser: owner,
        params: %{request: dr2}
      })

    assert withdrawn_detail.status == 200
    withdrawn_row = JSON.decode!(withdrawn_detail.resp_body)["result"]["decisionRequest"]
    assert withdrawn_row["status"] == "withdrawn"
    assert Enum.sort(Map.keys(withdrawn_row)) == Enum.sort(@nonterminal_operator_detail_keys)
    refute Map.has_key?(withdrawn_row, "ruledViaPrincipal")
    refute Map.has_key?(withdrawn_row, "ruledViaSessionState")
    refute Map.has_key?(withdrawn_row, "rulingAttribution")

    superseded_ask =
      dispatch_cli(ctx, raiser.cli_token, %{
        verb: "operator-ask",
        params:
          linked_operator_params(ctx, %{
            question: "old superseded question?",
            options: [%{label: "a"}, %{label: "b"}]
          })
      })

    superseded_id = JSON.decode!(superseded_ask.resp_body)["result"]["id"]

    replacement =
      dispatch_cli(ctx, raiser.cli_token, %{
        verb: "operator-ask",
        params:
          linked_operator_params(ctx, %{
            question: "replacement question?",
            options: [%{label: "a"}, %{label: "b"}],
            supersedes: superseded_id
          })
      })

    assert replacement.status == 200

    superseded_detail =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "decision-request",
        asUser: owner,
        params: %{request: superseded_id}
      })

    assert superseded_detail.status == 200
    superseded_row = JSON.decode!(superseded_detail.resp_body)["result"]["decisionRequest"]
    assert superseded_row["status"] == "superseded"
    assert Enum.sort(Map.keys(superseded_row)) == Enum.sort(@nonterminal_operator_detail_keys)
    refute Map.has_key?(superseded_row, "ruledViaPrincipal")
    refute Map.has_key?(superseded_row, "ruledViaSessionState")
    refute Map.has_key?(superseded_row, "rulingAttribution")

    # The negative side of the SAME seam. The defect was the allowlist gate: a
    # verb it omits is refused here, before any handler, with this exact shape —
    # the refusal the three operator verbs used to draw. Assert it directly so a
    # future drop from @agent_verbs is caught as a refusal, not a silent 200.
    denied = dispatch_cli(ctx, raiser.cli_token, %{verb: "operator-nonsense", params: %{}})

    assert denied.status == 400

    assert JSON.decode!(denied.resp_body) == %{
             "error" => %{
               "code" => "invalid_message",
               "message" => "verb not allowed: operator-nonsense"
             }
           }

    # Any authenticated session may record the ruling, with its actual session
    # retained in the terminal row.
    ask3 =
      dispatch_cli(ctx, raiser.cli_token, %{
        verb: "operator-ask",
        params:
          linked_operator_params(ctx, %{
            question: "who rules?",
            options: [%{label: "a"}, %{label: "b"}]
          })
      })

    assert is_binary(dr3 = JSON.decode!(ask3.resp_body)["result"]["id"])

    ruled_by_session =
      dispatch_cli(ctx, raiser.cli_token, %{
        verb: "operator-rule",
        params: %{request: dr3, decision: "a"}
      })

    assert ruled_by_session.status == 200
    session_ruled = JSON.decode!(ruled_by_session.resp_body)["result"]
    assert session_ruled["status"] == "ruled"
    assert session_ruled["ruledViaSessionKey"] == raiser.session_key
    assert session_ruled["ruledBy"] == "session:" <> raiser.session_key
    assert session_ruled["ownerUserId"] == owner

    assert {:ok, [[actor, ^owner]]} =
             DB.query(ctx.db, "SELECT ruledBy,ownerUserId FROM decision_requests WHERE id=?1", [
               dr3
             ])

    for {token, selector, expected_actor, expected_session} <- [
          {raiser.cli_token, %{asUser: owner}, "session:" <> raiser.session_key,
           raiser.session_key},
          {raiser.cli_token, %{asProcess: "automation"}, "session:" <> raiser.session_key,
           raiser.session_key},
          {"tbc_test", %{asProcess: "automation"}, "process:automation", nil}
        ] do
      asked =
        dispatch_cli(ctx, raiser.cli_token, %{
          verb: "operator-ask",
          params:
            linked_operator_params(ctx, %{
              question: "Actor #{expected_actor} #{inspect(selector)}",
              options: [%{label: "a"}]
            })
        })

      request_id = JSON.decode!(asked.resp_body)["result"]["id"]

      response =
        dispatch_cli(
          ctx,
          token,
          Map.merge(
            %{verb: "operator-rule", params: %{request: request_id, decision: "a"}},
            selector
          )
        )

      assert response.status == 200, response.resp_body

      assert {:ok, [[^expected_actor, ^expected_actor, ^expected_session, ^owner]]} =
               DB.query(
                 ctx.db,
                 "SELECT ruledBy,ruledViaPrincipal,ruledViaSessionKey,ownerUserId FROM decision_requests WHERE id=?1",
                 [request_id]
               )
    end

    assert actor == "session:" <> raiser.session_key
    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)

    assert {:ok, [[^actor, ^owner]]} =
             DB.query(ctx.db, "SELECT ruledBy,ownerUserId FROM decision_requests WHERE id=?1", [
               dr3
             ])
  end

  # The --status filter had the same shape of defect the operator verbs did: a working
  # unit but an unproven wire path. Escalation.list appended `AND status = ?` for ANY
  # binary status, so `decision-requests --status all` filtered on the literal 'all' and
  # returned nothing. This drives the filter THROUGH /agent/dispatch against the REAL Gateway
  # handler, so status=all listing rows and status=bogus reaching the client as a named
  # refusal are both proven on the wire, not just at the seam.
  test "decision-requests status filter crosses the wire router: all lists, illegal refuses",
       ctx do
    owner = ctx.device.user_id
    raiser = create_session(ctx.db, "dr-filter-raiser", owner, is_built_in: true)

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.base_dir,
        wake_scheduler: ctx.scheduler
      })

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    # Three requests spanning three statuses: one left open, one ruled, one returned.
    open_ask =
      dispatch_cli(ctx, raiser.cli_token, %{
        verb: "operator-ask",
        params:
          linked_operator_params(ctx, %{
            question: "q-open?",
            options: [%{label: "a"}, %{label: "b"}]
          })
      })

    assert is_binary(open_id = JSON.decode!(open_ask.resp_body)["result"]["id"])

    ruled_ask =
      dispatch_cli(ctx, raiser.cli_token, %{
        verb: "operator-ask",
        params:
          linked_operator_params(ctx, %{
            question: "q-ruled?",
            options: [%{label: "a"}, %{label: "b"}]
          })
      })

    assert is_binary(ruled_id = JSON.decode!(ruled_ask.resp_body)["result"]["id"])

    ruled =
      dispatch_cli(ctx, raiser.cli_token, %{
        verb: "operator-rule",
        params: %{request: ruled_id, decision: "a"}
      })

    assert ruled.status == 200

    returned_target = create_session(ctx.db, "dr-filter-return-target", owner)

    returned_request =
      Tightbeam.Escalation.ask(ctx.db, %{
        verb: "ask",
        origin: "session:" <> raiser.session_key,
        principal: {:session, raiser.session_key},
        session_key: returned_target.session_key,
        params: %{question: "q-returned?"}
      })

    returned =
      Tightbeam.Escalation.return_request(ctx.db, %{
        verb: "return",
        origin: "session:" <> returned_target.session_key,
        principal: {:session, returned_target.session_key},
        session_key: nil,
        params: %{request: returned_request.id, reason: "needs more context"}
      })

    assert returned.status == "returned"

    list_ids = fn params ->
      resp =
        dispatch_cli(ctx, "tbc_test", %{verb: "decision-requests", asUser: owner, params: params})

      assert resp.status == 200
      JSON.decode!(resp.resp_body)["result"]["decisionRequests"] |> Enum.map(& &1["id"])
    end

    # status=all returns rows in all three statuses over the wire — the regression: before the
    # fix this filtered on literal 'all' and returned [].
    all_ids = list_ids.(%{status: "all"})
    assert open_id in all_ids
    assert ruled_id in all_ids
    assert returned_request.id in all_ids

    # Absent status defaults to "open" through the router: the open row shows, while the
    # ruled and returned rows are filtered out.
    default_ids = list_ids.(%{})
    assert open_id in default_ids
    refute ruled_id in default_ids
    refute returned_request.id in default_ids

    # An explicit legal status filters over the wire to exactly that status.
    open_only = list_ids.(%{status: "open"})
    assert open_id in open_only
    refute ruled_id in open_only
    refute returned_request.id in open_only

    returned_only = list_ids.(%{status: "returned"})
    assert returned_request.id in returned_only
    refute open_id in returned_only
    refute ruled_id in returned_only

    # An illegal status reaches the client as a NAMED refusal (HTTP 400), not a silent
    # empty 200 — the refusal names the legal set.
    bogus =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "decision-requests",
        asUser: owner,
        params: %{status: "bogus"}
      })

    assert bogus.status == 400
    error = JSON.decode!(bogus.resp_body)["error"]
    assert error["code"] == "invalid"

    assert error["message"] =~
             "open, ruled, consumed, withdrawn, superseded, returned, all"
  end

  test "identity status crosses the closed CLI verb router", ctx do
    response =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "identity-status",
        asUser: "carla",
        params: %{}
      })

    assert response.status == 200

    assert JSON.decode!(response.resp_body) ==
             %{"result" => %{"live" => "abc123", "conflict" => false}}

    assert_receive {:call,
                    %{
                      verb: "identity-status",
                      origin: "user:carla",
                      params: %{}
                    }}
  end

  test "agent tune defers an unknown session key to the gateway privacy seam", ctx do
    response =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "tune",
        asUser: "carla",
        sessionKey: "unknown-private-target",
        params: %{setting: "set_model", model: "claude-fable-5"}
      })

    assert response.status == 404

    assert_receive {:call,
                    %{
                      verb: "tune",
                      origin: "user:carla",
                      session_key: "unknown-private-target",
                      params: %{setting: "set_model", model: "claude-fable-5"}
                    }}

    assert JSON.decode!(response.resp_body) == %{
             "error" => %{"code" => "not_found", "message" => "session not found"}
           }
  end

  test "agent tune preserves public control keys and structured failure fields", ctx do
    parent = self()

    handlers =
      Map.put(ctx.opts[:handlers], "tune", fn call ->
        send(parent, {:call, call})

        %{
          ok: false,
          code: "runtime_config_mismatch",
          message: "readback differed",
          model: "gpt-5.6-sol",
          effort: "high",
          projection_committed: false,
          cleanup_status: "unverified",
          lifecycle_event_id: "le_123",
          warnings: ["candidate close unverified"]
        }
      end)

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    response =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "tune",
        asUser: "carla",
        sessionKey: "live-session",
        params: %{setting: "set_fast_mode", fastMode: "on"}
      })

    assert response.status == 400

    assert_receive {:call,
                    %{
                      verb: "tune",
                      session_key: "live-session",
                      params: %{setting: "set_fast_mode", fastMode: "on"}
                    }}

    assert JSON.decode!(response.resp_body) == %{
             "error" => %{
               "code" => "runtime_config_mismatch",
               "message" => "readback differed",
               "model" => "gpt-5.6-sol",
               "effort" => "high",
               "projectionCommitted" => false,
               "cleanupStatus" => "unverified",
               "lifecycleEventId" => "le_123",
               "warnings" => ["candidate close unverified"]
             }
           }

    effort =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "tune",
        asUser: "carla",
        sessionKey: "live-session",
        params: %{setting: "set_reasoning", reasoningLevel: "high"}
      })

    assert effort.status == 400

    assert_receive {:call,
                    %{
                      verb: "tune",
                      session_key: "live-session",
                      params: %{setting: "set_reasoning", reasoningLevel: "high"}
                    }}
  end

  test "an empty org cannot use the local first-user exception over the wire", ctx do
    db = :"empty_wire_add_user_db_#{System.unique_integer([:positive])}"

    start_supervised!(%{
      id: db,
      start: {DB, :start_link, [[path: ":memory:", name: db]]}
    })

    :ok = Tightbeam.Schema.ensure_all(db)

    opts =
      Keyword.merge(ctx.opts,
        db: db,
        handlers: Gateway.handlers(%{db: db, base_dir: ctx.base_dir})
      )

    response =
      dispatch_cli(%{ctx | opts: opts}, "tbc_test", %{
        verb: "add-user",
        asUser: "first",
        params: %{userId: "first", isAdmin: true}
      })

    assert response.status == 403

    assert JSON.decode!(response.resp_body) == %{
             "error" => %{"code" => "forbidden", "message" => "admin required"}
           }

    assert Devices.user(db, "first") == nil
  end

  test "authenticated harness projection route returns the registry bytes", ctx do
    request =
      conn(:get, "/harnesses")
      |> put_req_header("authorization", "Bearer tbc_test")
      |> put_req_header(
        "x-tightbeam-cli-version",
        Tightbeam.CliCompatibility.required_version()
      )

    response = Router.call(request, Router.init(ctx.opts))
    assert response.status == 200
    assert response.resp_body == Tightbeam.Harness.cli_registry()

    rows = JSON.decode!(response.resp_body)

    assert Enum.map(rows, &Map.delete(&1, "providers")) ==
             Enum.map(Tightbeam.Harness.all(), &JSON.decode!(&1.wire_projection()))

    assert %{"providers" => providers} = Enum.find(rows, &(&1["wire_name"] == "pi"))

    assert Enum.map(providers, &{&1["id"], &1["command"], &1["ceremony"]}) == [
             {"local_openai", "local-openai", "named-openai-endpoint"},
             {"opencode_go", "opencode-go", "opencode-go-key"}
           ]

    refute Enum.any?(providers, &Map.has_key?(&1, "setup"))
  end

  test "/version states which bytes the gateway is: version + build stamp", ctx do
    before = Tightbeam.SchedulerMisses.count()
    response = Router.call(conn(:get, "/version"), Router.init(ctx.opts))

    assert response.status == 200
    body = JSON.decode!(response.resp_body)

    # The release version comes from its single home; the seam only asserts the
    # body carries it, not a hardcoded string that every bump would break.
    assert body["version"] == Tightbeam.CliCompatibility.required_version()
    assert "userModelSwitch" in body["features"]

    # build is the compile-time rev-list count: a positive integer, and the exact
    # value the stamp captured — never runtime git.
    assert is_integer(body["build"]) and body["build"] > 0
    assert body["build"] == Tightbeam.BuildStamp.build()
    assert body["sha"] == Tightbeam.BuildStamp.sha()
    assert body["schedulerMisses"] - before == 0
  end

  test "/version reports recorded event misses with bounded recent details", ctx do
    before = Tightbeam.SchedulerMisses.health()
    for n <- 1..25, do: Tightbeam.SchedulerMisses.record(:wake, "doctor-miss-#{n}", n * 1_000)
    response = Router.call(conn(:get, "/version"), Router.init(ctx.opts))
    body = JSON.decode!(response.resp_body)
    health = body["eventPaths"]
    assert body["schedulerMisses"] - before.count == 25
    assert health["count"] == body["schedulerMisses"]
    assert health["byLoop"]["wake"] - before.by_loop.wake == 25
    assert length(health["recent"]) == 20
    assert hd(health["recent"])["recordId"] == "doctor-miss-25"
    assert hd(health["recent"])["lateMs"] == 25_000
    assert hd(health["recent"])["loop"] == "wake"
    assert is_integer(hd(health["recent"])["at"])
  end

  # wi_0b608f33: every CLI call records whether the caller's CLI version is
  # compatible. When the database writer is overloaded that record cannot be
  # written, and the command the caller asked for must still run and return its
  # own result. An unchanged observation does not need the writer at all; a real
  # change is recorded by the next call that finds the writer available.
  test "a CLI command runs when its compatibility observation cannot be written", ctx do
    session = create_session(ctx.db, "observed-cli", "carla")
    overloaded = Keyword.put(ctx.opts, :db, start_supervised!({WriterOverloadedDB, ctx.db}))
    required = Tightbeam.CliCompatibility.required_version()

    call = fn opts, version ->
      conn(:post, "/agent/dispatch", JSON.encode!(%{verb: "inspect", params: %{}}))
      |> put_req_header("authorization", "Bearer #{session.cli_token}")
      |> put_req_header("x-tightbeam-cli-version", version)
      |> Router.call(Router.init(opts))
    end

    incompatible? = fn ->
      ConditionFacts.standing?(ctx.db, "cli-incompatible", session.session_key)
    end

    # Nothing changed: the command runs, and nothing asked the writer.
    {ok, log} = ExUnit.CaptureLog.with_log(fn -> call.(overloaded, required) end)
    assert ok.status == 200, ok.resp_body
    assert_receive {:call, %{verb: "inspect"}}
    refute log =~ "not recorded"

    # A mismatch that cannot be recorded: the caller still gets the real refusal.
    {refused, log} = ExUnit.CaptureLog.with_log(fn -> call.(overloaded, "0.2.0") end)
    assert refused.status == 426
    assert JSON.decode!(refused.resp_body)["error"]["code"] == "incompatible_cli"
    assert log =~ "CLI compatibility observation for observed-cli not recorded"
    refute incompatible?.()

    # The writer is back: the next call records the mismatch.
    assert call.(ctx.opts, "0.2.0").status == 426
    assert incompatible?.()

    # Back on the required version while the writer is refused: the command runs,
    # and the mismatch stands until a call can record that it cleared.
    {ok, _log} = ExUnit.CaptureLog.with_log(fn -> call.(overloaded, required) end)
    assert ok.status == 200, ok.resp_body
    assert_receive {:call, %{verb: "inspect"}}
    assert incompatible?.()

    assert call.(ctx.opts, required).status == 200
    refute incompatible?.()
  end

  test "CLI exact-version refusal is loud after bearer authentication", ctx do
    body = JSON.encode!(%{verb: "inspect", asUser: "carla", params: %{}})

    incompatible =
      conn(:post, "/agent/dispatch", body)
      |> put_req_header("authorization", "Bearer tbc_test")
      |> put_req_header("x-tightbeam-cli-version", "0.2.0")
      |> Router.call(Router.init(ctx.opts))

    assert incompatible.status == 426

    assert JSON.decode!(incompatible.resp_body) == %{
             "error" => %{
               "code" => "incompatible_cli",
               "message" =>
                 "your CLI offered 0.2.0; this gateway requires #{Tightbeam.CliCompatibility.required_version()}"
             }
           }

    auth_failure =
      conn(:post, "/agent/dispatch", body)
      |> put_req_header("authorization", "Bearer wrong")
      |> put_req_header("x-tightbeam-cli-version", "0.2.0")
      |> Router.call(Router.init(ctx.opts))

    assert auth_failure.status == 401
    assert JSON.decode!(auth_failure.resp_body) == %{"error" => %{"code" => "auth_failed"}}

    non_cli =
      conn(:get, "/api/streams")
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(ctx.opts))

    assert non_cli.status == 200
  end

  test "retired terminal endpoint preserves auth and protocol gates without mutating assignments",
       ctx do
    holder = create_session(ctx.db, "terminal-holder", ctx.device.user_id)
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir, wake_tick_ms: 1_000})
    opts = Keyword.put(ctx.opts, :handlers, handlers)

    {:ok, assignment} =
      Dispatch.dispatch(ctx.db, handlers, %{
        verb: "assign",
        origin: "user:#{ctx.device.user_id}",
        principal: {:user, ctx.device.user_id},
        session_key: holder.session_key,
        target_role: nil,
        role_fallback: false,
        params: %{subject: "terminal path", idempotency_key: nil, work_item_id: nil}
      })

    unauthenticated =
      conn(:post, "/agent/terminal", "not-json")
      |> put_req_header("x-tightbeam-terminal-version", "1")
      |> Router.call(Router.init(opts))

    assert unauthenticated.status == 401

    unsupported =
      conn(:post, "/agent/terminal", "not-json")
      |> put_req_header("authorization", "Bearer #{holder.cli_token}")
      |> put_req_header("x-tightbeam-terminal-version", "2")
      |> Router.call(Router.init(opts))

    assert unsupported.status == 400
    assert JSON.decode!(unsupported.resp_body)["error"]["code"] == "unsupported_terminal_protocol"

    removed =
      terminal_request(opts, holder.cli_token, %{
        "assignmentId" => assignment.id,
        "disposition" => "surrender",
        "note" => "version mismatch"
      })

    assert removed.status == 410

    assert JSON.decode!(removed.resp_body) == %{
             "error" => %{
               "code" => "terminal_surrender_removed",
               "message" =>
                 "terminal surrender was removed; file a typed cannot-proceed attest through /agent"
             }
           }

    assert Assignments.attest_count(ctx.db, assignment.id) == 0

    assert {:ok, [["open", nil]]} =
             DB.query(ctx.db, "SELECT state,outcome FROM assignments WHERE id=?1", [assignment.id])
  end

  test "concurrent cannot-proceed reports replay the committed route winner", ctx do
    create_session(ctx.db, Org.personal_session_key(ctx.device.user_id), ctx.device.user_id)
    holder = create_session(ctx.db, "cannot-proceed-race-holder", ctx.device.user_id)
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir, wake_tick_ms: 1_000})

    {:ok, assignment} =
      Dispatch.dispatch(ctx.db, handlers, %{
        verb: "assign",
        origin: "user:#{ctx.device.user_id}",
        principal: {:user, ctx.device.user_id},
        session_key: holder.session_key,
        target_role: nil,
        role_fallback: false,
        params: %{subject: "cannot-proceed race", idempotency_key: nil, work_item_id: nil}
      })

    parent = self()
    real_attest = Map.fetch!(handlers, "attest")

    barrier_attest = fn call ->
      send(parent, {:cannot_proceed_ready, self()})

      receive do
        :cannot_proceed_go -> real_attest.(call)
      end
    end

    handlers = Map.put(handlers, "attest", barrier_attest)

    call = %{
      verb: "attest",
      origin: "agent:#{holder.session_key}",
      principal: {:session, holder.session_key},
      session_key: nil,
      params: %{
        assignment_id: assignment.id,
        kind: "cannot-proceed",
        note: "one durable reason"
      }
    }

    tasks = for _ <- 1..2, do: Task.async(fn -> Dispatch.dispatch(ctx.db, handlers, call) end)

    pids =
      for _ <- 1..2 do
        receive do
          {:cannot_proceed_ready, pid} -> pid
        end
      end

    Enum.each(pids, &send(&1, :cannot_proceed_go))
    results = Task.await_many(tasks, 5_000)

    assert Enum.all?(results, &match?({:ok, _}, &1))
    assert Enum.count(results, fn {:ok, result} -> result[:replayed] == true end) == 1
    assert Assignments.attest_count(ctx.db, assignment.id) == 1

    assert {:ok, [["open", nil, 1, 1]]} =
             DB.query(
               ctx.db,
               """
               SELECT a.state,a.outcome,
                 (SELECT count(*) FROM assignment_cannot_proceed cp WHERE cp.assignmentId=a.id),
                 (SELECT count(*) FROM decision_requests dr WHERE dr.assignmentId=a.id)
               FROM assignments a WHERE a.id=?1
               """,
               [assignment.id]
             )
  end

  test "kungfu scaffold crosses the closed CLI verb router with its attributed name", ctx do
    response =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "kungfu-scaffold",
        asUser: "carla",
        params: %{name: "demo", purpose: "Help a team do demo work."}
      })

    assert response.status == 200
    assert JSON.decode!(response.resp_body) == %{"result" => %{"kungfu" => "demo"}}

    assert_receive {:call,
                    %{
                      verb: "kungfu-scaffold",
                      origin: "user:carla",
                      params: %{name: "demo", purpose: "Help a team do demo work."}
                    }}
  end

  test "kungfu listing crosses the closed CLI verb router", ctx do
    response =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "kungfu-list",
        asUser: "carla",
        params: %{}
      })

    assert response.status == 200

    assert JSON.decode!(response.resp_body) == %{
             "result" => %{
               "bundles" => [
                 %{
                   "name" => "agentic-engineering",
                   "purpose" => "Turn ideas into reviewed software.",
                   "phrases" => ["I want someone to check the work before it goes out."],
                   "rootArchetype" => "product-owner"
                 }
               ]
             }
           }

    assert_receive {:call,
                    %{
                      verb: "kungfu-list",
                      origin: "user:carla",
                      params: %{}
                    }}
  end

  @tag rest_r7_encoder: true
  test "work and work-item device routes expose owner-scoped random-access snapshots", ctx do
    :ok = Tightbeam.Schema.ensure_all(ctx.db)

    create_session(ctx.db, "holder", ctx.device.user_id)

    item =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        principal: {:user, ctx.device.user_id},
        params: %{title: "Observed"}
      })

    assignment =
      Assignments.__handle__(ctx.db, "assign", %{
        principal: {:user, ctx.device.user_id},
        session_key: "holder",
        target_role: nil,
        role_fallback: false,
        supervision_interval_ms: 1_000,
        params: %{subject: "Build it", work_item_id: item.id}
      })

    WorkState.emit(ctx.db, assignment.id, nil)
    WorkState.emit_item(ctx.db, item.id, "composition")

    work = get_device(ctx, ctx.device, "/api/work?state=all&status=open&sessionKey=holder")
    assert work.status == 200

    assert %{"work" => [%{"id" => id, "status" => "open", "workItemId" => item_id}]} =
             JSON.decode!(work.resp_body)

    assert id == assignment.id
    assert item_id == item.id

    detail = get_device(ctx, ctx.device, "/api/work/#{assignment.id}")
    assert detail.status == 200
    assert JSON.decode!(detail.resp_body)["holder"]["sessionKey"] == "holder"

    items = get_device(ctx, ctx.device, "/api/work-items")
    assert items.status == 200

    assert %{
             "items" => [%{"id" => item_id, "priority" => 4}],
             "resource" => "work items",
             "schemaVersion" => 1,
             "page" => %{"hasMoreAfter" => false, "hasMoreBefore" => false}
           } = JSON.decode!(items.resp_body)

    assert item_id == item.id
    refute Map.has_key?(JSON.decode!(items.resp_body), "cursor")
    assert JSON.decode!(detail.resp_body)["assignment"]["id"] == assignment.id

    catalog = %{
      {"testhost", "claude"} => [
        %{family: "fable", context: nil, efforts: ["medium"], provider: :anthropic}
      ]
    }

    core_ctx = %{ctx | opts: ctx.opts ++ [model_catalog: catalog]}
    item_detail = get_device(core_ctx, ctx.device, "/api/work-items/#{item.id}")
    assert item_detail.status == 200

    assert %{"schemaVersion" => 1, "resource" => "work items", "item" => public_item} =
             JSON.decode!(item_detail.resp_body)

    assert public_item["id"] == item.id
    assert public_item["title"] == "Observed"
    assert JSON.decode!(items.resp_body)["items"] == [public_item]
    assert public_item["ownerUserId"] == ctx.device.user_id
    assert is_integer(public_item["rowVersion"])

    shared_row =
      Tightbeam.StateResources.query_assignment(ctx.db, assignment.id, %{
        principal: {:user, ctx.device.user_id},
        rest_principal: %{kind: "user", id: ctx.device.user_id, is_admin: true}
      })

    shared_item = Tightbeam.StateResources.assignment(shared_row)
    assert is_binary(Tightbeam.StateResources.encode_item("assignments", shared_item, catalog))
    assignment_detail = get_device(core_ctx, ctx.device, "/api/assignments/#{assignment.id}")
    assert assignment_detail.status == 200

    assert %{"schemaVersion" => 1, "resource" => "assignments", "item" => public_assignment} =
             JSON.decode!(assignment_detail.resp_body)

    assert public_assignment["id"] == assignment.id
    assert public_assignment["holderKey"] == "holder"
    assert public_assignment["workItemId"] == item.id
    assert public_assignment["closedByProcess"] == nil
    assert public_assignment["closingAttestId"] == nil

    broken_ctx = %{
      core_ctx
      | opts:
          core_ctx.opts ++
            [
              core_detail_probe: fn _resource, stage ->
                if stage == :serializer,
                  do: raise(ArgumentError, "synthetic serializer refusal"),
                  else: :ok
              end
            ]
    }

    for path <- ["/api/work-items/#{item.id}", "/api/assignments/#{assignment.id}"] do
      refusal = get_device(broken_ctx, ctx.device, path)
      assert refusal.status == 500
      assert JSON.decode!(refusal.resp_body)["error"]["code"] == "projection_invalid"
      refute Map.has_key?(JSON.decode!(refusal.resp_body), "item")
    end

    invalid = get_device(ctx, ctx.device, "/api/work?status=blocked")
    assert invalid.status == 400
    assert JSON.decode!(invalid.resp_body)["error"]["code"] == "invalid_status"

    other = approved_device(ctx.db, "other-device", "Other")
    assert get_device(ctx, other, "/api/work/#{assignment.id}").status == 404
    assert get_device(ctx, other, "/api/work-items/#{item.id}").status == 404

    no_projection = %{
      core_ctx
      | opts:
          core_ctx.opts ++
            [
              core_detail_probe: fn _resource, stage ->
                if stage in [:schema, :serializer, :encoder, :envelope],
                  do: flunk("invisible resource reached projection"),
                  else: :ok
              end
            ]
    }

    for {resource, id} <- [{"work-items", item.id}, {"assignments", assignment.id}] do
      invisible = get_device(no_projection, other, "/api/#{resource}/#{id}")
      absent = get_device(no_projection, other, "/api/#{resource}/missing")
      assert invisible.status == 404
      assert absent.status == 404
      assert invisible.resp_body == absent.resp_body
      assert get_resp_header(invisible, "cache-control") == ["no-store"]
    end
  end

  test "dynamic work wrapper pages filtered assignments at both ends", ctx do
    :ok = Tightbeam.Schema.ensure_all(ctx.db)
    holder = create_session(ctx.db, "work-tail-holder", ctx.device.user_id)

    assignments =
      for title <- ["Tail alpha", "Tail beta", "Tail gamma"] do
        item =
          WorkItems.__handle__(ctx.db, "work-item-create", %{
            principal: {:user, ctx.device.user_id},
            params: %{title: title}
          })

        assignment =
          Assignments.__handle__(ctx.db, "assign", %{
            principal: {:user, ctx.device.user_id},
            session_key: holder.session_key,
            target_role: nil,
            role_fallback: false,
            supervision_interval_ms: 1_000,
            params: %{subject: title, work_item_id: item.id}
          })

        WorkState.emit(ctx.db, assignment.id, nil)
        assignment
      end

    filters = %{
      state: "all",
      status: ["open"],
      session_key: holder.session_key,
      owner_user_id: ctx.device.user_id
    }

    expected_ids = Enum.map(WorkState.list(ctx.db, filters).work, & &1.id)
    assert Enum.sort(expected_ids) == Enum.sort(Enum.map(assignments, & &1.id))

    newest =
      get_device(
        ctx,
        ctx.device,
        "/api/work?state=all&status=open&sessionKey=#{holder.session_key}&limit=1"
      )
      |> then(&JSON.decode!(&1.resp_body))

    explicit_head =
      get_device(
        ctx,
        ctx.device,
        "/api/work?state=all&status=open&sessionKey=#{holder.session_key}&limit=1&tail=false"
      )
      |> then(&JSON.decode!(&1.resp_body))

    oldest_tail =
      get_device(
        ctx,
        ctx.device,
        "/api/work?state=all&status=open&sessionKey=#{holder.session_key}&limit=1&tail=true"
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert newest["work"] |> Enum.map(& &1["id"]) == [hd(expected_ids)]
    assert newest["page"]["hasMoreBefore"] == true
    assert newest["page"]["hasMoreAfter"] == false
    assert newest["cursor"] == WorkState.list(ctx.db, filters).cursor
    assert explicit_head["work"] == newest["work"]
    assert oldest_tail["work"] |> Enum.map(& &1["id"]) == [List.last(expected_ids)]
    assert oldest_tail["page"]["hasMoreBefore"] == false
    assert oldest_tail["page"]["hasMoreAfter"] == true

    older_page =
      get_device(
        ctx,
        ctx.device,
        "/api/work?state=all&status=open&sessionKey=#{holder.session_key}&limit=1&before=" <>
          newest["page"]["oldestCursor"]
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert older_page["work"] |> Enum.map(& &1["id"]) == [Enum.at(expected_ids, 1)]
    assert older_page["page"]["hasMoreBefore"] == true
    assert older_page["page"]["hasMoreAfter"] == true

    newer_page =
      get_device(
        ctx,
        ctx.device,
        "/api/work?state=all&status=open&sessionKey=#{holder.session_key}&limit=1&after=" <>
          older_page["page"]["newestCursor"]
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert newer_page["work"] |> Enum.map(& &1["id"]) == [hd(expected_ids)]

    mismatched_filter =
      get_device(
        ctx,
        ctx.device,
        "/api/work?state=all&status=open&sessionKey=other&limit=1&before=" <>
          newest["page"]["oldestCursor"]
      )

    assert mismatched_filter.status == 400
    assert JSON.decode!(mismatched_filter.resp_body)["error"]["code"] == "invalid_cursor"

    other = approved_device(ctx.db, "work-tail-other-device", "Other")

    mismatched_principal =
      get_device(
        ctx,
        other,
        "/api/work?state=all&status=open&sessionKey=#{holder.session_key}&limit=1&after=" <>
          newest["page"]["newestCursor"]
      )

    assert mismatched_principal.status == 400
    assert JSON.decode!(mismatched_principal.resp_body)["error"]["code"] == "invalid_cursor"

    invalid_status = get_device(ctx, ctx.device, "/api/work?status=blocked")
    assert invalid_status.status == 400
    assert JSON.decode!(invalid_status.resp_body)["error"]["code"] == "invalid_status"

    unknown_filter = get_device(ctx, ctx.device, "/api/work?unexpected=value")
    assert unknown_filter.status == 400
    assert JSON.decode!(unknown_filter.resp_body)["error"]["code"] == "invalid_filter"

    non_admin = approved_device(ctx.db, "work-tail-non-admin", "work-tail-non-admin")
    non_admin_holder = create_session(ctx.db, "work-tail-non-admin-holder", non_admin.user_id)

    non_admin_item =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        principal: {:user, non_admin.user_id},
        params: %{title: "Non-admin work"}
      })

    non_admin_assignment =
      Assignments.__handle__(ctx.db, "assign", %{
        principal: {:user, non_admin.user_id},
        session_key: non_admin_holder.session_key,
        target_role: nil,
        role_fallback: false,
        supervision_interval_ms: 1_000,
        params: %{subject: "Non-admin work", work_item_id: non_admin_item.id}
      })

    non_admin_page =
      get_device(ctx, non_admin, "/api/work?state=all&limit=10")
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(non_admin_page["work"], & &1["id"]) == [non_admin_assignment.id]
  end

  test "all work-item verbs route, preserve generic target behavior, and map unknown ids", ctx do
    target = create_session(ctx.db, "work-item-target", "carla")

    for {verb, params} <- [
          {"work-item-create", %{title: "Create"}},
          {"work-item-handoff",
           %{
             workItemId: "wi_test",
             deliveryOwnerSessionKey: "pdo-a",
             brief: "Take delivery.",
             specRefName: "agreed-spec",
             specRefSha256: String.duplicate("a", 64),
             isBug: true,
             priority: 2
           }},
          {"work-item-get", %{workItemId: "wi_test"}},
          {"work-item-trace", %{workItemId: "wi_test"}},
          {"work-item-list", %{}},
          {"work-item-update", %{workItemId: "wi_test", title: "Update"}}
        ] do
      response =
        dispatch_cli(ctx, "tbc_test", %{
          verb: verb,
          asUser: "carla",
          sessionKey: target.session_key,
          params: params
        })

      assert response.status == 200

      assert_receive {:call,
                      %{verb: ^verb, session_key: "work-item-target", params: received_params}}

      if verb == "work-item-handoff" do
        assert received_params == %{
                 work_item_id: "wi_test",
                 delivery_owner_session_key: "pdo-a",
                 brief: "Take delivery.",
                 spec_ref_name: "agreed-spec",
                 spec_ref_sha256: String.duplicate("a", 64),
                 is_bug: true,
                 priority: 2
               }
      end
    end

    missing =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "work-item-get",
        asUser: "carla",
        params: %{workItemId: "missing", returnCode: "unknown_work_item"}
      })

    assert missing.status == 404
    assert JSON.decode!(missing.resp_body)["error"]["code"] == "unknown_work_item"
  end

  test "device routes require a device bearer", ctx do
    conn = Router.call(conn(:get, "/api/streams"), Router.init(ctx.opts))
    assert conn.status == 401
    assert JSON.decode!(conn.resp_body) == %{"error" => %{"code" => "auth_failed"}}

    conn =
      conn(:get, "/api/streams") |> put_req_header("authorization", "Bearer #{ctx.device.token}")

    conn = Router.call(conn, Router.init(ctx.opts))
    assert conn.status == 200
  end

  test "/api/streams pages owner-visible active sessions with its legacy envelope", ctx do
    owner = ctx.device.user_id
    assert %{is_admin: true} = Devices.user(ctx.db, owner)

    for suffix <- ~w(a b c d) do
      create_session(ctx.db, "stream-page-#{suffix}", owner)
    end

    other = approved_device(ctx.db, "stream-other-device", "Other")
    _hidden = create_session(ctx.db, "stream-page-hidden", other.user_id)

    expected =
      Org.list_for_user(ctx.db, owner, false)
      |> Enum.sort_by(fn row -> {row.order_index, row.created_at, row.session_key} end)
      |> Enum.map(& &1.session_key)

    first_page =
      get_device(ctx, ctx.device, "/api/streams?limit=2&tail=false")
      |> then(&JSON.decode!(&1.resp_body))

    assert Map.keys(first_page) |> Enum.sort() == ["page", "streams"]
    assert Enum.map(first_page["streams"], & &1["sessionKey"]) == Enum.take(expected, 2)
    assert first_page["page"]["hasMoreBefore"] == false
    assert first_page["page"]["hasMoreAfter"] == true

    next_page =
      get_device(
        ctx,
        ctx.device,
        "/api/streams?limit=2&after=" <> first_page["page"]["newestCursor"]
      )
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(next_page["streams"], & &1["sessionKey"]) == Enum.drop(expected, 2)
    assert Enum.all?(next_page["streams"], &(&1["sessionKey"] != "stream-page-hidden"))
    assert next_page["page"]["hasMoreBefore"] == true
    assert next_page["page"]["hasMoreAfter"] == false

    tail_page =
      get_device(ctx, ctx.device, "/api/streams?limit=2&tail=true")
      |> then(&JSON.decode!(&1.resp_body))

    assert Enum.map(tail_page["streams"], & &1["sessionKey"]) == Enum.take(expected, -2)
    assert tail_page["page"]["hasMoreBefore"] == true
    assert tail_page["page"]["hasMoreAfter"] == false

    cross_principal =
      get_device(
        ctx,
        other,
        "/api/streams?limit=2&after=" <> first_page["page"]["newestCursor"]
      )

    assert cross_principal.status == 400
    assert JSON.decode!(cross_principal.resp_body)["error"]["code"] == "invalid_cursor"
  end

  test "/api/streams refuses overrides as an unsupported transport", ctx do
    body =
      JSON.encode!(%{
        displayName: "Overridden",
        idempotencyKey: "unsupported-overrides",
        overrides: %{skills_add: ["review"]}
      })

    response =
      conn(:post, "/api/streams", body)
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(ctx.opts))

    assert response.status == 400

    assert JSON.decode!(response.resp_body) == %{
             "error" => %{
               "code" => "invalid_overrides",
               "message" => "overrides are unsupported on /api/streams; use /agent/dispatch"
             }
           }
  end

  test "PATCH /api/streams/:key decodes a clawline '+' path key as a space", ctx do
    key = "agent:main:clawline:nora:main s_test1234"
    create_session(ctx.db, key, ctx.device.user_id)
    opts = with_handler(ctx.opts, "tune", &send_call/1)

    plus_key = String.replace(key, " ", "+")

    response =
      conn(:patch, "/api/streams/#{plus_key}", JSON.encode!(%{"displayName" => "Renamed"}))
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert_receive {:call, %{verb: "tune", session_key: ^key}}
  end

  test "PATCH /api/streams/:key still accepts an already-decoded space in the key", ctx do
    key = "agent:main:clawline:nora:main s_test5678"
    create_session(ctx.db, key, ctx.device.user_id)
    opts = with_handler(ctx.opts, "tune", &send_call/1)

    response =
      conn(:patch, "/api/streams/#{key}", JSON.encode!(%{"displayName" => "Renamed"}))
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert_receive {:call, %{verb: "tune", session_key: ^key}}
  end

  test "DELETE /api/streams/:key decodes a clawline '+' path key as a space", ctx do
    key = "agent:main:clawline:nora:main s_test9012"
    create_session(ctx.db, key, ctx.device.user_id)

    opts =
      with_handler(ctx.opts, "retire", fn call ->
        send_call(call)
        %{deleted_session_key: call.session_key}
      end)

    plus_key = String.replace(key, " ", "+")

    response =
      conn(:delete, "/api/streams/#{plus_key}", JSON.encode!(%{}))
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert_receive {:call, %{verb: "retire", session_key: ^key}}
    assert JSON.decode!(response.resp_body) == %{"deletedSessionKey" => key}
  end

  test "DELETE /api/streams/:key forwards the explicit keep-open disposition", ctx do
    key = "session:retire-keep"
    create_session(ctx.db, key, ctx.device.user_id)

    opts =
      with_handler(ctx.opts, "retire", fn call ->
        send_call(call)
        %{deleted_session_key: call.session_key}
      end)

    response =
      conn(
        :delete,
        "/api/streams/#{key}",
        JSON.encode!(%{"idempotencyKey" => "keep-retire-1", "keepOpenDescendants" => true})
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200

    assert_receive {:call,
                    %{
                      verb: "retire",
                      session_key: ^key,
                      params: %{idempotency_key: "keep-retire-1", keep_open_descendants: true}
                    }}
  end

  test "DELETE /api/streams/:key requires a boolean keep-open disposition", ctx do
    key = "session:retire-invalid-keep"
    create_session(ctx.db, key, ctx.device.user_id)

    opts = with_handler(ctx.opts, "retire", &send_call/1)

    response =
      conn(:delete, "/api/streams/#{key}", JSON.encode!(%{"keepOpenDescendants" => "true"}))
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 400
    assert JSON.decode!(response.resp_body)["error"]["code"] == "invalid_message"
    refute_receive {:call, %{verb: "retire"}}
  end

  test "PATCH /api/streams/:key still accepts a single-encoded %20 space in the key", ctx do
    key = "agent:main:clawline:nora:main s_test0020"
    create_session(ctx.db, key, ctx.device.user_id)
    opts = with_handler(ctx.opts, "tune", &send_call/1)

    percent_encoded_key = String.replace(key, " ", "%20")

    response =
      conn(
        :patch,
        "/api/streams/#{percent_encoded_key}",
        JSON.encode!(%{"displayName" => "Renamed"})
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert_receive {:call, %{verb: "tune", session_key: ^key}}
  end

  test "PATCH /api/streams/:key decodes the captured double-encoded Clawline path", ctx do
    key = "agent:main:clawline:carla:main s_request_path"
    create_session(ctx.db, key, ctx.device.user_id)
    opts = with_handler(ctx.opts, "tune", &send_call/1)

    response =
      conn(
        :patch,
        "/api/streams/agent%253Amain%253Aclawline%253Acarla%253Amain%2520s_request_path",
        JSON.encode!(%{"displayName" => "Renamed"})
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert_receive {:call, %{verb: "tune", session_key: ^key}}
  end

  test "DELETE /api/streams/:key decodes the captured double-encoded Clawline path", ctx do
    key = "agent:main:clawline:carla:main s_request_path"
    create_session(ctx.db, key, ctx.device.user_id)

    opts =
      with_handler(ctx.opts, "retire", fn call ->
        send_call(call)
        %{deleted_session_key: call.session_key}
      end)

    response =
      conn(
        :delete,
        "/api/streams/agent%253Amain%253Aclawline%253Acarla%253Amain%2520s_request_path",
        JSON.encode!(%{})
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert_receive {:call, %{verb: "retire", session_key: ^key}}
    assert JSON.decode!(response.resp_body) == %{"deletedSessionKey" => key}
  end

  test "PATCH /api/streams/:key accepts at most four total percent-decode layers", ctx do
    key = "agent:main:clawline:nora:main s_test_decode_cap"
    create_session(ctx.db, key, ctx.device.user_id)
    opts = with_handler(ctx.opts, "tune", &send_call/1)

    four_layer_key = String.replace(key, " ", "%25252520")

    accepted =
      conn(
        :patch,
        "/api/streams/#{four_layer_key}",
        JSON.encode!(%{"displayName" => "Renamed"})
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert accepted.status == 200
    assert_receive {:call, %{verb: "tune", session_key: ^key}}

    five_layer_key = String.replace(key, " ", "%2525252520")

    rejected =
      conn(
        :patch,
        "/api/streams/#{five_layer_key}",
        JSON.encode!(%{"displayName" => "Not renamed"})
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert rejected.status == 404
    refute_received {:call, _}
  end

  test "stream mutations reject a repeatedly encoded path separator before lookup", ctx do
    key = "agent:main:clawline:nora:main/child"
    create_session(ctx.db, key, ctx.device.user_id)

    opts =
      ctx.opts
      |> with_handler("tune", &send_call/1)
      |> with_handler("retire", &send_call/1)

    encoded_key = String.replace(key, "/", "%252F")

    patch =
      conn(:patch, "/api/streams/#{encoded_key}", JSON.encode!(%{"displayName" => "Renamed"}))
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    delete =
      conn(:delete, "/api/streams/#{encoded_key}", JSON.encode!(%{}))
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert patch.status == 400
    assert delete.status == 400
    refute_received {:call, _}
  end

  test "stream mutations reject malformed percent encoding before lookup", ctx do
    key = "agent:main:clawline:nora:main%zz"
    create_session(ctx.db, key, ctx.device.user_id)

    opts =
      ctx.opts
      |> with_handler("tune", &send_call/1)
      |> with_handler("retire", &send_call/1)

    encoded_key = String.replace(key, "%", "%2525")

    patch =
      conn(:patch, "/api/streams/#{encoded_key}", JSON.encode!(%{"displayName" => "Renamed"}))
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    delete =
      conn(:delete, "/api/streams/#{encoded_key}", JSON.encode!(%{}))
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert patch.status == 400
    assert delete.status == 400
    refute_received {:call, _}
  end

  test "encoded stream keys do not widen PATCH or DELETE ownership", ctx do
    other = approved_device(ctx.db, "other-stream-device", "Other Stream Owner")
    key = "agent:main:clawline:other:main s_private"
    create_session(ctx.db, key, other.user_id)

    opts =
      ctx.opts
      |> with_handler("tune", &send_call/1)
      |> with_handler("retire", &send_call/1)

    encoded_key = String.replace(key, " ", "%2520")

    patch =
      conn(:patch, "/api/streams/#{encoded_key}", JSON.encode!(%{"displayName" => "Renamed"}))
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    delete =
      conn(:delete, "/api/streams/#{encoded_key}", JSON.encode!(%{}))
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert patch.status == 404
    assert delete.status == 404
    refute_received {:call, _}
  end

  test "PATCH /api/streams/:key resolves a double-encoded '%252B' path key as a literal plus",
       ctx do
    key = "agent:main:clawline:nora:main+plus_test2b"
    create_session(ctx.db, key, ctx.device.user_id)
    opts = with_handler(ctx.opts, "tune", &send_call/1)

    double_encoded_key = String.replace(key, "+", "%252B")

    response =
      conn(
        :patch,
        "/api/streams/#{double_encoded_key}",
        JSON.encode!(%{"displayName" => "Renamed"})
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert_receive {:call, %{verb: "tune", session_key: ^key}}
  end

  test "PATCH /api/streams/:key rejects a malformed percent escape in the key", ctx do
    opts = with_handler(ctx.opts, "tune", &send_call/1)

    response =
      conn(
        :patch,
        "/api/streams/agent:main:clawline:nora:main%zzmalformed",
        JSON.encode!(%{"displayName" => "Renamed"})
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 400
    refute_received {:call, _}
  end

  test "agent dispatch enforces cli bearer, allowlist, and identity/target resolution", ctx do
    actor =
      Org.create(ctx.db, %{
        session_key: "orch",
        display_name: "Orchestrator",
        owner_user_id: "carla",
        origin: "user:carla",
        handle: "orchestrator:demo",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Roles.create!(ctx.db, "orchestrator:demo", "carla", actor.session_key)

    body =
      JSON.encode!(%{
        verb: "wake",
        as: "orchestrator:demo",
        role: "orchestrator:demo",
        params: %{prompt: "hi"}
      })

    unauth =
      conn(:post, "/agent/dispatch", body)
      |> put_req_header(
        "x-tightbeam-cli-version",
        Tightbeam.CliCompatibility.required_version()
      )
      |> Router.call(Router.init(ctx.opts))

    assert unauth.status == 401

    request =
      conn(:post, "/agent/dispatch", body)
      |> put_req_header("authorization", "Bearer tbc_test")
      |> put_req_header(
        "x-tightbeam-cli-version",
        Tightbeam.CliCompatibility.required_version()
      )

    response = Router.call(request, Router.init(ctx.opts))
    assert response.status == 200

    assert_receive {:call,
                    %{verb: "wake", origin: "agent:orchestrator:demo", session_key: "orch"}}

    # Human Chat sends use the org credential. An agent session's own CLI
    # token must not let it post as its owning user.
    {:ok, [[before_events]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM events")
    {:ok, [[before_messages]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM messages")
    {:ok, [[before_turns]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")

    session_cli_token = "tbc_orchestrator_session"

    :ok =
      DB.execute(
        ctx.db,
        "UPDATE sessions SET cliToken='tbc_orchestrator_session' WHERE sessionKey='orch'"
      )

    disallowed =
      dispatch_cli(ctx, session_cli_token, %{
        verb: "post",
        sessionKey: actor.session_key,
        asUser: "carla",
        params: %{
          content: "must not be delivered",
          clientMessageId: "c_internal-post-negative",
          deviceId: ctx.device.device_id
        }
      })

    assert disallowed.status == 400

    assert JSON.decode!(disallowed.resp_body) == %{
             "error" => %{
               "code" => "invalid_message",
               "message" => "verb not allowed: post"
             }
           }

    {:ok, [[after_events]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM events")
    {:ok, [[after_messages]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM messages")
    {:ok, [[after_turns]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns")

    assert after_events == before_events
    assert after_messages == before_messages
    assert after_turns == before_turns
  end

  test "the dispatch boundary carries an immediate wake's assignment reference but strips request provenance",
       ctx do
    # An immediate assignment reference is a message pointer, not a continuation.
    # The requestRef remains substrate-only. Drive a REAL authenticated
    # /agent/dispatch request rather than calling the handler or strip helper.
    #
    # The other half of the rule — that the strip is SCOPED to that carrier and
    # leaves `assignmentId` alone on attest/assign/dispatch — is proven at the
    # pure `atomize_params/2` seam in job_forensics_test, because asserting it
    # here would run through Dispatch's rule engine (global persistent_term state)
    # and prove nothing reliably.
    forge =
      JSON.encode!(%{
        verb: "wake",
        asUser: "carla",
        params: %{
          prompt: "an ordinary conversational wake",
          assignmentId: "assignment-reference",
          requestRef: "request-reference"
        }
      })

    response =
      conn(:post, "/agent/dispatch", forge)
      |> put_req_header("authorization", "Bearer tbc_test")
      |> put_req_header(
        "x-tightbeam-cli-version",
        Tightbeam.CliCompatibility.required_version()
      )
      |> Router.call(Router.init(ctx.opts))

    # The handler being REACHED with the params is the proof; assert that first, so
    # a refusal upstream fails here with a legible message rather than as a status
    # mismatch. (Dispatch consults Rules, which lives in :persistent_term — global
    # across test files — so coupling this proof to an HTTP status makes it hostage
    # to whatever rule set another file last loaded.)
    assert_receive {:call, %{verb: "wake", params: wake_params}}

    assert wake_params[:assignment_id] == "assignment-reference"

    refute Map.has_key?(wake_params, :request_ref),
           "a client-supplied wake requestRef must never reach the handler"

    assert wake_params[:prompt] == "an ordinary conversational wake"
    assert response.status == 200
  end

  test "typed wait assignment reaches admission but request provenance remains internal" do
    for wait <- [%{"afterTurn" => true}, %{"predicate" => %{"conditions" => []}}] do
      params =
        Router.atomize_params_for_test(
          "wake",
          Map.merge(wait, %{
            "assignmentId" => "asg_named",
            "requestRef" => "dr_forged",
            "waitReason" => "Waiting for the fixture"
          })
        )

      assert params.assignment_id == "asg_named"
      assert params.wait_reason == "Waiting for the fixture"
      refute Map.has_key?(params, :request_ref)
    end

    replacement =
      Router.atomize_params_for_test("wake", %{
        "replaceQueued" => true,
        "assignmentId" => "asg_replace",
        "requestRef" => "dr_forged"
      })

    assert replacement.replacement_assignment_id == "asg_replace"
    refute Map.has_key?(replacement, :assignment_id)
    refute Map.has_key?(replacement, :request_ref)

    forged_replacement =
      Router.atomize_params_for_test("wake", %{
        "replaceQueued" => true,
        "replacementAssignmentId" => "asg_forged"
      })

    refute Map.has_key?(forged_replacement, :replacement_assignment_id)

    for malformed <- [%{"afterTurn" => false}, %{"afterTurn" => "true"}, %{"predicate" => nil}] do
      params =
        Router.atomize_params_for_test(
          "wake",
          Map.put(malformed, "assignmentId", "assignment-reference")
        )

      refute Map.has_key?(params, :assignment_id)
    end

    immediate =
      Router.atomize_params_for_test("wake", %{
        "prompt" => "message reference",
        "assignmentId" => "assignment-reference",
        "requestRef" => "request-reference"
      })

    assert immediate.assignment_id == "assignment-reference"
    refute Map.has_key?(immediate, :request_ref)

    for timing <- [
          %{"afterMs" => 3_600_000},
          %{"at" => 1_900_000_000_000},
          %{"conditionKind" => "build-finished", "conditionScope" => "build-1"}
        ] do
      params =
        Router.atomize_params_for_test(
          "wake",
          Map.put(timing, "assignmentId", "asg_named")
        )

      assert params.assignment_id == "asg_named"
    end
  end

  test "operator ruling provenance is substrate-only" do
    params =
      Router.atomize_params_for_test("operator-rule", %{
        "request" => "dr_1",
        "decision" => "accept",
        "ruledViaSessionKey" => "forged-session"
      })

    assert params == %{request: "dr_1", decision: "accept"}
  end

  test "Proof 2: agent-supplied createdInTurnSeq and createdContextKnown are stripped from work-item-create",
       ctx do
    forged =
      JSON.encode!(%{
        verb: "work-item-create",
        asUser: "carla",
        params: %{
          title: "substrate-stamped",
          createdInTurnSeq: 999_999,
          createdContextKnown: 0
        }
      })

    response =
      conn(:post, "/agent/dispatch", forged)
      |> put_req_header("authorization", "Bearer tbc_test")
      |> put_req_header(
        "x-tightbeam-cli-version",
        Tightbeam.CliCompatibility.required_version()
      )
      |> Router.call(Router.init(ctx.opts))

    assert_receive {:call, %{verb: "work-item-create", params: params}}
    assert params[:title] == "substrate-stamped"
    refute Map.has_key?(params, :created_in_turn_seq)
    refute Map.has_key?(params, :created_context_known)
    assert response.status == 200
  end

  test "typed target grammar distinguishes keys, users, and roles without unions", ctx do
    {:pending, _device} =
      Devices.pair(ctx.db, %{
        device_id: "nora-device",
        claimed_name: "Nora",
        platform: nil,
        model: nil
      })

    main_key = Org.personal_session_key("nora")

    Org.create(ctx.db, %{
      session_key: main_key,
      display_name: "Main",
      kind: "main",
      owner_user_id: "nora",
      origin: "user:nora",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    assert dispatch_wake(ctx, %{"userId" => "nora"}).status == 200
    assert_receive {:call, %{verb: "wake", session_key: ^main_key, target_role: nil}}

    # The type is the FIELD: "nora" as a role is a role lookup, never a user.
    bare_user = dispatch_wake(ctx, %{"role" => "nora"})
    assert bare_user.status == 404
    assert JSON.decode!(bare_user.resp_body)["error"]["message"] == "unknown role: nora"

    unknown_user = dispatch_wake(ctx, %{"userId" => "missing"})
    assert unknown_user.status == 404

    # Seam validation: retired field teaches; unions are refused.
    retired = dispatch_wake(ctx, %{"target" => "anything"})
    assert retired.status == 400
    assert JSON.decode!(retired.resp_body)["error"]["message"] =~ ~s("target" is retired)

    union = dispatch_wake(ctx, %{"role" => "x", "userId" => "nora"})
    assert union.status == 400

    assert JSON.decode!(union.resp_body)["error"]["message"] ==
             "exactly one of sessionKey, role, userId"

    key =
      Org.create(ctx.db, %{
        session_key: "agent:direct",
        display_name: "Direct",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    assert dispatch_wake(ctx, %{"sessionKey" => key.session_key}).status == 200
    assert_receive {:call, %{session_key: "agent:direct", target_role: nil}}

    unknown_key = dispatch_wake(ctx, %{"sessionKey" => "agent:missing"})
    assert unknown_key.status == 404
    assert JSON.decode!(unknown_key.resp_body)["error"]["message"] =~ "unknown sessionKey"

    Org.create(ctx.db, %{
      session_key: "role-session",
      display_name: "Role holder",
      owner_user_id: "carla",
      origin: "user:carla",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    Roles.create!(ctx.db, "nora", "carla", "role-session")
    Roles.create!(ctx.db, "fallback", "nora", nil)

    assert dispatch_wake(ctx, %{"role" => "nora"}).status == 200

    assert_receive {:call,
                    %{
                      verb: "wake",
                      session_key: "role-session",
                      target_role: "nora",
                      role_fallback: false
                    }}

    assert dispatch_wake(ctx, %{"role" => "fallback"}).status == 200

    assert_receive {:call,
                    %{
                      session_key: ^main_key,
                      target_role: "fallback",
                      role_fallback: true
                    }}

    unknown = dispatch_wake(ctx, %{"role" => "unknown-role"})
    assert unknown.status == 404

    assert JSON.decode!(unknown.resp_body) == %{
             "error" => %{"code" => "not_found", "message" => "unknown role: unknown-role"}
           }
  end

  test "assignment typed-target teaching errors precede Dispatch and status classes are pinned",
       ctx do
    create_session(ctx.db, "holder-target", "carla")

    missing =
      dispatch_cli(ctx, "tbc_test", %{verb: "assign", asProcess: "cron", params: %{subject: "x"}})

    assert missing.status == 400
    assert JSON.decode!(missing.resp_body)["error"]["code"] == "missing_target"

    wrong =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "assign",
        asProcess: "cron",
        userId: "carla",
        params: %{subject: "x"}
      })

    assert wrong.status == 400
    assert JSON.decode!(wrong.resp_body)["error"]["code"] == "invalid_target_kind"

    union =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "assign",
        asProcess: "cron",
        sessionKey: "holder-target",
        role: "x",
        params: %{subject: "x"}
      })

    assert union.status == 400
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM events")

    forbidden =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "attest",
        asUser: "carla",
        params: %{returnCode: "not_holder"}
      })

    assert forbidden.status == 403

    missing_assignment =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "attest",
        asUser: "carla",
        params: %{returnCode: "unknown_assignment"}
      })

    assert missing_assignment.status == 404
  end

  test "breathing rejects volunteered top-level targets and queries its params target", ctx do
    target = create_session(ctx.db, "breathing-router-target", "carla")

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO turns (sessionKey,messageId,origin,prompt,status,adapterGen,createdAt,startedAt) VALUES (?1,'m_breathing_router','user:carla','work','running',4,10,11)",
        [target.session_key]
      )

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, observed_real_handlers(ctx))}

    params = %{targetKind: "session", targetId: target.session_key}

    valid =
      dispatch_cli(ctx, "tbc_test", %{verb: "breathing", asUser: "carla", params: params})

    assert valid.status == 200
    assert JSON.decode!(valid.resp_body)["result"]["reason"] == "running_turn"

    assert_receive {:call,
                    %{
                      verb: "breathing",
                      params: %{target_kind: "session", target_id: "breathing-router-target"}
                    }}

    for volunteered <- [
          %{sessionKey: target.session_key},
          %{sessionKey: "breathing-router-missing"},
          %{role: "breathing-router-missing-role"},
          %{userId: "breathing-router-missing-user"},
          %{target: "retired-target-shape"}
        ] do
      response =
        dispatch_cli(
          ctx,
          "tbc_test",
          Map.merge(%{verb: "breathing", asUser: "carla", params: params}, volunteered)
        )

      assert response.status == 400

      assert JSON.decode!(response.resp_body)["error"] == %{
               "code" => "invalid_message",
               "message" => "breathing takes no typed target"
             }

      refute_receive {:call, %{verb: "breathing"}}
    end
  end

  test "coordinator catch-up pages over unreadable holds and keeps owner scope", ctx do
    owner = "primary-hold-owner"
    other = "other-hold-owner"
    Devices.add_user(ctx.db, owner, false)
    Devices.add_user(ctx.db, other, false)

    file = fn owner, key, at ->
      assert {:ok, request} =
               DB.transaction(ctx.db, fn txn ->
                 Tightbeam.Escalation.file_coordinator_hold_in_txn(
                   txn,
                   owner,
                   key,
                   "Retain this hold?",
                   ["Keep", "Release"],
                   at
                 )
               end)

      request
    end

    first = file.(owner, "first", 100)
    broken = file.(owner, "broken", 200)
    last = file.(owner, "last", 300)
    _unrelated = file.(other, "hidden", 150)

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE decision_requests SET options='[]' WHERE id=?1", [broken.id])

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, observed_real_handlers(ctx))}

    run = fn owner, params ->
      dispatch_cli(ctx, "tbc_test", %{
        verb: "decision-requests-catchup",
        asUser: owner,
        params: params
      })
    end

    first_page = run.(owner, %{limit: 2})
    assert first_page.status == 200

    assert %{
             "result" => %{
               "decisionRequests" => [%{"id" => first_id, "sourceVersion" => first_version}],
               "partial" => true,
               "omissions" => [%{"requestId" => broken_id, "fields" => ["options"]}],
               "nextCursor" => %{"raisedAt" => 200, "requestId" => broken_id} = cursor
             }
           } = JSON.decode!(first_page.resp_body)

    assert first_id == first.id
    assert first_version == first.row_version
    assert broken_id == broken.id

    second_page = run.(owner, %{limit: 2, cursor: cursor})
    assert second_page.status == 200

    assert %{"result" => %{"decisionRequests" => [%{"id" => last_id}], "nextCursor" => nil}} =
             JSON.decode!(second_page.resp_body)

    assert last_id == last.id

    omitted_only = run.(owner, %{limit: 1, cursor: %{raisedAt: 100, requestId: first.id}})
    assert omitted_only.status == 200

    assert %{
             "result" => %{
               "decisionRequests" => [],
               "partial" => true,
               "nextCursor" => ^cursor
             }
           } = JSON.decode!(omitted_only.resp_body)

    assert run.(owner, %{limit: 101}).status == 400
    assert run.(owner, %{cursor: %{raisedAt: 50}}).status == 400
  end

  test "Chat assignment breathing request accepts the exact camelCase dispatch target", ctx do
    holder = create_session(ctx.db, "breathing-dialog-holder", "carla")

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt) VALUES ('asg_dialog','Dialog',?1,'carla',1)",
               [holder.session_key]
             )

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, observed_real_handlers(ctx))}

    body = %{
      verb: "breathing",
      asUser: "carla",
      params: %{targetKind: "assignment", targetId: "asg_dialog"}
    }

    response = dispatch_cli(ctx, "tbc_test", body)
    assert response.status == 200

    assert %{"result" => %{"schema" => "breathing-v1", "reason" => "no_current_path"}} =
             JSON.decode!(response.resp_body)

    assert {:ok, seq} =
             Tightbeam.Ledger.enqueue(ctx.db, %{
               session_key: holder.session_key,
               message_id: "dialog-linked-turn",
               origin: "user:carla",
               prompt: "Synthetic linked turn",
               assignment_id: "asg_dialog"
             })

    turn =
      conn(:get, "/api/turns/#{seq}")
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(ctx.opts))

    assert turn.status == 200

    assert %{"item" => %{"seq" => ^seq, "assignmentId" => "asg_dialog", "jobRef" => nil}} =
             JSON.decode!(turn.resp_body)
  end

  test "Chat assignment detail distinguishes a committed closure from absence and failure", ctx do
    holder = create_session(ctx.db, "card-detail-holder", "carla")
    Devices.add_user(ctx.db, "card-other-reader", false)

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt) " <>
                 "VALUES ('wi_card','Dialog','carla','carla',1)"
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,workItemId) " <>
                 "VALUES ('asg_card','Dialog',?1,'carla',1,'wi_card')",
               [holder.session_key]
             )

    assert {:ok, [%{assignment_id: "asg_card"}]} =
             DB.transaction(ctx.db, fn txn ->
               Assignments.interrupt_for_retire_in_txn(
                 txn,
                 holder.session_key,
                 "carla",
                 "user:carla"
               )
             end)

    read = fn id, user, opts ->
      conn(:get, "/api/assignments/#{id}?asUser=#{user}")
      |> put_req_header("authorization", "Bearer tbc_test")
      |> Router.call(Router.init(opts))
    end

    closed = read.("asg_card", "carla", ctx.opts)
    assert closed.status == 200

    assert %{
             "item" => %{
               "id" => "asg_card",
               "state" => "closed",
               "workItemId" => "wi_card",
               "holderKey" => "card-detail-holder",
               "rowVersion" => closed_version
             }
           } = JSON.decode!(closed.resp_body)

    assert closed_version > 1
    assert read.("asg_card", "card-other-reader", ctx.opts).status == 404
    assert read.("asg_missing", "carla", ctx.opts).status == 404

    fault =
      Keyword.put(ctx.opts, :core_detail_probe, fn
        "assignments", :serializer -> raise ArgumentError, "synthetic detail failure"
        _resource, _stage -> :ok
      end)

    failed = read.("asg_card", "carla", fault)
    assert failed.status == 500
    assert %{"error" => %{"code" => "projection_invalid"}} = JSON.decode!(failed.resp_body)
  end

  test "session and org credentials reserve process:tightbeam while other process origins attribute",
       ctx do
    target = create_session(ctx.db, "reserved-origin-target", "carla")
    session_credential = create_session(ctx.db, "process-wake-session", "carla")

    wake_handler = fn call ->
      wake =
        Wakes.schedule(ctx.db, %{
          session_key: call.session_key,
          target_role: nil,
          origin: call.origin,
          prompt: call.params.prompt,
          due_at: 0
        })

      send(self(), {:persisted_wake, wake})
      wake
    end

    handlers = ctx.opts |> Keyword.fetch!(:handlers) |> Map.put("wake", wake_handler)
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    rejected =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "wake",
        asProcess: "tightbeam",
        sessionKey: target.session_key,
        params: %{prompt: "forged"}
      })

    assert rejected.status == 403

    assert JSON.decode!(rejected.resp_body) == %{
             "error" => %{
               "code" => "reserved_origin",
               "message" => "process:tightbeam is reserved to the substrate"
             }
           }

    refute_received {:persisted_wake, _}
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM wakes")

    session_rejected =
      dispatch_cli(ctx, session_credential.cli_token, %{
        verb: "wake",
        asProcess: "tightbeam",
        sessionKey: target.session_key,
        params: %{prompt: "forged"}
      })

    assert session_rejected.status == 403

    assert JSON.decode!(session_rejected.resp_body) == %{
             "error" => %{
               "code" => "reserved_origin",
               "message" => "process:tightbeam is reserved to the substrate"
             }
           }

    refute_received {:persisted_wake, _}

    accepted =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "wake",
        asProcess: "ci",
        sessionKey: target.session_key,
        params: %{prompt: "build finished"}
      })

    assert accepted.status == 200
    assert_receive {:persisted_wake, %{origin: "process:ci", state: "pending"}}

    assert {:ok, [["process:ci", "pending"]]} =
             DB.query(ctx.db, "SELECT origin, state FROM wakes")

    session_accepted =
      dispatch_cli(ctx, session_credential.cli_token, %{
        verb: "wake",
        asProcess: "satellite-e2e",
        sessionKey: target.session_key,
        params: %{prompt: "build finished"}
      })

    assert session_accepted.status == 200
    assert_receive {:persisted_wake, %{origin: "process:satellite-e2e", state: "pending"}}

    assert {:ok, [["process:ci", "pending"], ["process:satellite-e2e", "pending"]]} =
             DB.query(ctx.db, "SELECT origin, state FROM wakes ORDER BY origin")
  end

  test "assign resolves a live-bound role and refuses unusable references", ctx do
    create_session(ctx.db, Org.personal_session_key("carla"), "carla")
    holder = create_session(ctx.db, "assign-holder", "carla")
    retired = create_session(ctx.db, "assign-retired", "carla")
    Roles.create!(ctx.db, "bound-assignment", "carla", holder.session_key)
    Roles.create!(ctx.db, "fallback-assignment", "carla", nil)
    Org.retire(ctx.db, retired.session_key, "user:carla", 1_000)

    assert dispatch_cli(ctx, "tbc_test", %{
             verb: "assign",
             asUser: "carla",
             role: "bound-assignment",
             params: %{subject: "x"}
           }).status == 200

    assert_receive {:call,
                    %{
                      verb: "assign",
                      session_key: "assign-holder",
                      target_role: "bound-assignment",
                      role_fallback: false
                    }}

    # Previously 200 on the owner's personal session with role_fallback: true —
    # the phantom role binding. The seam refuses it now.
    unbound =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "assign",
        asUser: "carla",
        role: "fallback-assignment",
        params: %{subject: "x"}
      })

    assert unbound.status == 400
    assert JSON.decode!(unbound.resp_body)["error"]["code"] == "no_live_role_holder"
    refute_receive {:call, %{verb: "assign", target_role: "fallback-assignment"}}

    for body <- [
          %{verb: "assign", asUser: "carla", role: "missing-assignment", params: %{subject: "x"}},
          %{verb: "assign", asUser: "carla", sessionKey: "missing", params: %{subject: "x"}}
        ] do
      response = dispatch_cli(ctx, "tbc_test", body)
      assert response.status == 404
      assert JSON.decode!(response.resp_body)["error"]["code"] == "not_found"
    end

    response =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "assign",
        asUser: "carla",
        sessionKey: retired.session_key,
        params: %{subject: "x"}
      })

    assert response.status == 400
    assert JSON.decode!(response.resp_body)["error"]["code"] == "session_retired"
  end

  # Assigning to a role with no live holder used to bind the owner's
  # personal session with holderFallback=1: an obligation on a session that is not
  # the role's holder and commonly not even the requested provider, while the
  # requester believed it dispatched. Both unbound and retired-holder shapes
  # are exercised below.
  #
  # Run against the REAL assign/dispatch handlers over a session-authenticated
  # request, because the claim is "no row", and a mocked handler writes none either
  # way. The positive control proves this same wiring DOES write a row for a live
  # holder, so the zero rows above it is the refusal and not dead plumbing.
  test "assign and dispatch refuse a role with no live holder and open no assignment", ctx do
    create_session(ctx.db, Org.personal_session_key("carla"), "carla")
    live = create_session(ctx.db, "live-holder", "carla")
    dead = create_session(ctx.db, "dead-holder", "carla")
    caller = create_session(ctx.db, "phantom-caller", "carla")

    Roles.create!(ctx.db, "live-role", "carla", live.session_key)
    Roles.create!(ctx.db, "unbound-role", "carla", nil)
    Roles.create!(ctx.db, "retired-role", "carla", dead.session_key)
    Roles.create!(ctx.db, "caller-role", "carla", caller.session_key)
    Org.retire(ctx.db, dead.session_key, "user:carla", 1_000)

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, observed_real_handlers(ctx))}

    for verb <- ["assign", "dispatch"], role <- ["unbound-role", "retired-role"] do
      response =
        dispatch_session(ctx, caller, %{
          verb: verb,
          role: role,
          params: %{subject: "phantom #{verb} on #{role}", brief: "Bind no ghost."}
        })

      assert response.status == 400

      assert JSON.decode!(response.resp_body)["error"] == %{
               "code" => "no_live_role_holder",
               "message" =>
                 "role #{role} has no live bound session; spawn one and bind the role, " <>
                   "or target an active sessionKey"
             }

      refute_receive {:call, %{verb: ^verb}}
    end

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM assignments")

    accepted =
      dispatch_session(ctx, caller, %{
        verb: "assign",
        role: "live-role",
        params: %{subject: "work a live holder can actually do"}
      })

    assert accepted.status == 200
    assert_receive {:call, %{verb: "assign", session_key: "live-holder", role_fallback: false}}

    assert {:ok, [["live-holder", "live-role", 0]]} =
             DB.query(ctx.db, "SELECT holderKey, holderRole, holderFallback FROM assignments")
  end

  test "acting as a role requires its active binding", ctx do
    holder =
      Org.create(ctx.db, %{
        session_key: "holder",
        display_name: "Holder",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    Roles.create!(ctx.db, "held", "carla", holder.session_key)
    Roles.create!(ctx.db, "vacant", "carla", nil)

    held = dispatch_as_role(ctx, "held")
    assert held.status == 200
    assert_receive {:call, %{origin: "agent:held"}}

    vacant = dispatch_as_role(ctx, "vacant")
    assert vacant.status == 400
    assert JSON.decode!(vacant.resp_body)["error"]["message"] =~ "vacant"
  end

  # The credential kind reaches the client as "apiKey", and it is NOT the
  # camelizer that makes it so. `wire_value/1` lower-camelizes KEYS only; an atom
  # VALUE encodes verbatim. This pins that fact, so the day someone "simplifies"
  # Gateway.wire_credential_kind/1 into an atom passthrough, this goes red here
  # rather than silently shipping "api_key" to a decoder that has no case for it.
  test "the wire camelizes keys but never values, so the credential kind is a literal", ctx do
    Org.create(ctx.db, %{
      session_key: "k1",
      display_name: "Kind",
      owner_user_id: ctx.device.user_id,
      origin: "user:#{ctx.device.user_id}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("claude-sonnet-5")
    })

    opts =
      Keyword.put(ctx.opts, :session_status, fn _key ->
        %{sessionKey: "k1", display: %{credential_kind: :api_key}}
      end)

    conn =
      Plug.Test.conn(:get, "/api/session-status?sessionKey=k1")
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> ctx.device.token)
      |> Router.call(Router.init(opts))

    assert conn.status == 200

    # The KEY camelized (credential_kind -> credentialKind). The VALUE did not:
    # the atom shipped verbatim as "api_key", which is not a kind the client
    # knows. That is the whole reason `Gateway.wire_credential_kind/1` emits the
    # literal instead of leaning on this transform.
    assert conn.resp_body =~ ~s("credentialKind":"api_key")
    refute conn.resp_body =~ "apiKey"
  end

  test "session-status returns switchable IDs only inside its existing owner/admin scope", ctx do
    session_key = "switchable-model-owner"
    create_session(ctx.db, session_key, ctx.device.user_id)
    parent = self()

    opts =
      ctx.opts
      |> Keyword.put(:session_status, fn key ->
        send(parent, {:session_status_read, key})
        %{sessionKey: key}
      end)
      |> Keyword.put(:switchable_model_status, fn key ->
        send(parent, {:switchable_model_status_read, key})
        %{status: "available", ids: ["claude-opus-5-5[1m]"]}
      end)

    owner_response =
      conn(:get, "/api/session-status?sessionKey=#{session_key}&switchableModelsOnly=true")
      |> put_req_header("authorization", "Bearer " <> ctx.device.token)
      |> Router.call(Router.init(opts))

    assert owner_response.status == 200

    assert JSON.decode!(owner_response.resp_body) == %{
             "status" => "available",
             "ids" => ["claude-opus-5-5[1m]"]
           }

    assert_receive {:switchable_model_status_read, ^session_key}
    refute_receive {:session_status_read, ^session_key}

    {:pending, _device} =
      Devices.pair(ctx.db, %{
        device_id: "switchable-model-foreign-device",
        claimed_name: "Switchable model foreign reader",
        platform: nil,
        model: nil
      })

    foreign =
      Devices.approve(
        ctx.db,
        "switchable-model-foreign-device",
        "switchable-model-foreign-user"
      )

    foreign_response =
      conn(:get, "/api/session-status?sessionKey=#{session_key}&switchableModelsOnly=true")
      |> put_req_header("authorization", "Bearer " <> foreign.token)
      |> Router.call(Router.init(opts))

    assert foreign_response.status == 404
    refute_receive {:switchable_model_status_read, ^session_key}
    refute_receive {:session_status_read, ^session_key}

    _ = Devices.set_user_admin(ctx.db, "switchable-model-foreign-user", true)

    admin_response =
      conn(:get, "/api/session-status?sessionKey=#{session_key}&switchableModelsOnly=true")
      |> put_req_header("authorization", "Bearer " <> foreign.token)
      |> Router.call(Router.init(opts))

    assert admin_response.status == 200
    assert_receive {:switchable_model_status_read, ^session_key}
  end

  test "production discovery reader skips a cold Codex process through the owner route", ctx do
    session_key = "cold-codex-discovery"

    Org.create(ctx.db, %{
      session_key: session_key,
      display_name: session_key,
      owner_user_id: ctx.device.user_id,
      origin: "user:#{ctx.device.user_id}",
      archetype: "default",
      host: "testhost",
      harness: "codex",
      provider: "openai",
      model: Model.new("gpt-5.6-sol")
    })

    coordinator = start_supervised!({ColdDiscoveryCoordinatorStub, self()})
    readers = Gateway.session_status_readers(ctx.db, %{adapter_coordinator: coordinator})
    opts = Keyword.put(ctx.opts, :switchable_model_status, readers.switchable_model_status)

    response =
      conn(:get, "/api/session-status?sessionKey=#{session_key}&switchableModelsOnly=true")
      |> put_req_header("authorization", "Bearer " <> ctx.device.token)
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert JSON.decode!(response.resp_body) == %{"status" => "unavailable", "ids" => []}
    assert_receive {:discovery_ready_lookup, {:codex, "shared", "testhost"}}

    # The production callback asks only for a ready instance. No adapter
    # checkout means no ACP child, session/new, or Codex readiness prompt.
    refute_receive {:discovery_cold_checkout, _key}
  end

  test "session status uses the attributed user for a Chat service read", ctx do
    Devices.add_user(ctx.db, "status-owner", false)
    Devices.add_user(ctx.db, "status-other", false)
    session = create_session(ctx.db, "chat-status", "status-owner")
    path = "/api/session-status?sessionKey=#{session.session_key}"

    projection = %{
      sessionKey: session.session_key,
      display: %{harness: "claude", model: "fable"},
      lastTurnError: "model refused",
      roleModelChoices: [%{harness: "codex", model: "alternate"}]
    }

    opts = Keyword.put(ctx.opts, :session_status, fn _key -> projection end)

    get = fn suffix, token ->
      conn(:get, path <> suffix)
      |> put_req_header("authorization", "Bearer #{token}")
      |> Router.call(Router.init(opts))
    end

    response = get.("&asUser=status-owner", "tbc_test")
    assert response.status == 200
    assert JSON.decode!(response.resp_body) == JSON.decode!(JSON.encode!(projection))

    assert get.("&asUser=status-owner&switchableModelsOnly=true", "tbc_test").status == 401
    assert get.("&asUser=status-other", "tbc_test").status == 404
    assert get.("&asUser=missing-user", "tbc_test").status == 404
    assert get.("", "tbc_test").status == 400
    assert get.("&asUser=status-owner", session.cli_token).status == 401
    assert get.("&asUser=status-owner", "wrong-token").status == 401
  end

  test "facts-read routes as a read verb and list sessions use createdAt on the wire", ctx do
    parent = self()

    facts_opts =
      with_handler(ctx.opts, "facts-read", fn call ->
        send(parent, {:call, call})
        %{exists: false, fact: nil}
      end)

    facts =
      dispatch_cli(%{ctx | opts: facts_opts}, "tbc_test", %{
        verb: "facts-read",
        asUser: "carla",
        params: %{kind: "tour-given", scope: "agent:tour:app"}
      })

    assert facts.status == 200

    assert_receive {:call,
                    %{
                      verb: "facts-read",
                      params: %{kind: "tour-given", scope: "agent:tour:app"}
                    }}

    assert JSON.decode!(facts.resp_body)["result"] == %{"exists" => false, "fact" => nil}

    assignment_opts =
      with_handler(ctx.opts, "assignment-get", fn call ->
        send(parent, {:assignment_call, call})
        %{accepted: true}
      end)

    assignment =
      dispatch_cli(%{ctx | opts: assignment_opts}, "tbc_test", %{
        verb: "assignment-get",
        asUser: "carla",
        params: %{assignmentId: "assignment-example", factId: 42}
      })

    assert assignment.status == 200

    assert_receive {:assignment_call,
                    %{
                      verb: "assignment-get",
                      params: %{assignment_id: "assignment-example", fact_id: 42}
                    }}

    assert JSON.decode!(assignment.resp_body)["result"] == %{"accepted" => true}

    list_opts =
      with_handler(ctx.opts, "inspect", fn _call ->
        %{sessions: [%{session_key: "agent:tour:app", created_at: 123}]}
      end)

    list =
      dispatch_cli(%{ctx | opts: list_opts}, "tbc_test", %{
        verb: "inspect",
        asUser: "carla"
      })

    assert %{"createdAt" => 123} =
             JSON.decode!(list.resp_body)["result"]["sessions"] |> List.first()

    refute JSON.decode!(list.resp_body)["result"]["sessions"]
           |> List.first()
           |> Map.has_key?("created_at")
  end

  test "read-marker verbs use the user credential owner through agent dispatch", ctx do
    owner = "nora"
    Devices.add_user(ctx.db, owner, false)

    unique = System.unique_integer([:positive])
    device_id = "read-marker-device-#{unique}"

    {:pending, _device} =
      Devices.pair(ctx.db, %{
        device_id: device_id,
        claimed_name: "Nora",
        platform: nil,
        model: nil
      })

    device = Devices.approve(ctx.db, device_id, owner)
    session = create_session(ctx.db, "chat:thread #{unique}", owner)
    scope_key = "#{session.session_key}:session-read-position"
    encoded_scope_key = URI.encode(scope_key, &URI.char_unreserved?/1)
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
    opts = Keyword.put(ctx.opts, :handlers, handlers)

    dispatch = fn verb, params ->
      conn(:post, "/agent/dispatch", JSON.encode!(%{"verb" => verb, "params" => params}))
      |> put_req_header("authorization", "Bearer #{device.token}")
      |> Router.call(Router.init(opts))
    end

    get_marker = fn ->
      conn(:get, "/api/read-markers/#{encoded_scope_key}")
      |> put_req_header("authorization", "Bearer #{device.token}")
      |> Router.call(Router.init(opts))
    end

    missing = get_marker.()
    assert missing.status == 404
    assert JSON.decode!(missing.resp_body)["error"]["code"] == "not_found"

    first =
      dispatch.("read-marker-set", %{
        "scopeKey" => scope_key,
        "marker" => 0,
        "expectedCurrent" => nil
      })

    assert first.status == 200, first.resp_body
    first_result = JSON.decode!(first.resp_body)["result"]
    assert first_result["userId"] == owner
    assert first_result["readMarker"]["userId"] == owner
    assert first_result["readMarker"]["scopeKey"] == scope_key
    assert first_result["readMarker"]["marker"] == 0

    null_conflict =
      dispatch.("read-marker-set", %{
        "scopeKey" => scope_key,
        "marker" => 8,
        "expectedCurrent" => nil
      })

    assert JSON.decode!(null_conflict.resp_body)["error"]["code"] == "read_marker_conflict"

    stale_conflict =
      dispatch.("read-marker-set", %{
        "scopeKey" => scope_key,
        "marker" => 8,
        "expectedCurrent" => 7
      })

    assert JSON.decode!(stale_conflict.resp_body)["error"]["code"] == "read_marker_conflict"

    unconditional = dispatch.("read-marker-set", %{"scopeKey" => scope_key, "marker" => 12})
    assert unconditional.status == 200, unconditional.resp_body

    current = get_marker.()
    assert current.status == 200, current.resp_body

    assert %{
             "item" => %{
               "userId" => ^owner,
               "scopeKey" => ^scope_key,
               "marker" => 12
             }
           } = JSON.decode!(current.resp_body)

    cleared = dispatch.("read-marker-clear", %{"scopeKey" => scope_key})
    assert cleared.status == 200, cleared.resp_body
    assert JSON.decode!(cleared.resp_body)["result"]["readMarker"]["marker"] == nil

    after_clear = get_marker.()
    assert after_clear.status == 200, after_clear.resp_body

    assert %{
             "item" => %{
               "userId" => ^owner,
               "scopeKey" => ^scope_key,
               "marker" => nil
             }
           } = JSON.decode!(after_clear.resp_body)

    assert JSON.decode!(dispatch.("inspect", %{}).resp_body)["error"]["code"] ==
             "auth_failed"

    cli_ctx = %{ctx | opts: opts}

    # An agent session credential never sets a user's read marker.
    for verb <- ["read-marker-set", "read-marker-clear"] do
      denied =
        dispatch_cli(cli_ctx, session.cli_token, %{
          verb: verb,
          asUser: owner,
          params: %{scopeKey: scope_key, marker: 8}
        })

      assert denied.status == 400
      assert JSON.decode!(denied.resp_body)["error"]["code"] == "invalid_message"
    end

    # The org CLI token must name the user it acts as.
    unnamed =
      dispatch_cli(cli_ctx, ctx.opts[:cli_token], %{
        verb: "read-marker-set",
        params: %{scopeKey: scope_key, marker: 8}
      })

    assert unnamed.status >= 400
    assert get_marker.().status == 200
    assert JSON.decode!(get_marker.().resp_body)["item"]["marker"] == nil

    # The Chat server's single REST sign-in: the org CLI token plus `asUser`,
    # with no paired device.
    org_set =
      dispatch_cli(cli_ctx, ctx.opts[:cli_token], %{
        verb: "read-marker-set",
        asUser: owner,
        params: %{scopeKey: scope_key, marker: 21}
      })

    assert org_set.status == 200, org_set.resp_body
    assert JSON.decode!(org_set.resp_body)["result"]["userId"] == owner
    assert JSON.decode!(get_marker.().resp_body)["item"]["marker"] == 21

    org_clear =
      dispatch_cli(cli_ctx, ctx.opts[:cli_token], %{
        verb: "read-marker-clear",
        asUser: owner,
        params: %{scopeKey: scope_key}
      })

    assert org_clear.status == 200, org_clear.resp_body
    assert JSON.decode!(get_marker.().resp_body)["item"]["marker"] == nil
  end

  test "artifact verbs are agent verbs and recording binds the authenticated session caller",
       ctx do
    session = create_session(ctx.db, "artifact-writer", "carla")
    Roles.create!(ctx.db, "artifact-writer", "carla", session.session_key)

    recorded =
      dispatch_cli(ctx, session.cli_token, %{
        verb: "artifact-record",
        params: %{kind: "spec", title: "Design", originPath: "spec.md"}
      })

    assert recorded.status == 200

    assert_receive {:call,
                    %{
                      verb: "artifact-record",
                      principal: {:session, "artifact-writer"},
                      session_key: "artifact-writer",
                      params: %{kind: "spec", title: "Design", origin_path: "spec.md"}
                    }}

    assert JSON.decode!(recorded.resp_body)["result"]["createdBySession"] == "artifact-writer"

    for {verb, params} <- [
          {"artifact-get", %{artifactId: "art_12345678"}},
          {"artifacts", %{workItemId: "wi_1", sessionKey: "artifact-writer", kind: "spec"}}
        ] do
      response = dispatch_cli(ctx, "tbc_test", %{verb: verb, asUser: "carla", params: params})

      assert response.status == 200
      assert_receive {:call, %{verb: ^verb}}
    end

    missing =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "artifact-get",
        asUser: "carla",
        params: %{artifactId: "missing", returnCode: "not_found"}
      })

    assert missing.status == 404
    assert JSON.decode!(missing.resp_body)["error"]["code"] == "not_found"
  end

  test "artifact content fetch authenticates and applies existing artifact visibility without origin paths",
       ctx do
    writer = create_session(ctx.db, "fetch-writer", "carla")
    stranger = create_session(ctx.db, "fetch-stranger", "nora")
    workspace_owner = create_session(ctx.db, "fetch-workspace-owner", writer.owner_user_id)
    Roles.create!(ctx.db, "fetch-writer-role", "carla", writer.session_key)
    Roles.create!(ctx.db, "fetch-stranger-role", "nora", stranger.session_key)

    :ok =
      DB.execute(
        ctx.db,
        "INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt) VALUES('wi_fetch','Fetch','carla','carla',1)"
      )

    start_supervised!({Task.Supervisor, name: Tightbeam.TurnTaskSupervisor})

    config = %{
      db: ctx.db,
      base_dir: ctx.base_dir,
      workspace_archive_reserve_bytes: 0,
      workspace_archive_reserve_percent: 0,
      workspace_cleanup_runner: &Tightbeam.WorkspaceCleanup.system_runner/3
    }

    workspace = Tightbeam.Placement.workdir_path(config, workspace_owner)
    File.mkdir_p!(workspace)
    bytes = <<0, 255, 128, 10>>
    File.write!(Path.join(workspace, "bytes.dat"), bytes)

    artifact =
      Tightbeam.Artifacts.record(ctx.db, %{
        principal: {:session, writer.session_key},
        session_key: writer.session_key,
        params: %{
          kind: "data",
          title: "Bytes",
          origin_path: Path.join(workspace, "bytes.dat"),
          content_base64: Base.encode64(bytes),
          work_item_id: "wi_fetch"
        }
      })

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey=?1", [
               workspace_owner.session_key
             ])

    assert %{status: "completed"} =
             Tightbeam.WorkspaceCleanup.process_session(
               config,
               ctx.db,
               workspace_owner.session_key
             )

    refute File.exists?(workspace)
    archived = Tightbeam.Artifacts.get(ctx.db, artifact.artifact_id)
    body = %{verb: "artifact-content-fetch", params: %{artifactId: artifact.artifact_id}}
    changed = "changed after it was recorded"
    File.write!(archived.home, changed)
    mismatch = dispatch_cli(ctx, writer.cli_token, body)
    assert mismatch.status == 200
    assert %{"result" => captured} = JSON.decode!(mismatch.resp_body)
    assert captured["source"] == "stored_content"
    assert captured["verificationStatus"] == "match"
    assert captured["contentBase64"] == Base.encode64(bytes)
    details = captured["archiveVerification"]
    assert details["verificationStatus"] == "mismatch"
    assert details["message"] =~ "recorded sha does not match current bytes"
    assert details["expectedSha256"] == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    assert details["observedSha256"] ==
             Base.encode16(:crypto.hash(:sha256, changed), case: :lower)

    refute Map.has_key?(details, "contentBase64")

    File.rm!(archived.home)
    assert Tightbeam.Artifacts.release(ctx.db, artifact.artifact_id).state == "released"

    expected = %{
      "artifactId" => artifact.artifact_id,
      "contentSha256" => Base.encode16(:crypto.hash(:sha256, bytes), case: :lower),
      "contentSize" => byte_size(bytes),
      "contentBase64" => Base.encode64(bytes)
    }

    for {token, request} <- [
          {writer.cli_token, body},
          {"tbc_test", Map.put(body, :asUser, "carla")}
        ] do
      response = dispatch_cli(ctx, token, request)
      assert response.status == 200
      assert JSON.decode!(response.resp_body) == %{"result" => expected}
    end

    cross_session = dispatch_cli(ctx, stranger.cli_token, body)

    missing =
      dispatch_cli(ctx, stranger.cli_token, put_in(body, [:params, :artifactId], "art_missing"))

    assert cross_session.status == 200
    assert JSON.decode!(cross_session.resp_body) == %{"result" => expected}
    assert missing.status == 404

    hidden_user = dispatch_cli(ctx, "tbc_test", Map.put(body, :asUser, "nora"))
    assert hidden_user.status == 404
    assert hidden_user.resp_body == missing.resp_body

    # Resolve admin standing from the same stored user used by artifact detail,
    # not from command params. The artifact remains owned by carla throughout.
    Tightbeam.Devices.add_user(ctx.db, "nora", true)
    assert %{is_admin: true} = Tightbeam.Devices.user(ctx.db, "nora")

    assert %{artifact_id: id} =
             Tightbeam.StateResources.query_artifact(ctx.db, %{
               key: artifact.artifact_id,
               principal: %{kind: "user", id: "nora", is_admin: true}
             })

    assert id == artifact.artifact_id
    admin = dispatch_cli(ctx, "tbc_test", Map.put(body, :asUser, "nora"))
    assert admin.status == 200
    assert JSON.decode!(admin.resp_body) == %{"result" => expected}

    assert dispatch_cli(ctx, stranger.cli_token, put_in(body, [:params, :isAdmin], true)).status ==
             400

    assert dispatch_cli(ctx, "invalid-bearer", body).status == 401
    assert dispatch_cli(ctx, "tbc_test", Map.put(body, :asProcess, "fixture")).status == 200
    assert dispatch_cli(ctx, writer.cli_token, Map.put(body, :sessionKey, nil)).status == 400

    assert dispatch_cli(ctx, writer.cli_token, put_in(body, [:params, :originPath], "/not/read")).status ==
             400
  end

  test "direct process ownership is data and actor provenance stays in events", ctx do
    law = load_terminal_reactions!(ctx)

    Tightbeam.Rules.load!(
      law,
      Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir}) |> Map.keys()
    )

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, observed_real_handlers(ctx))}
    holder = create_session(ctx.db, "process-task-holder", "carla")
    create_session(ctx.db, Org.personal_session_key("carla"), "carla")

    invoke = fn verb, params, target ->
      body = %{verb: verb, asProcess: "automation", params: params}
      body = if target, do: Map.put(body, :sessionKey, target), else: body
      response = dispatch_cli(ctx, "tbc_test", body)
      assert response.status == 200, response.resp_body
      JSON.decode!(response.resp_body)["result"]
    end

    missing =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "work-item-create",
        asProcess: "automation",
        params: %{title: "Process work"}
      })

    assert JSON.decode!(missing.resp_body)["error"]["code"] == "owner_required"

    unknown =
      dispatch_cli(ctx, "tbc_test", %{
        verb: "work-item-create",
        asProcess: "automation",
        params: %{title: "Process work", ownerUserId: "missing"}
      })

    assert JSON.decode!(unknown.resp_body)["error"]["code"] == "unknown_user"

    item = invoke.("work-item-create", %{title: "Process work", ownerUserId: "carla"}, nil)
    assert item["ownerUserId"] == "carla"
    assert item["createdByUser"] == nil
    assert item["createdBySession"] == nil

    invoke.(
      "work-item-update",
      %{workItemId: item["id"], deliveryOwnerSessionKey: holder.session_key},
      nil
    )

    handoff =
      invoke.(
        "work-item-handoff",
        %{
          title: "Process handoff",
          ownerUserId: "carla",
          deliveryOwnerSessionKey: holder.session_key,
          brief: "Deliver this outcome"
        },
        nil
      )

    assert handoff["workItem"]["ownerUserId"] == "carla"
    assert handoff["workItem"]["createdByUser"] == nil
    assert handoff["workItem"]["createdBySession"] == nil

    role =
      invoke.(
        "role-create",
        %{name: "process-office", ownerUserId: "carla", bind: holder.session_key},
        nil
      )

    assert role["role"]["ownerUserId"] == "carla"
    invoke.("role-rm", %{name: "process-office"}, nil)

    assignment =
      invoke.(
        "assign",
        %{subject: "Process task", workItemId: item["id"], effectKind: "evidence"},
        holder.session_key
      )

    assert assignment["openedByUser"] == nil
    assert assignment["openedBySession"] == nil

    verdict =
      invoke.(
        "attest",
        %{
          assignmentId: assignment["id"],
          kind: "verdict",
          verdictKind: "waiting",
          note: "Process observed state"
        },
        nil
      )

    assert verdict["attest"]["byUser"] == nil
    assert verdict["attest"]["bySession"] == nil

    session_opened =
      dispatch_cli(ctx, holder.cli_token, %{
        verb: "assign",
        sessionKey: holder.session_key,
        params: %{subject: "Session-opened task", workItemId: item["id"], effectKind: "evidence"}
      })

    assert session_opened.status == 200, session_opened.resp_body
    session_assignment = JSON.decode!(session_opened.resp_body)["result"]

    # R01 notifies an opener for blockers, while ordinary unlinked verdicts stay quiet.
    process_notice =
      invoke.(
        "attest",
        %{
          assignmentId: session_assignment["id"],
          kind: "verdict",
          verdictKind: "blocked",
          note: "Process blocker"
        },
        nil
      )

    assert process_notice["attest"]["byUser"] == nil
    assert process_notice["attest"]["bySession"] == nil
    assert process_notice["attest"]["verdictKind"] == "blocked"

    assert {:ok, [["process:automation", nil]]} =
             DB.query(
               ctx.db,
               "SELECT origin, creatorSessionKey FROM wakes WHERE assignmentId=?1 AND origin='process:automation'",
               [session_assignment["id"]]
             )

    updated = invoke.("work-item-update", %{workItemId: item["id"], body: "Process edit"}, nil)
    assert updated["bodyUpdate"]["updatedByUser"] == nil
    assert updated["bodyUpdate"]["updatedBySession"] == nil

    topline =
      invoke.(
        "topline-create",
        %{title: "Process objective", idempotencyKey: "process-topline", ownerUserId: "carla"},
        nil
      )

    assert topline["topline"]["ownerUserId"] == "carla"
    assert topline["topline"]["createdActor"] == %{"kind" => "process", "ref" => "automation"}

    renamed =
      invoke.(
        "topline-update",
        %{
          toplineId: topline["topline"]["id"],
          title: "Updated process objective",
          reason: "new objective",
          idempotencyKey: "process-topline-update"
        },
        nil
      )

    assert renamed["topline"]["title"] == "Updated process objective"

    assert {:ok, rows} =
             DB.query(
               ctx.db,
               "SELECT verb,origin,principal,payload FROM events WHERE kind='verb' AND principal='process:automation'"
             )

    for {verb, id} <- [
          {"work-item-create", item["id"]},
          {"work-item-handoff", handoff["workItem"]["id"]},
          {"role-create", "process-office"},
          {"role-rm", "process-office"},
          {"assign", assignment["id"]},
          {"attest", verdict["attest"]["id"]},
          {"work-item-update", item["id"]}
        ] do
      assert Enum.any?(rows, fn [v, origin, principal, payload] ->
               v == verb and origin == "process:automation" and principal == "process:automation" and
                 String.contains?(payload, id)
             end)
    end

    lifecycle =
      invoke.(
        "assign",
        %{subject: "Process lifecycle", workItemId: item["id"], effectKind: "evidence"},
        holder.session_key
      )

    blocked_response =
      dispatch_cli(ctx, holder.cli_token, %{
        verb: "attest",
        params: %{
          assignmentId: lifecycle["id"],
          kind: "cannot-proceed",
          note: "Needs a response"
        }
      })

    assert blocked_response.status == 200, blocked_response.resp_body
    blocked = JSON.decode!(blocked_response.resp_body)["result"]
    assert blocked["cannotProceed"]["openerRef"] == nil
    assert blocked["cannotProceed"]["disposerRef"] == nil
    assert blocked["decisionWake"]["sessionKey"] == Org.personal_session_key("carla")
    assert blocked["attest"]["bySession"] == holder.session_key

    answered =
      invoke.("answer", %{request: blocked["decisionRequest"]["id"], answer: "Resume"}, nil)

    assert answered["answeredBy"] == "process:automation"

    completed_response =
      dispatch_cli(ctx, holder.cli_token, %{
        verb: "attest",
        params: %{
          assignmentId: lifecycle["id"],
          kind: "completion",
          note: "Finished"
        }
      })

    assert completed_response.status == 200, completed_response.resp_body
    completed = JSON.decode!(completed_response.resp_body)["result"]
    assert completed["assignment"]["outcome"] == "completed"

    assert {:ok, [[nil, nil, holder_key]]} =
             DB.query(
               ctx.db,
               "SELECT openedByUser,openedBySession,closedBySession FROM assignments WHERE id=?1",
               [lifecycle["id"]]
             )

    assert holder_key == holder.session_key

    assert {:ok, {:ok, terminal}} =
             DB.transaction(
               ctx.db,
               &Wakes.admit_terminal_notification_in_txn(&1, lifecycle["id"])
             )

    assert terminal.assignment_id == lifecycle["id"]
    assert terminal.owner_user_id == "carla"

    revoked =
      invoke.(
        "revoke-assignment",
        %{assignmentId: assignment["id"], reason: "Process work finished"},
        nil
      )

    assert revoked["outcome"] == "revoked"
    assert revoked["closedByUser"] == nil
    assert revoked["closedBySession"] == nil

    assert invoke.(
             "revoke-assignment",
             %{assignmentId: assignment["id"], reason: "Process work finished"},
             nil
           ) == revoked

    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)
  end

  for personal_session? <- [true, false] do
    @personal_session personal_session?
    test "itemless process assignment uses explicit notice owner, personal session=#{@personal_session}",
         ctx do
      load_terminal_reactions!(ctx)
      ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, observed_real_handlers(ctx))}
      holder = create_session(ctx.db, "itemless-process-holder", "nora")
      personal = Org.personal_session_key("carla")
      if @personal_session, do: create_session(ctx.db, personal, "carla")

      body = %{
        verb: "assign",
        asProcess: "automation",
        sessionKey: holder.session_key,
        params: %{
          subject: "Itemless task",
          ownerUserId: "carla",
          effectKind: "coordination",
          idempotencyKey: "itemless-process"
        }
      }

      response = dispatch_cli(ctx, "tbc_test", body)
      assert response.status == 200, response.resp_body
      assignment = JSON.decode!(response.resp_body)["result"]
      assert assignment["openedByUser"] == nil
      assert assignment["openedBySession"] == nil
      assert assignment["workItemId"] == nil

      replay = dispatch_cli(ctx, "tbc_test", put_in(body, [:params, :ownerUserId], "nora"))
      assert replay.status == 200, replay.resp_body
      assert JSON.decode!(replay.resp_body)["result"]["id"] == assignment["id"]

      assert {:ok, event} =
               DB.transaction(ctx.db, fn txn ->
                 Tightbeam.Assignments.process_event_in_txn(txn, assignment["id"])
               end)

      assert event["principal"] == "process:automation"
      assert event["ownerUserId"] == "carla"

      blocked =
        dispatch_cli(ctx, holder.cli_token, %{
          verb: "attest",
          params: %{
            assignmentId: assignment["id"],
            kind: "cannot-proceed",
            note: "Need owner input"
          }
        })

      assert blocked.status == 200, blocked.resp_body
      blocked = JSON.decode!(blocked.resp_body)["result"]
      assert blocked["cannotProceed"]["openerRef"] == nil
      assert blocked["decisionRequest"]["expecterUserId"] == "carla"
      assert blocked["decisionWake"]["sessionKey"] == personal

      answered =
        dispatch_cli(ctx, "tbc_test", %{
          verb: "answer",
          asProcess: "automation",
          params: %{request: blocked["decisionRequest"]["id"], answer: "Continue"}
        })

      assert answered.status == 200, answered.resp_body
      assert JSON.decode!(answered.resp_body)["result"]["answeredBy"] == "process:automation"

      completed =
        dispatch_cli(ctx, holder.cli_token, %{
          verb: "attest",
          params: %{assignmentId: assignment["id"], kind: "completion", note: "Done"}
        })

      assert completed.status == 200, completed.resp_body

      assert {:ok, {:ok, terminal}} =
               DB.transaction(ctx.db, fn txn ->
                 Tightbeam.Wakes.admit_terminal_notification_in_txn(txn, assignment["id"])
               end)

      assert terminal.session_key == personal
      assert terminal.owner_user_id == "carla"
      assert terminal.prompt =~ ~s(opened_by_kind="process")
      assert terminal.prompt =~ ~s(opened_by_id="automation")
      assert terminal.assignment_id == assignment["id"]
    end
  end

  test "roleless and multi-role credentials write ordinary and admin rows as the agent", ctx do
    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, observed_real_handlers(ctx))}

    for role_count <- [0, 2], process <- [nil, "automation", "as-user"] do
      key = "agent:fixture:#{role_count}:#{process || "default"}"
      session = create_session(ctx.db, key, "carla")

      if role_count == 2 do
        Roles.create!(ctx.db, "first-#{process}", "carla", key)
        Roles.create!(ctx.db, "second-#{process}", "carla", key)
      end

      dispatch = fn body ->
        body =
          case process do
            "as-user" -> Map.put(body, :asUser, "another-owner")
            nil -> body
            name -> Map.put(body, :asProcess, name)
          end

        response = dispatch_cli(ctx, session.cli_token, body)
        assert response.status == 200, response.resp_body
        JSON.decode!(response.resp_body)["result"]
      end

      item =
        dispatch.(%{
          verb: "work-item-create",
          params: %{title: "Agent work", body: "Before", ownerUserId: "another-owner"}
        })

      assert item["createdBySession"] == key
      assert item["createdByUser"] == nil
      assert item["ownerUserId"] == "carla"

      diagnostic_body = %{sessionKey: key}

      diagnostic_body =
        case process do
          "as-user" -> Map.put(diagnostic_body, :asUser, "another-owner")
          nil -> diagnostic_body
          name -> Map.put(diagnostic_body, :asProcess, name)
        end

      diagnostic =
        conn(:post, "/agent/session-diagnose", JSON.encode!(diagnostic_body))
        |> put_req_header("authorization", "Bearer #{session.cli_token}")
        |> put_req_header(
          "x-tightbeam-cli-version",
          Tightbeam.CliCompatibility.required_version()
        )
        |> Router.call(Router.init(ctx.opts))

      assert diagnostic.status == 200, diagnostic.resp_body
      assert JSON.decode!(diagnostic.resp_body)["result"]["sessionKey"] == key

      assignment =
        dispatch.(%{
          verb: "assign",
          sessionKey: key,
          params: %{subject: "Agent task", workItemId: item["id"], effectKind: "evidence"}
        })

      assert assignment["openedBySession"] == key
      assert assignment["openedByUser"] == nil

      result =
        dispatch.(%{
          verb: "attest",
          params: %{assignmentId: assignment["id"], kind: "progress", note: "Acted as myself"}
        })

      assert result["attest"]["bySession"] == key
      assert result["attest"]["byUser"] == nil

      updated =
        dispatch.(%{
          verb: "work-item-update",
          params: %{workItemId: item["id"], body: "After"}
        })

      assert updated["bodyUpdate"]["updatedBySession"] == key
      assert updated["bodyUpdate"]["updatedByUser"] == nil

      dispatch.(%{verb: "add-user", params: %{userId: "guest-#{role_count}-#{process}"}})

      expected_origin =
        if process && process != "as-user", do: "process:#{process}", else: "agent:#{key}"

      assert {:ok, rows} =
               DB.query(
                 ctx.db,
                 "SELECT origin,principal FROM events WHERE principal=?1 AND kind='verb'",
                 ["session:#{key}"]
               )

      assert length(rows) >= 5
      assert Enum.all?(rows, &(&1 == [expected_origin, "session:#{key}"]))
    end
  end

  test "session bearer supplies an exact agent identity independent of role count",
       ctx do
    holder = create_session(ctx.db, "holder-token", "carla")
    sibling = create_session(ctx.db, "sibling-token", "nora")

    main =
      create_session(ctx.db, Org.personal_session_key("carla"), "carla",
        is_built_in: true,
        kind: "main"
      )

    main_key = main.session_key
    roleless = create_session(ctx.db, "roleless-token", "carla")
    several = create_session(ctx.db, "several-token", "carla")

    Roles.create!(ctx.db, "held", "carla", holder.session_key)
    Roles.create!(ctx.db, "sibling", "nora", sibling.session_key)
    Roles.create!(ctx.db, "fallback", "nora", nil)
    Roles.create!(ctx.db, "alpha", "carla", several.session_key)
    Roles.create!(ctx.db, "beta", "carla", several.session_key)

    assert dispatch_cli(ctx, holder.cli_token, %{verb: "inspect", as: "held"}).status == 200

    assert_receive {:call,
                    %{
                      origin: "agent:held",
                      principal: {:session, "holder-token"},
                      transport_session_key: "holder-token"
                    }}

    assert dispatch_cli(ctx, holder.cli_token, %{verb: "inspect"}).status == 200
    assert_receive {:call, %{origin: "agent:holder-token", principal: {:session, "holder-token"}}}

    assert dispatch_cli(ctx, holder.cli_token, %{verb: "inspect", asUser: "carla"}).status == 200

    assert_receive {:call,
                    %{
                      origin: "agent:holder-token",
                      principal: {:session, "holder-token"},
                      transport_session_key: "holder-token"
                    }}

    empty_user = dispatch_cli(ctx, holder.cli_token, %{verb: "inspect", asUser: ""})

    assert empty_user.status == 200
    assert_receive {:call, %{origin: "agent:holder-token", principal: {:session, "holder-token"}}}

    # Registering a satellite also provisions its operator endpoint over ssh; this
    # test is about the identity ladder, so the reach is stubbed and the gateway
    # is given the advertised url a real satellite registration requires.
    old_url = Application.get_env(:tightbeam, :advertised_url)
    Application.put_env(:tightbeam, :advertised_url, "http://gateway.example:11373")

    on_exit(fn ->
      if old_url,
        do: Application.put_env(:tightbeam, :advertised_url, old_url),
        else: Application.delete_env(:tightbeam, :advertised_url)
    end)

    start_supervised!(%{
      id: Tightbeam.RuntimeSupervisor,
      start:
        {Supervisor, :start_link,
         [[], [strategy: :one_for_one, name: Tightbeam.RuntimeSupervisor]]}
    })

    credential_supervisor =
      start_supervised!(%{
        id: :router_credential_supervisor,
        start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]}
      })

    register_host =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.base_dir,
        default_harness: :claude,
        default_model: Model.new("fable"),
        max_live_sessions_per_user: 50,
        onboarding_lease_ms: 1_800_000,
        credential_supervisor: credential_supervisor,
        sh: fn _command -> {"", 0} end
      })["register-host"]

    File.mkdir_p!(ctx.base_dir)

    File.write!(
      Path.join(ctx.base_dir, "gateway.json"),
      JSON.encode!(%{port: 11_373, cliToken: "tbc_router_org"})
    )

    admin_ctx = %{
      ctx
      | opts: Keyword.update!(ctx.opts, :handlers, &Map.put(&1, "register-host", register_host))
    }

    admin =
      dispatch_cli(admin_ctx, holder.cli_token, %{
        verb: "register-host",
        asUser: "carla",
        params: %{
          name: "worker",
          ssh: "worker",
          baseDir: "/srv/tightbeam",
          cliBin: "/srv/tightbeam/bin",
          adapterBinDir: "/srv/tightbeam/adapters"
        }
      })

    assert admin.status == 200, admin.resp_body

    assert Enum.any?(Supervisor.which_children(credential_supervisor), fn
             {{Credentials, "worker"}, _pid, :worker, [Credentials]} -> true
             _child -> false
           end)

    refute Enum.any?(Supervisor.which_children(Tightbeam.RuntimeSupervisor), fn
             {{Credentials, "worker"}, _pid, :worker, [Credentials]} -> true
             _child -> false
           end)

    assert dispatch_cli(ctx, main.cli_token, %{verb: "inspect"}).status == 200
    assert_receive {:call, %{origin: "agent:" <> ^main_key, principal: {:session, ^main_key}}}

    Roles.create!(ctx.db, "main-role", "carla", main.session_key)
    assert dispatch_cli(ctx, main.cli_token, %{verb: "inspect"}).status == 200
    assert_receive {:call, %{origin: "agent:" <> ^main_key, principal: {:session, ^main_key}}}

    assert dispatch_cli(ctx, "tbc_test", %{verb: "inspect", asUser: "carla"}).status == 200

    assert_receive {:call,
                    %{
                      origin: "user:carla",
                      principal: {:user, "carla"},
                      transport_session_key: nil
                    }}

    assert dispatch_cli(ctx, "tbc_test", %{verb: "inspect", asProcess: "cron"}).status == 200
    assert_receive {:call, %{origin: "process:cron", principal: {:process, "cron"}}}

    assert dispatch_cli(ctx, "tbc_test", %{verb: "inspect", as: "held"}).status == 200
    assert_receive {:call, %{origin: "agent:held", principal: nil}}

    assert dispatch_cli(ctx, holder.cli_token, %{verb: "inspect", as: "sibling"}).status == 200

    assert_receive {:call,
                    %{
                      origin: "agent:sibling",
                      principal: {:session, "holder-token"},
                      transport_session_key: "holder-token"
                    }}

    for role <- ["fallback", "missing"] do
      response = dispatch_cli(ctx, holder.cli_token, %{verb: "inspect", as: role})
      assert response.status == 400
      error = JSON.decode!(response.resp_body)["error"]
      assert error["code"] == "invalid_message"
      assert error["message"] =~ role
    end

    wrong_user = dispatch_cli(ctx, holder.cli_token, %{verb: "inspect", asUser: "nora"})

    assert wrong_user.status == 200
    assert_receive {:call, %{origin: "agent:holder-token", principal: {:session, "holder-token"}}}

    process = dispatch_cli(ctx, holder.cli_token, %{verb: "inspect", asProcess: "cron"})
    assert process.status == 200
    assert_receive {:call, %{origin: "process:cron", principal: {:session, "holder-token"}}}

    reserved = dispatch_cli(ctx, holder.cli_token, %{verb: "inspect", asProcess: "tightbeam"})
    assert reserved.status == 403

    assert JSON.decode!(reserved.resp_body)["error"] == %{
             "code" => "reserved_origin",
             "message" => "process:tightbeam is reserved to the substrate"
           }

    roleless_key = roleless.session_key
    assert dispatch_cli(ctx, roleless.cli_token, %{verb: "inspect"}).status == 200

    assert_receive {:call,
                    %{origin: "agent:" <> ^roleless_key, principal: {:session, ^roleless_key}}}

    several_key = several.session_key
    assert dispatch_cli(ctx, several.cli_token, %{verb: "inspect"}).status == 200

    assert_receive {:call,
                    %{origin: "agent:" <> ^several_key, principal: {:session, ^several_key}}}

    assert dispatch_cli(ctx, "tbs_unknown", %{verb: "inspect"}).status == 401
    Org.retire(ctx.db, holder.session_key, "user:carla", 1_000)
    assert dispatch_cli(ctx, holder.cli_token, %{verb: "inspect"}).status == 401

    {:ok, principals} = DB.query(ctx.db, "SELECT principal FROM events ORDER BY id")

    assert ["session:holder-token"] in principals
    assert ["session:#{main_key}"] in principals
    assert ["user:carla"] in principals
    assert ["process:cron"] in principals
    assert [nil] in principals

    refute Enum.any?(principals, fn [value] ->
             is_binary(value) and String.contains?(value, "tbs_")
           end)
  end

  test "multipart upload returns asset metadata", ctx do
    response =
      ctx
      |> upload_conn(ctx.device, "hello-bytes", "pic.png", "image/png")
      |> Router.call(Router.init(ctx.opts))

    assert response.status == 200
    body = JSON.decode!(response.resp_body)
    assert body["assetId"] =~ ~r/^a_/
    assert body["mimeType"] == "image/png"
    assert body["size"] == 11
  end

  test "upload rejects files over 32 MiB", ctx do
    response =
      ctx
      |> upload_conn(
        ctx.device,
        :binary.copy(<<0>>, 32 * 1024 * 1024 + 1),
        "large.bin",
        "application/octet-stream"
      )
      |> Router.call(Router.init(ctx.opts))

    assert response.status == 413
    assert JSON.decode!(response.resp_body) == %{"error" => %{"code" => "payload_too_large"}}
  end

  test "org-token uploads and downloads use the selected owner and preserve bytes", ctx do
    owner = approved_device(ctx.db, "org-asset-owner", "Owner")
    stranger = approved_device(ctx.db, "org-asset-stranger", "Stranger")
    Devices.set_user_admin(ctx.db, owner.user_id, false)
    Devices.set_user_admin(ctx.db, stranger.user_id, false)

    payloads = [
      {<<1>>, "one.bin", "application/octet-stream"},
      {<<137, 80, 78, 71, 13, 10, 26, 10>>, "image.png", "image/png"},
      {:binary.copy(<<42>>, 20 * 1024 * 1024), "large.bin", "application/octet-stream"}
    ]

    for {bytes, filename, mime_type} <- payloads do
      upload =
        ctx
        |> org_upload_conn(owner.user_id, bytes, filename, mime_type)
        |> Router.call(Router.init(ctx.opts))

      assert upload.status == 200
      body = JSON.decode!(upload.resp_body)
      assert MapSet.new(Map.keys(body)) == MapSet.new(["assetId", "mimeType", "size"])
      assert body["mimeType"] == mime_type
      assert body["size"] == byte_size(bytes)
      assert %{owner_user_id: owner_user_id} = Assets.get(ctx.db, body["assetId"])
      assert owner_user_id == owner.user_id

      fetched =
        ctx
        |> org_download(owner.user_id, body["assetId"])

      assert fetched.status == 200
      assert get_resp_header(fetched, "content-type") == [mime_type]
      assert byte_size(fetched.resp_body) == byte_size(bytes)
      assert :crypto.hash(:sha256, fetched.resp_body) == :crypto.hash(:sha256, bytes)

      denied = ctx |> org_download(stranger.user_id, body["assetId"])
      assert denied.status == 404
      assert JSON.decode!(denied.resp_body) == %{"error" => %{"code" => "not_found"}}
    end
  end

  test "org-token upload without a nonempty asUser stores no asset", ctx do
    assert {:ok, [[before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM assets")

    response =
      ctx
      |> org_upload_conn(nil, "private-bytes", "private.txt", "text/plain")
      |> Router.call(Router.init(ctx.opts))

    assert response.status == 400
    assert JSON.decode!(response.resp_body) == %{"error" => %{"code" => "invalid_message"}}
    assert {:ok, [[^before]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM assets")
  end

  test "upload rejects a missing file field", ctx do
    request =
      conn(:post, "/upload", %{"other" => "value"})
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")

    response = Router.call(request, Router.init(ctx.opts))
    assert response.status == 400

    assert JSON.decode!(response.resp_body) == %{
             "error" => %{
               "code" => "invalid_message",
               "message" => "multipart field 'file' required"
             }
           }
  end

  test "download is owner-scoped with admin override", ctx do
    other = approved_device(ctx.db, "d2", "Other")
    stranger = approved_device(ctx.db, "d3", "Stranger")

    upload =
      ctx
      |> upload_conn(other, "private-bytes", "private.txt", "text/plain")
      |> Router.call(Router.init(ctx.opts))

    asset_id = JSON.decode!(upload.resp_body)["assetId"]

    owner = download(ctx, other, asset_id)
    assert owner.status == 200
    assert get_resp_header(owner, "content-type") == ["text/plain"]
    assert owner.resp_body == "private-bytes"

    denied = download(ctx, stranger, asset_id)
    assert denied.status == 404
    assert JSON.decode!(denied.resp_body) == %{"error" => %{"code" => "not_found"}}

    admin = download(ctx, ctx.device, asset_id)
    assert admin.status == 200
    assert admin.resp_body == "private-bytes"
  end

  defp upload_conn(ctx, device, data, filename, content_type) do
    path = Path.join(ctx.base_dir, "upload-#{System.unique_integer([:positive])}")
    File.mkdir_p!(ctx.base_dir)
    File.write!(path, data)

    upload = %Plug.Upload{path: path, filename: filename, content_type: content_type}

    conn(:post, "/upload", %{"file" => upload})
    |> put_req_header("authorization", "Bearer #{device.token}")
  end

  defp org_upload_conn(ctx, user_id, data, filename, content_type) do
    path = Path.join(ctx.base_dir, "org-upload-#{System.unique_integer([:positive])}")
    File.mkdir_p!(ctx.base_dir)
    File.write!(path, data)
    upload = %Plug.Upload{path: path, filename: filename, content_type: content_type}
    url = if is_binary(user_id), do: "/upload?asUser=#{user_id}", else: "/upload"

    conn(:post, url, %{"file" => upload})
    |> put_req_header("authorization", "Bearer tbc_test")
  end

  defp approved_device(db, device_id, name) do
    {:pending, pending} =
      Devices.pair(db, %{device_id: device_id, claimed_name: name, platform: nil, model: nil})

    Devices.approve(db, pending.device_id)
  end

  defp download(ctx, device, asset_id) do
    conn(:get, "/download/#{asset_id}")
    |> put_req_header("authorization", "Bearer #{device.token}")
    |> Router.call(Router.init(ctx.opts))
  end

  defp org_download(ctx, user_id, asset_id) do
    conn(:get, "/download/#{asset_id}?asUser=#{user_id}")
    |> put_req_header("authorization", "Bearer tbc_test")
    |> Router.call(Router.init(ctx.opts))
  end

  defp get_device(ctx, device, path) do
    conn(:get, path)
    |> put_req_header("authorization", "Bearer #{device.token}")
    |> Router.call(Router.init(ctx.opts))
  end

  defp dispatch_wake(ctx, fields) when is_map(fields) do
    body =
      JSON.encode!(
        Map.merge(
          %{"verb" => "wake", "asUser" => "carla", "params" => %{"prompt" => "hi"}},
          fields
        )
      )

    conn(:post, "/agent/dispatch", body)
    |> put_req_header("authorization", "Bearer tbc_test")
    |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
    |> Router.call(Router.init(ctx.opts))
  end

  defp dispatch_as_role(ctx, role) do
    body =
      JSON.encode!(%{
        "verb" => "inspect",
        "as" => role,
        "params" => %{}
      })

    conn(:post, "/agent/dispatch", body)
    |> put_req_header("authorization", "Bearer tbc_test")
    |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
    |> Router.call(Router.init(ctx.opts))
  end

  # Authenticate as the session itself — the path a working agent actually takes
  # when it assigns to a role, and the one the phantom specimens came in on.
  defp dispatch_session(ctx, session, body) do
    dispatch_cli(ctx, session.cli_token, body)
  end

  # The real handler table, each verb announcing its call before it runs. A mock
  # cannot answer "was a row written"; this can, and it still proves "no handler
  # ran" the same way the mocked table does.
  defp observed_real_handlers(ctx) do
    parent = self()

    Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir, wake_tick_ms: 1_000})
    |> Map.new(fn {verb, handler} ->
      {verb,
       fn call ->
         send(parent, {:call, call})
         handler.(call)
       end}
    end)
  end

  defp memento_ruling_fixture(ctx) do
    holder = create_session(ctx.db, "memento-rule-holder", ctx.device.user_id)

    handlers =
      Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir, wake_scheduler: ctx.scheduler})

    manifest = Path.join([ctx.base_dir, "identity", "kungfu", "example", "manifest.toml"])
    rules = Path.join([ctx.base_dir, "identity", "rules", "memento.toml"])
    File.mkdir_p!(Path.dirname(manifest))
    File.mkdir_p!(Path.dirname(rules))

    File.write!(manifest, """
    [[mementos]]
    name = "receipt"
    records = ["attest"]

    [[mementos]]
    name = "guarded"
    records = ["attest", "work_item"]
    """)

    File.write!(rules, """
    [[rule]]
    name = "guarded-memento-needs-a-ruling"
    verb = "memento-set"
    archetypes = ["*"]
    effect = "escalate"
    text = "Should the holder record the guarded value?"
    deny_when = [
      { fact = "call.has_memento.example/guarded", op = "eq", value = true },
      { fact = "call.has_memento.example/receipt", op = "eq", value = false },
    ]

    [[rule]]
    name = "observe-memento-consumption"
    verb = "attest"
    archetypes = ["*"]
    edges = ["row-commit"]
    effect = "notice"
    text = "Record the consumed authorization"
    deny_when = [{ fact = "decision_request.status", op = "eq", value = "consumed" }]

    [rule.notice]
    target_session = "#{holder.session_key}"
    prompt = "Memento approval consumed"
    """)

    Tightbeam.Rules.load!(ctx.base_dir, Map.keys(handlers), revision: "test-identity-revision")
    :ok = Wakes.activate_wait_recognition(ctx.db)
    {%{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}, holder}
  end

  defp dispatch_cli(ctx, bearer, body) do
    conn(:post, "/agent/dispatch", JSON.encode!(Map.put_new(body, :params, %{})))
    |> put_req_header("authorization", "Bearer #{bearer}")
    |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
    |> Router.call(Router.init(ctx.opts))
  end

  defp terminal_request(opts, bearer, body) do
    conn(:post, "/agent/terminal", JSON.encode!(body))
    |> put_req_header("authorization", "Bearer #{bearer}")
    |> put_req_header("x-tightbeam-cli-version", "0.0.0")
    |> put_req_header("x-tightbeam-terminal-version", "1")
    |> Router.call(Router.init(opts))
  end

  # INVARIANT: a non-ok session-control response always carries a code.
  #
  # `ok: false` alone was observed in production and could not be reproduced,
  # because it is not a bug in any one handler -- it is what the wire renders for
  # ANY handler result that forgets a code, and `reason:` (which one path did set)
  # is not a key this seam emits, so it was dropped silently. A client receiving it
  # cannot tell a refusal it should surface from a fault it should retry.
  #
  # Asserted through the router rather than against a handler, because the seam is
  # what makes it total: it holds for handlers that do not exist yet.
  test "POST /api/session-control never returns a bare ok:false", ctx do
    key = "control-invariant"
    create_session(ctx.db, key, ctx.device.user_id)

    for result <- [%{ok: false}, %{ok: false, reason: :adapter_said_no}] do
      opts = with_handler(ctx.opts, "tune", fn _call -> result end)

      response =
        conn(
          :post,
          "/api/session-control",
          JSON.encode!(%{"sessionKey" => key, "action" => "set_model", "model" => "fable"})
        )
        |> put_req_header("authorization", "Bearer #{ctx.device.token}")
        |> Router.call(Router.init(opts))

      body = JSON.decode!(response.resp_body)

      assert body["ok"] == false, "#{inspect(result)} -> #{inspect(body)}"

      assert is_binary(body["code"]) and body["code"] != "",
             "a non-ok control response must name a code: #{inspect(result)} -> #{inspect(body)}"
    end
  end

  test "POST /api/session-control renders an unreadable session status as its named refusal",
       ctx do
    key = "control-unreadable-status"
    create_session(ctx.db, key, ctx.device.user_id)
    message = "credential store /broken/auth/claude is unreadable"

    opts =
      ctx.opts
      |> with_handler("tune", fn _call -> %{ok: true} end)
      |> Keyword.put(:session_status, fn ^key ->
        {:error, 503, "credential_store_unreadable", message}
      end)

    response = post_control(opts, ctx.device.token, key, "adopt")

    assert response.status == 503

    assert JSON.decode!(response.resp_body) == %{
             "error" => %{
               "code" => "credential_store_unreadable",
               "message" => message
             }
           }
  end

  test "session-control adopt and unadopt reach tune, and a foreign session is refused", ctx do
    key = "adopt-control"
    create_session(ctx.db, key, ctx.device.user_id)
    opts = with_handler(ctx.opts, "tune", fn call -> send_call(call) end)

    for {action, adopted} <- [{"adopt", true}, {"unadopt", false}] do
      response = post_control(opts, ctx.device.token, key, action)

      assert response.status == 200

      assert %{"ok" => true, "action" => ^action, "sessionKey" => ^key} =
               JSON.decode!(response.resp_body)

      assert_received {:call,
                       %{
                         verb: "tune",
                         origin: origin,
                         session_key: ^key,
                         params: %{setting: "adopt", adopted: ^adopted}
                       }}

      assert origin == "user:#{ctx.device.user_id}"
    end

    # Adoption invents no authorization rule of its own: the seam already refuses
    # a session the caller neither owns nor administers, before dispatch and
    # indistinguishably from one that does not exist (the existence oracle).
    stranger = approved_device(ctx.db, "adopt-stranger", "Stranger")
    response = post_control(opts, stranger.token, key, "adopt")

    assert response.status == 404
    assert %{"error" => %{"code" => "not_found"}} = JSON.decode!(response.resp_body)
    refute_received {:call, %{verb: "tune"}}
  end

  test "authenticated session-control clears a stranded turn with an auditable payload", ctx do
    key = "clear-stranded-control"
    create_session(ctx.db, key, ctx.device.user_id)

    opts =
      with_handler(ctx.opts, "clear-stranded", fn call ->
        send_call(call)
        %{ok: true, turn_seq: 12, replayed: false}
      end)

    response =
      conn(
        :post,
        "/api/session-control",
        JSON.encode!(%{
          "sessionKey" => key,
          "action" => "clear_stranded_run",
          "turnSeq" => 12,
          "reason" => "provider outcome unknown",
          "idempotencyKey" => "clear-wire-1"
        })
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200

    assert %{
             "ok" => true,
             "action" => "clear_stranded_run",
             "turnSeq" => 12,
             "replayed" => false
           } = JSON.decode!(response.resp_body)

    assert_received {:call,
                     %{
                       verb: "clear-stranded",
                       principal: {:user, user_id},
                       session_key: ^key,
                       params: %{
                         turn_seq: 12,
                         reason: "provider outcome unknown",
                         idempotency_key: "clear-wire-1"
                       }
                     }}

    assert user_id == ctx.device.user_id
  end

  # SPAWN, through the real wire payload. The session-control test below covers
  # the same `model_params/1`, but spawn is where the consequence bites: a
  # configured 1M default plus an explicit `context: null` must select the
  # default window, and a dropped key would inherit `1m` instead. Testing this
  # at the gateway with a hand-built params map bypasses the very seam that
  # was losing the field.
  test "spawn carries an explicitly null context across the wire, not omitted", ctx do
    opts = with_handler(ctx.opts, "spawn", fn call -> send_call(call) end)

    body =
      JSON.encode!(%{
        "displayName" => "Wire Spawn",
        "idempotencyKey" => "k-wire-null-context",
        "model" => "claude-fable-5",
        "context" => nil,
        "effort" => "high"
      })

    response =
      conn(:post, "/api/streams", body)
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status in [200, 201]
    assert_received {:call, %{verb: "spawn", params: params}}

    assert params.model == "claude-fable-5"
    assert params.effort == "high"

    assert Map.has_key?(params, :context),
           "an explicit null must reach spawn as a NAMED field, or the default " <>
             "window is indistinguishable from silence and 1m gets inherited"

    assert params.context == nil

    # And an omitted context still arrives omitted, so inheritance can fire.
    omitted_body =
      JSON.encode!(%{
        "displayName" => "Wire Spawn",
        "idempotencyKey" => "k-wire-omitted-context",
        "model" => "claude-fable-5"
      })

    conn(:post, "/api/streams", omitted_body)
    |> put_req_header("authorization", "Bearer #{ctx.device.token}")
    |> Router.call(Router.init(opts))

    assert_received {:call, %{verb: "spawn", params: omitted}}
    refute Map.has_key?(omitted, :context)
  end

  test "spawn name refusal is returned as a named client error", ctx do
    opts =
      with_handler(ctx.opts, "spawn", fn _call ->
        %{code: "name_taken", message: "spawn name demo is already held"}
      end)

    response =
      conn(
        :post,
        "/api/streams",
        JSON.encode!(%{
          "displayName" => "Successor",
          "idempotencyKey" => "held-name",
          "handle" => "demo"
        })
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 400

    assert JSON.decode!(response.resp_body) == %{
             "error" => %{
               "code" => "name_taken",
               "message" => "spawn name demo is already held"
             }
           }
  end

  test "a disappeared placement host reaches HTTP as a named refusal", ctx do
    opts =
      with_handler(ctx.opts, "spawn", fn _call ->
        Placement.workdir_path(
          %{base_dir: ctx.base_dir, db: ctx.db},
          %{session_key: "vanished-session", host: "worker1", harness: "codex"}
        )
      end)

    response =
      conn(
        :post,
        "/api/streams",
        JSON.encode!(%{
          "displayName" => "Vanished",
          "idempotencyKey" => "vanished-placement"
        })
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 400

    assert JSON.decode!(response.resp_body) == %{
             "error" => %{
               "code" => "unknown_host",
               "message" =>
                 "host worker1 is not configured for codex; run tightbeam assimilate <ssh-dest> --name worker1",
               "diagnostic" => %{
                 "kind" => "denial",
                 "operation" => "spawn",
                 "origin" => "placement",
                 "host" => "worker1",
                 "harness" => "codex"
               }
             }
           }
  end

  test "a raised handler reaches HTTP with its message kept and its secrets masked", ctx do
    opts =
      with_handler(ctx.opts, "work-item-create", fn _call ->
        raise MatchError,
          term: %{creds: %{"password" => "fixtureSENTINEL"}, note: "token=fixtureSENTINEL"}
      end)

    response =
      conn(
        :post,
        "/agent/dispatch",
        JSON.encode!(%{verb: "work-item-create", asUser: "carla", params: %{title: "boom"}})
      )
      |> put_req_header("authorization", "Bearer tbc_test")
      |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
      |> Router.call(Router.init(opts))

    assert response.status == 500
    refute response.resp_body =~ "SENTINEL"

    assert %{"code" => "server_error", "message" => message, "diagnostic" => diagnostic} =
             JSON.decode!(response.resp_body)["error"]

    assert message =~ "no match of right hand side value"
    assert message =~ ~s("password" => "[REDACTED:secret_field]")
    assert message =~ "token=[REDACTED:secret_field]"
    assert %{"kind" => "exception", "operation" => "work-item-create"} = diagnostic

    {:ok, payloads} = DB.query(ctx.db, "SELECT payload FROM events WHERE verb='work-item-create'")
    assert [[payload]] = payloads
    assert payload =~ "[REDACTED:secret_field]"
    refute payload =~ "SENTINEL"
  end

  test "REST dispatch preserves the primary DB failure and failed rollback diagnostic", ctx do
    sentinel = "router-db-failure-sentinel"

    opts =
      with_handler(
        ctx.opts,
        "work-item-create",
        DBFailureReportingFixture.handler(ctx.db, self(), sentinel)
      )

    response =
      conn(
        :post,
        "/agent/dispatch",
        JSON.encode!(%{
          verb: "work-item-create",
          asUser: "carla",
          params: %{title: "db-failure"}
        })
      )
      |> put_req_header("authorization", "Bearer tbc_test")
      |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
      |> Router.call(Router.init(opts))

    assert response.status == 500
    refute response.resp_body =~ sentinel

    assert %{
             "code" => "server_error",
             "message" => "primary DB failure password=[REDACTED:secret_field]",
             "diagnostic" => %{
               "kind" => "exception",
               "operation" => "db.transaction",
               "origin" => "db_owner",
               "phase" => "callback",
               "exception" => %{"stacktrace" => stacktrace},
               "cleanup" => %{
                 "kind" => "cleanup",
                 "status" => "unverified",
                 "operation" => "db.rollback",
                 "phase" => "rollback",
                 "resultClass" => "sqlite_error"
               }
             }
           } = JSON.decode!(response.resp_body)["error"]

    assert Enum.any?(stacktrace, &String.contains?(&1, "db_failure_reporting_fixture.ex"))
    assert_receive {:db_failure_reporting_handler_called, handler_pid} when is_pid(handler_pid)
    refute_receive {:db_failure_reporting_handler_called, _handler_pid}, 0
    assert_receive {:db_failure_reporting_callback_called, db_pid} when is_pid(db_pid)
    refute_receive {:db_failure_reporting_callback_called, _db_pid}, 0
  end

  # THE THIRD DESTRUCTION SITE. JSON can say `null`, and the router dropped it —
  # so "the caller named context and named it empty" arrived downstream
  # indistinguishable from "the caller said nothing about context", which is
  # the exact collapse `named_fields/1` and `put_named/3` exist to prevent.
  # Two seams below carrying the distinction is worth nothing if the seam that
  # faces the outside throws it away first.
  test "an explicitly null model field crosses the wire as named, not omitted", ctx do
    key = "explicit-null-control"
    create_session(ctx.db, key, ctx.device.user_id)
    opts = with_handler(ctx.opts, "tune", fn call -> send_call(call) end)

    response =
      conn(
        :post,
        "/api/session-control",
        JSON.encode!(%{
          "sessionKey" => key,
          "action" => "set_model",
          "model" => "claude-fable-5",
          "context" => nil,
          "effort" => "high"
        })
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200

    assert_received {:call, %{verb: "tune", params: params}}

    assert params.model == "claude-fable-5"
    assert params.effort == "high"

    assert Map.has_key?(params, :context),
           "an explicit null must arrive as a NAMED field holding nil, not vanish"

    assert params.context == nil

    # …and an omitted field still arrives omitted, or the distinction is only
    # half carried and inheritance downstream can never fire.
    response =
      conn(
        :post,
        "/api/session-control",
        JSON.encode!(%{
          "sessionKey" => key,
          "action" => "set_model",
          "model" => "claude-fable-5"
        })
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert_received {:call, %{verb: "tune", params: omitted}}
    refute Map.has_key?(omitted, :context)

    # An empty string is the same statement as null: the field, named, empty.
    response =
      conn(
        :post,
        "/api/session-control",
        JSON.encode!(%{
          "sessionKey" => key,
          "action" => "set_model",
          "model" => "claude-fable-5",
          "context" => ""
        })
      )
      |> put_req_header("authorization", "Bearer #{ctx.device.token}")
      |> Router.call(Router.init(opts))

    assert response.status == 200
    assert_received {:call, %{verb: "tune", params: blank}}
    assert Map.has_key?(blank, :context)
    assert blank.context == nil
  end

  defp post_control(opts, token, session_key, action) do
    conn(
      :post,
      "/api/session-control",
      JSON.encode!(%{"sessionKey" => session_key, "action" => action})
    )
    |> put_req_header("authorization", "Bearer #{token}")
    |> Router.call(Router.init(opts))
  end

  defp with_handler(opts, verb, handler) do
    Keyword.update!(opts, :handlers, &Map.put(&1, verb, handler))
  end

  defp send_call(call) do
    send(self(), {:call, call})
    %{}
  end

  defp create_session(db, key, owner, extra \\ []) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable"),
      is_built_in: Keyword.get(extra, :is_built_in, false),
      kind:
        Keyword.get(
          extra,
          :kind,
          if(key == Org.personal_session_key(owner), do: "main", else: "custom")
        )
    })
  end

  defp load_terminal_reactions!(ctx) do
    handlers = Gateway.handlers(%{db: ctx.db, base_dir: ctx.base_dir})
    Tightbeam.TerminalReactionFixture.load!(ctx.base_dir, Map.keys(handlers))
  end

  # Operator asks must name their product and the work they serve.
  defp linked_operator_params(ctx, params) do
    item =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        verb: "work-item-create",
        origin: "user:#{ctx.device.user_id}",
        principal: {:user, ctx.device.user_id},
        session_key: nil,
        params: %{title: "Operator ask fixture"}
      })

    params
    |> Map.put(:project, "Fixture product")
    |> Map.put(:work_item_id, item.id)
  end
end
