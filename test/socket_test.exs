defmodule Tightbeam.Wire.SocketTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  alias Tightbeam.{
    ConnRegistry,
    DB,
    Devices,
    Gateway,
    Org,
    Projection,
    Rules
  }

  alias Tightbeam.TestSupport.DBFailureReportingFixture
  alias Tightbeam.Wire.Socket

  defmodule LaneDoorbell do
    use GenServer

    def start_link({parent, name}), do: GenServer.start_link(__MODULE__, parent, name: name)
    def init(parent), do: {:ok, parent}

    def handle_call({:ensure_lane, session_key}, _from, parent) do
      send(parent, {:ensure_lane, session_key})
      {:reply, :ok, parent}
    end
  end

  defmodule MainSeedRaceDB do
    use GenServer

    def start_link({name, db}), do: GenServer.start_link(__MODULE__, db, name: name)
    def init(db), do: {:ok, %{db: db, waiting: nil, armed: true}}

    def handle_call({:query, sql, _params} = request, from, state) do
      if state.armed and String.contains?(sql, "FROM sessions") and
           String.contains?(sql, "WHERE sessionKey = ?1") do
        result = GenServer.call(state.db, request)

        case state.waiting do
          nil ->
            {:noreply, %{state | waiting: {from, result}}}

          {first_from, first_result} ->
            GenServer.reply(first_from, first_result)
            {:reply, result, %{state | waiting: nil, armed: false}}
        end
      else
        {:reply, GenServer.call(state.db, request), state}
      end
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request), state}
  end

  defmodule MainSeedFailureDB do
    use GenServer

    def start_link({name, db, error}),
      do: GenServer.start_link(__MODULE__, {db, error}, name: name)

    def init(state), do: {:ok, state}

    def handle_call({:db_call, _envelope, {:transaction, _fun}}, _from, {db, error}) do
      {:reply, {:error, error}, {db, error}}
    end

    def handle_call({:db_call, envelope, request}, _from, {db, error}) do
      {:reply, GenServer.call(db, {:db_call, envelope, request}), {db, error}}
    end

    def handle_call({:transaction, _fun}, _from, {db, error}) do
      {:reply, {:error, error}, {db, error}}
    end

    def handle_call(request, _from, {db, error}) do
      {:reply, GenServer.call(db, request), {db, error}}
    end
  end

  setup do
    db = :"socket_db_#{System.unique_integer([:positive])}"
    registry = :"socket_registry_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({ConnRegistry, name: registry})

    :ok = Tightbeam.Schema.ensure_all(db)

    deps = %{
      db: db,
      conn_registry: registry,
      handlers: %{},
      defaults: %{
        archetype: "default",
        host: "testhost",
        harness: :claude,
        provider: fn -> :anthropic end,
        model: Model.new("fable")
      },
      ping_interval_ms: 60_000,
      pong_timeout_ms: 60_000
    }

    %{db: db, registry: registry, deps: deps}
  end

  test "Antigravity turn provenance follows the current owner post, not session history", ctx do
    previous = Application.fetch_env(:tightbeam, :antigravity_interactive)
    Application.put_env(:tightbeam, :antigravity_interactive, false)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :antigravity_interactive, value)
        :error -> Application.delete_env(:tightbeam, :antigravity_interactive)
      end
    end)

    lane = :antigravity_fixture_lane
    start_supervised!({LaneDoorbell, {self(), lane}})

    handlers =
      Gateway.handlers(%{db: ctx.db, conn_registry: ctx.registry, lane_manager: lane})

    Rules.load!(
      Path.join(System.tmp_dir!(), "missing-antigravity-provenance-rules"),
      Map.keys(handlers)
    )

    on_exit(fn -> Rules.load!(Path.join(System.tmp_dir!(), "missing-antigravity-reset"), []) end)

    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "fixture-direct",
        claimed_name: "Fixture",
        platform: nil,
        model: nil
      })

    {:ok, socket} = Socket.init(%{ctx.deps | handlers: handlers})
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}
    {:push, _, replaying} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, socket)
    {:push, _, live} = Socket.handle_info(:finish_replay, replaying)
    session = Org.personal_session_key(device.user_id)

    post = %{"type" => "message", "id" => "c_direct", "sessionKey" => session, "content" => "hi"}

    {:push, {:text, disabled_ack}, live} =
      Socket.handle_in({JSON.encode!(%{post | "id" => "c_flag_off"}), opcode: :text}, live)

    assert JSON.decode!(disabled_ack) == %{"type" => "ack", "id" => "c_flag_off"}

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='turn_direct_device_post'"
             )

    {:ok, disabled_turn} = Tightbeam.Ledger.claim_next(ctx.db, session, "fixture")
    refute disabled_turn.direct_device_post

    assert :ok =
             Tightbeam.Ledger.finish(ctx.db, disabled_turn.seq, "delivered", nil,
               owner_lease: disabled_turn.owner_lease
             )

    Application.put_env(:tightbeam, :antigravity_interactive, true)

    assert {:push, {:text, ack}, live} =
             Socket.handle_in({JSON.encode!(post), opcode: :text}, live)

    assert JSON.decode!(ack) == %{"type" => "ack", "id" => "c_direct"}

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='turn_direct_device_post'"
             )

    # This isolated fixture represents a future configured row. The production
    # registry and database constraint continue to exclude Antigravity.
    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               :ok = DB.Txn.exec(txn, "PRAGMA ignore_check_constraints=ON")

               try do
                 DB.Txn.q(txn, "UPDATE sessions SET harness='antigravity' WHERE sessionKey=?1", [
                   session
                 ])

                 :ok
               after
                 :ok = DB.Txn.exec(txn, "PRAGMA ignore_check_constraints=OFF")
               end
             end)

    alias Tightbeam.Harness.Antigravity
    alias Tightbeam.Ledger

    assert {:ok, direct} = Ledger.claim_next(ctx.db, session, "fixture")
    assert :interactive = Antigravity.profile(direct)

    assert :ok =
             Ledger.finish(ctx.db, direct.seq, "delivered", nil, owner_lease: direct.owner_lease)

    {:ok, operator} =
      Socket.init(Map.merge(ctx.deps, %{handlers: handlers, cli_token: "operator-fixture"}))

    operator_auth = %{
      "type" => "auth",
      "token" => "operator-fixture",
      "deviceId" => device.device_id,
      "asUser" => device.user_id,
      "sessionKey" => session
    }

    assert {:push, _, operator} =
             Socket.handle_in({JSON.encode!(operator_auth), opcode: :text}, operator)

    operator_post = %{post | "id" => "c_operator"}

    assert {:push, {:text, ack}, _} =
             Socket.handle_in({JSON.encode!(operator_post), opcode: :text}, operator)

    assert JSON.decode!(ack) == %{"type" => "ack", "id" => "c_operator"}

    assert {:ok, operator_turn} = Ledger.claim_next(ctx.db, session, "fixture")
    assert :background = Antigravity.profile(operator_turn)

    assert :ok =
             Ledger.finish(ctx.db, operator_turn.seq, "delivered", nil,
               owner_lease: operator_turn.owner_lease
             )

    Org.append_pointer(ctx.db, session, "synthetic-existing-session", "created")

    assert :appended =
             Gateway.deliver_prompt(session, "agent:fixture", "delegated",
               db: ctx.db,
               conn_registry: ctx.registry,
               lane_manager: lane
             )

    assert {:ok, delegated} = Ledger.claim_next(ctx.db, session, "fixture")
    assert :background = Antigravity.profile(delegated)

    assert :ok =
             Ledger.finish(ctx.db, delegated.seq, "delivered", nil,
               owner_lease: delegated.owner_lease
             )

    resumed = %{post | "id" => "c_direct_again"}

    assert {:push, {:text, ack}, _} =
             Socket.handle_in({JSON.encode!(resumed), opcode: :text}, live)

    assert JSON.decode!(ack) == %{"type" => "ack", "id" => "c_direct_again"}
    assert {:ok, resumed_direct} = Ledger.claim_next(ctx.db, session, "fixture")
    assert :interactive = Antigravity.profile(resumed_direct)
  end

  test "registry restart closes an authenticated socket", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "restart",
        claimed_name: "Client",
        platform: nil,
        model: nil
      })

    {:ok, initial} = Socket.init(ctx.deps)

    {:push, _frames, state} =
      Socket.handle_in(
        {JSON.encode!(%{
           "type" => "auth",
           "token" => device.token,
           "subscriptions" => ["work_state"]
         }), opcode: :text},
        initial
      )

    old = Process.whereis(ctx.registry)
    Process.exit(old, :kill)
    ref = state.registry_monitor
    assert_receive {:DOWN, ^ref, :process, ^old, :killed} = down
    assert {:stop, :normal, 1012, ^state} = Socket.handle_info(down, state)
  end

  test "chat ingress uses real Gateway handlers for ack, dedupe, conflict, and validation", ctx do
    start_supervised!(%{
      id: :socket_e2e_conn_registry,
      start: {ConnRegistry, :start_link, [[name: Tightbeam.ConnRegistry]]}
    })

    start_supervised!(%{
      id: :socket_e2e_lane_manager,
      start: {LaneDoorbell, :start_link, [{self(), Tightbeam.LaneManager}]}
    })

    base_dir =
      Path.join(System.tmp_dir!(), "socket-chat-assets-#{System.unique_integer([:positive])}")

    File.mkdir_p!(base_dir)
    on_exit(fn -> File.rm_rf!(base_dir) end)
    config = %{db: ctx.db, base_dir: base_dir, port: 0}
    handlers = Gateway.handlers(config)
    Rules.load!(Path.join(System.tmp_dir!(), "missing-socket-e2e-rules"), Map.keys(handlers))

    on_exit(fn ->
      Rules.load!(Path.join(System.tmp_dir!(), "missing-socket-e2e-reset"), [])
    end)

    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "chat-e2e",
        claimed_name: "Carla",
        platform: nil,
        model: nil
      })

    Devices.set_user_admin(ctx.db, device.user_id, false)

    deps = %{
      ctx.deps
      | conn_registry: Tightbeam.ConnRegistry,
        handlers: handlers
    }

    {:ok, socket} = Socket.init(deps)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}

    {:push, _auth_frames, replaying} =
      Socket.handle_in({JSON.encode!(auth), opcode: :text}, socket)

    {:push, _sync_frame, live} = Socket.handle_info(:finish_replay, replaying)
    main = Org.personal_session_key(device.user_id)

    message = %{
      "type" => "message",
      "id" => "c_once",
      "content" => "hello",
      "sessionKey" => main
    }

    {:push, {:text, ack}, live} =
      Socket.handle_in({JSON.encode!(message), opcode: :text}, live)

    assert JSON.decode!(ack) == %{"type" => "ack", "id" => "c_once"}

    {:push, {:text, duplicate_ack}, live} =
      Socket.handle_in({JSON.encode!(message), opcode: :text}, live)

    assert JSON.decode!(duplicate_ack) == %{"type" => "ack", "id" => "c_once"}

    {:push, {:text, conflict}, live} =
      Socket.handle_in(
        {JSON.encode!(%{message | "content" => "different"}), opcode: :text},
        live
      )

    assert JSON.decode!(conflict) == %{
             "type" => "error",
             "code" => "invalid_message",
             "message" => "clientMessageId reused with different content",
             "messageId" => "c_once"
           }

    invalid_attachments = [
      false,
      [
        %{"asset_id" => "a_wrong", "mime_type" => "image/png", "filename" => "x.png", "size" => 1}
      ],
      [%{"assetId" => "a_missing", "mimeType" => "image/png", "size" => 1}],
      [
        %{
          "assetId" => "a_string",
          "mimeType" => "image/png",
          "filename" => "x.png",
          "size" => "1"
        }
      ],
      [
        %{
          "assetId" => "a_extra",
          "mimeType" => "image/png",
          "filename" => "x.png",
          "size" => 1,
          "extra" => true
        }
      ]
    ]

    for {attachments, index} <- Enum.with_index(invalid_attachments, 1) do
      id = "c_bad_attachments_#{index}"

      {:push, {:text, error}, live} =
        Socket.handle_in(
          {
            JSON.encode!(Map.merge(message, %{"id" => id, "attachments" => attachments})),
            opcode: :text
          },
          live
        )

      assert JSON.decode!(error) == %{
               "type" => "error",
               "code" => "invalid_message",
               "message" => "attachments must be canonical attachment references",
               "messageId" => id
             }

      assert {:ok, [[0]]} =
               DB.query(ctx.db, "SELECT COUNT(*) FROM messages WHERE clientMessageId=?1", [id])

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM wakes WHERE json_extract(sourceClientIdentity,'$.clientMessageId')=?1",
                 [id]
               )
    end

    canonical_attachments =
      for {mime_type, filename, bytes} <-
            [{"image/png", "one.png", "one"}, {"image/jpeg", "two.jpg", "two!!"}] do
        asset = Tightbeam.Assets.put(ctx.db, base_dir, device.user_id, mime_type, filename, bytes)

        %{
          "assetId" => asset.asset_id,
          "mimeType" => asset.mime_type,
          "filename" => asset.filename,
          "size" => asset.size
        }
      end

    for {id, attachments} <- [{"c_null_attachments", nil}, {"c_empty_attachments", []}] do
      {:push, {:text, ack}, live} =
        Socket.handle_in(
          {
            JSON.encode!(Map.merge(message, %{"id" => id, "attachments" => attachments})),
            opcode: :text
          },
          live
        )

      assert JSON.decode!(ack) == %{"type" => "ack", "id" => id}

      assert {:ok, [[encoded]]} =
               DB.query(ctx.db, "SELECT attachments FROM messages WHERE clientMessageId=?1", [id])

      assert JSON.decode!(encoded) == []
    end

    {:push, {:text, valid_ack}, live} =
      Socket.handle_in(
        {
          JSON.encode!(
            Map.merge(message, %{
              "id" => "c_ordered_attachments",
              "content" => "look at these",
              "attachments" => canonical_attachments
            })
          ),
          opcode: :text
        },
        live
      )

    assert JSON.decode!(valid_ack) == %{"type" => "ack", "id" => "c_ordered_attachments"}

    assert {:ok, [[encoded]]} =
             DB.query(
               ctx.db,
               "SELECT attachments FROM messages WHERE clientMessageId='c_ordered_attachments'"
             )

    assert JSON.decode!(encoded) == canonical_attachments

    single_attachment = List.first(canonical_attachments)

    {:push, {:text, attachment_only_ack}, live} =
      Socket.handle_in(
        {
          JSON.encode!(
            Map.merge(message, %{
              "id" => "c_attachment_only",
              "content" => "",
              "attachments" => [single_attachment]
            })
          ),
          opcode: :text
        },
        live
      )

    assert JSON.decode!(attachment_only_ack) == %{"type" => "ack", "id" => "c_attachment_only"}

    assert {:ok, [["", stored]]} =
             DB.query(
               ctx.db,
               "SELECT content,attachments FROM messages WHERE clientMessageId='c_attachment_only'"
             )

    assert JSON.decode!(stored) == [single_attachment]

    {:push, {:text, bad_prefix}, live} =
      Socket.handle_in(
        {JSON.encode!(%{message | "id" => "bad_prefix"}), opcode: :text},
        live
      )

    assert JSON.decode!(bad_prefix) == %{
             "type" => "error",
             "code" => "invalid_message",
             "message" => "message id must start with c_"
           }

    large_content = String.duplicate("prompt Ω☃ ", 8_192)

    {:push, {:text, large_ack}, live} =
      Socket.handle_in(
        {JSON.encode!(%{message | "id" => "c_big", "content" => large_content}), opcode: :text},
        live
      )

    assert byte_size(large_content) > 64 * 1024
    assert JSON.decode!(large_ack) == %{"type" => "ack", "id" => "c_big"}

    assert {:ok, [[^large_content]]} =
             DB.query(ctx.db, "SELECT content FROM messages WHERE clientMessageId='c_big'")

    :ok =
      DB.execute(
        ctx.db,
        "INSERT OR IGNORE INTO users (userId,isAdmin,createdAt) VALUES ('other',0,1)"
      )

    Org.create(ctx.db, %{
      session_key: "other-session",
      display_name: "Other",
      owner_user_id: "other",
      origin: "user:other",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    {:push, {:text, foreign_ack}, _live} =
      Socket.handle_in(
        {JSON.encode!(%{message | "id" => "c_foreign", "sessionKey" => "other-session"}),
         opcode: :text},
        live
      )

    assert JSON.decode!(foreign_ack) == %{"type" => "ack", "id" => "c_foreign"}

    assert {:ok, [["other-session", sender]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,sender FROM messages WHERE clientMessageId='c_foreign'"
             )

    assert sender == "user:#{device.user_id}"

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM messages WHERE clientMessageId='c_once'"
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               """
               SELECT COUNT(*)
               FROM turns t JOIN messages m ON m.id=t.messageId
               WHERE m.clientMessageId='c_once'
               """
             )
  end

  test "chat subscription rejects retired client typing and stream_read operations", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "chat-typing",
        claimed_name: "Sample User",
        platform: nil,
        model: nil
      })

    {:ok, socket} = Socket.init(ctx.deps)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}

    {:push, _auth_frames, replaying} =
      Socket.handle_in({JSON.encode!(auth), opcode: :text}, socket)

    {:push, _sync_frame, live} = Socket.handle_info(:finish_replay, replaying)

    for frame_type <- ["typing", "stream_read"] do
      frame = %{"type" => frame_type}

      assert {:push, {:text, error}, ^live} =
               Socket.handle_in({JSON.encode!(frame), opcode: :text}, live)

      assert JSON.decode!(error) == %{
               "type" => "error",
               "code" => "invalid_message",
               "message" => "unsupported type: #{frame_type}"
             }
    end
  end

  test "a raised chat handler reaches the socket with its secrets masked", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "chat-raise",
        claimed_name: "Carla",
        platform: nil,
        model: nil
      })

    raising = fn _call ->
      raise "post failed: password=fixtureSENTINEL (echo Bearer fixtureSENTINELbearer1234)"
    end

    {:ok, socket} = Socket.init(%{ctx.deps | handlers: %{"post" => raising}})
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}

    {:push, _auth_frames, replaying} =
      Socket.handle_in({JSON.encode!(auth), opcode: :text}, socket)

    {:push, _sync_frame, live} = Socket.handle_info(:finish_replay, replaying)

    message = %{
      "type" => "message",
      "id" => "c_raise",
      "content" => "hello",
      "sessionKey" => Org.personal_session_key(device.user_id)
    }

    {:push, {:text, frame}, _live} =
      Socket.handle_in({JSON.encode!(message), opcode: :text}, live)

    refute frame =~ "SENTINEL"

    assert %{
             "type" => "error",
             "code" => "server_error",
             "messageId" => "c_raise",
             "message" =>
               "post failed: password=[REDACTED:secret_field] (echo Bearer [REDACTED:token])",
             "diagnostic" => %{"kind" => "exception", "operation" => "post"}
           } = JSON.decode!(frame)

    {:ok, [[payload]]} = DB.query(ctx.db, "SELECT payload FROM events WHERE verb='post'")
    assert payload =~ "[REDACTED:secret_field]"
    refute payload =~ "SENTINEL"
  end

  test "chat error frame preserves a DB failure and its failed rollback diagnostic", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "chat-db-failure",
        claimed_name: "Carla",
        platform: nil,
        model: nil
      })

    sentinel = "socket-db-failure-sentinel"
    handler = DBFailureReportingFixture.handler(ctx.db, self(), sentinel)
    {:ok, socket} = Socket.init(%{ctx.deps | handlers: %{"post" => handler}})
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}

    {:push, _auth_frames, replaying} =
      Socket.handle_in({JSON.encode!(auth), opcode: :text}, socket)

    {:push, _sync_frame, live} = Socket.handle_info(:finish_replay, replaying)

    message = %{
      "type" => "message",
      "id" => "c_db_failure",
      "content" => "hello",
      "sessionKey" => Org.personal_session_key(device.user_id)
    }

    {:push, {:text, frame}, _live} =
      Socket.handle_in({JSON.encode!(message), opcode: :text}, live)

    refute frame =~ sentinel

    assert %{
             "type" => "error",
             "code" => "server_error",
             "messageId" => "c_db_failure",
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
           } = JSON.decode!(frame)

    assert Enum.any?(stacktrace, &String.contains?(&1, "db_failure_reporting_fixture.ex"))
    assert_receive {:db_failure_reporting_handler_called, handler_pid} when is_pid(handler_pid)
    refute_receive {:db_failure_reporting_handler_called, _handler_pid}, 0
    assert_receive {:db_failure_reporting_callback_called, db_pid} when is_pid(db_pid)
    refute_receive {:db_failure_reporting_callback_called, _db_pid}, 0
  end

  test "pair and auth failures use the contract reasons", ctx do
    {:ok, state} = Socket.init(ctx.deps)

    pair = %{
      "type" => "pair_request",
      "protocolVersion" => 1,
      "deviceId" => "d1",
      "claimedName" => "Carla"
    }

    {:stop, :normal, 1000, {:text, frame}, _} =
      Socket.handle_in({JSON.encode!(pair), opcode: :text}, state)

    assert %{"type" => "pair_result", "success" => true, "token" => token} = JSON.decode!(frame)

    Devices.revoke(ctx.db, "d1")
    {:ok, state} = Socket.init(ctx.deps)
    auth = %{"type" => "auth", "token" => token, "deviceId" => "d1"}

    {:stop, :normal, 1000, {:text, frame}, _} =
      Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

    assert %{"success" => false, "reason" => "token_revoked"} = JSON.decode!(frame)

    {:ok, state} = Socket.init(ctx.deps)
    auth = %{"type" => "auth", "token" => "nope", "deviceId" => "unknown"}

    {:stop, :normal, 1000, {:text, frame}, _} =
      Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

    assert %{"success" => false, "reason" => "auth_failed"} = JSON.decode!(frame)

    assert {:pending, _} =
             Devices.pair(ctx.db, %{
               device_id: "d2",
               claimed_name: "Guest",
               platform: nil,
               model: nil
             })

    {:ok, state} = Socket.init(ctx.deps)
    auth = %{"type" => "auth", "token" => "nope", "deviceId" => "d2"}

    {:stop, :normal, 1000, {:text, frame}, _} =
      Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

    assert %{"success" => false, "reason" => "device_not_approved"} = JSON.decode!(frame)
  end

  test "auth registers, replays at most 500, then sends sync_complete", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{device_id: "d1", claimed_name: "Carla", platform: nil, model: nil})

    key = Org.personal_session_key(device.user_id)

    Org.create(ctx.db, %{
      session_key: key,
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

    for n <- 1..501,
        do: Projection.append(ctx.db, %{session_key: key, role: "assistant", content: "m#{n}"})

    {:ok, state} = Socket.init(ctx.deps)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}
    {:push, frames, replaying} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)
    decoded = Enum.map(frames, fn {:text, frame} -> JSON.decode!(frame) end)

    assert [
             %{"type" => "auth_result", "replayCount" => 500, "replayTruncated" => true},
             %{"type" => "stream_snapshot"} | replay
           ] = decoded

    assert length(replay) == 500
    assert replaying.phase == :replaying

    {:push, [{:text, sync}], live} = Socket.handle_info(:finish_replay, replaying)
    assert JSON.decode!(sync) == %{"type" => "sync_complete"}
    assert live.phase == :live
  end

  test "replay shares one message budget across hundreds of sessions and resumes", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "paged",
        claimed_name: "Reader",
        platform: nil,
        model: nil
      })

    for n <- 1..260 do
      key = "paged-#{n}"

      Org.create(ctx.db, %{
        session_key: key,
        display_name: key,
        kind: "custom",
        owner_user_id: device.user_id,
        origin: "user:#{device.user_id}",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

      for m <- 1..3,
          do:
            Projection.append(ctx.db, %{session_key: key, role: "assistant", content: "#{n}-#{m}"})
    end

    {:ok, state} = Socket.init(ctx.deps)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}
    {:push, frames, replaying} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

    [result, _snapshot | messages] =
      Enum.map(frames, fn {:text, frame} -> JSON.decode!(frame) end)

    assert result["replayTruncated"]
    assert length(messages) == 500
    cursors = Map.new(messages, &{&1["sessionKey"], &1["id"]})
    {:push, _, live} = Socket.handle_info(:finish_replay, replaying)

    {:push, next, _} =
      Socket.handle_in(
        {JSON.encode!(Map.put(auth, "replayCursorsBySessionKey", cursors)), opcode: :text},
        live
      )

    [result, _snapshot | remainder] = Enum.map(next, fn {:text, frame} -> JSON.decode!(frame) end)
    refute result["replayTruncated"]
    assert length(remainder) == 280
    assert MapSet.size(MapSet.new(messages ++ remainder, & &1["id"])) == 780
  end

  test "replay byte budget leaves the next message available through its cursor", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "byte-page",
        claimed_name: "Reader",
        platform: nil,
        model: nil
      })

    key = Org.personal_session_key(device.user_id)

    Org.create(ctx.db, %{
      session_key: key,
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

    for _ <- 1..80,
        do:
          Projection.append(ctx.db, %{
            session_key: key,
            role: "assistant",
            content: String.duplicate("x", 65_536)
          })

    {:ok, state} = Socket.init(ctx.deps)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}
    {:push, frames, replaying} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)
    [_, _ | messages] = frames

    assert Enum.sum(Enum.map(messages, fn {:text, frame} -> byte_size(frame) end)) <=
             4 * 1024 * 1024

    assert length(messages) < 80
    {:text, last} = List.last(messages)
    cursor = JSON.decode!(last)["id"]
    held = %{"type" => "message", "id" => "live-after-backlog"}
    {:ok, replaying} = Socket.handle_info({:push_message, key, 81, held}, replaying)
    {:push, drained, live} = Socket.handle_info(:finish_replay, replaying)
    refute Enum.any?(drained, fn {:text, frame} -> JSON.decode!(frame) == held end)
    assert {:ok, ^live} = Socket.handle_info({:push_message, key, 81, held}, live)
    assert {:push, _, _} = Socket.handle_info({:push_message, "caught-up", 1, held}, live)

    {:push, next, caught_up} =
      Socket.handle_in(
        {JSON.encode!(Map.put(auth, "replayCursorsBySessionKey", %{key => cursor})),
         opcode: :text},
        live
      )

    assert length(messages) + length(next) - 2 == 80
    assert MapSet.size(caught_up.replay_pending) == 0
  end

  test "one oversized replay row advances the cursor", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "oversized-page",
        claimed_name: "Reader",
        platform: nil,
        model: nil
      })

    key = Org.personal_session_key(device.user_id)

    Org.create(ctx.db, %{
      session_key: key,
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

    {:appended, first} =
      Projection.append(ctx.db, %{
        session_key: key,
        role: "assistant",
        content: String.duplicate("x", 4 * 1024 * 1024)
      })

    Projection.append(ctx.db, %{session_key: key, role: "assistant", content: "next"})
    {:ok, state} = Socket.init(ctx.deps)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}
    {:push, frames, replaying} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)
    [result, _, message] = Enum.map(frames, fn {:text, frame} -> JSON.decode!(frame) end)
    assert result["replayTruncated"]
    assert message["id"] == first.id
    {:push, _, live} = Socket.handle_info(:finish_replay, replaying)
    auth = Map.put(auth, "replayCursorsBySessionKey", %{key => first.id})
    {:push, frames, next_state} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, live)
    [result, _, message] = Enum.map(frames, fn {:text, frame} -> JSON.decode!(frame) end)
    refute result["replayTruncated"]
    assert message["content"] == "next"
    assert MapSet.size(next_state.replay_pending) == 0
  end

  test "concurrent first auths converge on one personal main stream", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{device_id: "race", claimed_name: "Carla", platform: nil, model: nil})

    proxy = :"main_seed_race_db_#{System.unique_integer([:positive])}"
    start_supervised!({MainSeedRaceDB, {proxy, ctx.db}})
    deps = %{ctx.deps | db: proxy}
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}
    parent = self()

    refs =
      for _ <- 1..2 do
        {:ok, state} = Socket.init(deps)

        spawn_monitor(fn ->
          send(
            parent,
            {:auth_result, Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)}
          )
        end)
        |> elem(1)
      end

    for _ <- refs do
      assert_receive {:auth_result, {:push, _frames, _state}}
    end

    for ref <- refs do
      assert_receive {:DOWN, ^ref, :process, _pid, :normal}
    end

    assert [%{session_key: key}] = Org.list_for_user(ctx.db, device.user_id, false)
    assert key == Org.personal_session_key(device.user_id)
  end

  test "personal Main chooses a free global label without changing stable keys", ctx do
    {:paired, first} =
      Devices.pair(ctx.db, %{
        device_id: "main-first",
        claimed_name: "First",
        platform: nil,
        model: nil
      })

    {:ok, first_socket} = Socket.init(ctx.deps)
    first_auth = %{"type" => "auth", "token" => first.token, "deviceId" => first.device_id}

    {:push, _frames, _first_replay} =
      Socket.handle_in({JSON.encode!(first_auth), opcode: :text}, first_socket)

    first_key = Org.personal_session_key(first.user_id)
    first_main = Org.get(ctx.db, first_key)
    assert first_main.display_name == "Main"

    Org.create(ctx.db, %{
      session_key: "reserved-main-two",
      display_name: " main (2) ",
      kind: "custom",
      owner_user_id: first.user_id,
      origin: "user:#{first.user_id}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })

    {:pending, pending} =
      Devices.pair(ctx.db, %{
        device_id: "main-second",
        claimed_name: "Second",
        platform: nil,
        model: nil
      })

    second = Devices.approve(ctx.db, pending.device_id)

    {:ok, second_socket} = Socket.init(ctx.deps)
    second_auth = %{"type" => "auth", "token" => second.token, "deviceId" => second.device_id}

    {:push, frames, _second_replay} =
      Socket.handle_in({JSON.encode!(second_auth), opcode: :text}, second_socket)

    assert Enum.map(frames, fn {:text, frame} -> JSON.decode!(frame)["type"] end) == [
             "auth_result",
             "stream_snapshot"
           ]

    second_key = Org.personal_session_key(second.user_id)
    second_main = Org.get(ctx.db, second_key)
    assert second_key != first_key
    assert second_main.display_name == "Main (3)"
    assert second_main.owner_user_id == second.user_id
    assert Org.get(ctx.db, first_key).display_name == "Main"
    assert Org.get(ctx.db, first_key).owner_user_id == first.user_id
    assert Org.get(ctx.db, "Main (3)") == nil
  end

  test "personal Main allocation failure ends auth without creating or registering a session",
       ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "main-failure",
        claimed_name: "Failure",
        platform: nil,
        model: nil
      })

    error = %Tightbeam.Org.DisplayNameError{
      code: "display_name_taken",
      message: "display name is already in use"
    }

    proxy = :main_seed_failure_db
    start_supervised!({MainSeedFailureDB, {proxy, ctx.db, error}})
    deps = %{ctx.deps | db: proxy}
    {:ok, state} = Socket.init(deps)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}

    assert {:stop, :normal, 1000, {:text, error_frame}, _state} =
             Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

    assert JSON.decode!(error_frame) == %{
             "type" => "error",
             "code" => "display_name_taken",
             "message" => "display name is already in use"
           }

    assert Org.get(ctx.db, Org.personal_session_key(device.user_id)) == nil
    assert map_size(:sys.get_state(ctx.registry).conns) == 0
  end

  test "an unresolved Main creation failure is logged by class and refused as before", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "main-create-failure",
        claimed_name: "Failure",
        platform: nil,
        model: nil
      })

    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}

    for {error, class} <- [
          {%Tightbeam.DB.Error{message: "database refused secret-marker"}, "Tightbeam.DB.Error"},
          {%RuntimeError{message: "callback failed secret-marker"}, "RuntimeError"},
          {:secret_marker_reason, "other"},
          {%{__struct__: :secret_marker_module, __exception__: true, message: "forged"}, "other"}
        ] do
      proxy = :"main_seed_create_failure_#{System.unique_integer([:positive])}"
      start_supervised!({MainSeedFailureDB, {proxy, ctx.db, error}}, id: proxy)
      {:ok, state} = Socket.init(%{ctx.deps | db: proxy})

      {result, log} =
        ExUnit.CaptureLog.with_log(fn ->
          Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)
        end)

      assert {:stop, :normal, 1000, {:text, error_frame}, _state} = result

      assert JSON.decode!(error_frame) == %{
               "type" => "error",
               "code" => "server_error",
               "message" => "could not initialize the personal session"
             }

      assert log =~ "personal session seed failed phase=create cause=#{class}"
      refute log =~ "secret-marker"
      assert Org.get(ctx.db, Org.personal_session_key(device.user_id)) == nil
    end
  end

  test "fresh Main refuses an invalid provider pair and accepts an exact registered pair", ctx do
    Application.put_env(:tightbeam, :registry_routes, true)

    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "main-pair",
        claimed_name: "Fixture",
        platform: nil,
        model: nil
      })

    key = Org.personal_session_key(device.user_id)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}

    for provider <- ["openai", "unknown-provider"] do
      defaults = %{harness: :fixture, model: Model.new("fixture-model"), provider: provider}
      {:ok, state} = Socket.init(%{ctx.deps | defaults: defaults})

      {result, log} =
        ExUnit.CaptureLog.with_log(fn ->
          Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)
        end)

      assert {:stop, :normal, 1000, {:text, error_frame}, _state} = result
      assert %{"code" => "server_error"} = JSON.decode!(error_frame)
      assert log =~ "personal session seed failed phase=route cause=invalid_provider"
      assert Org.get(ctx.db, key) == nil
      assert map_size(:sys.get_state(ctx.registry).conns) == 0
    end

    defaults = %{harness: :fixture, model: Model.new("fixture-model")}
    {:ok, state} = Socket.init(%{ctx.deps | defaults: defaults})
    assert {:push, _frames, _state} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)
    assert %{harness: "fixture", provider: "fixture_provider"} = Org.get(ctx.db, key)
  end

  test "fresh Pi Main requires a configured route during a catalog gap", ctx do
    Application.put_env(:tightbeam, :registry_routes, true)

    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "pi-main",
        claimed_name: "Fixture",
        platform: nil,
        model: nil
      })

    key = Org.personal_session_key(device.user_id)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}
    base_dir = Path.join(System.tmp_dir!(), "pi-main-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base_dir) end)

    path = Tightbeam.LocalOpenAi.Providers.provider_path(base_dir, "spark")
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      ~s({"name":"spark","type":"local-openai","endpoint":"https://example.invalid/v1"})
    )

    for family <- ["missing/model", "Invalid/model", "spark/", "spark/ "] do
      defaults = %{harness: :pi, model: Model.new(family), base_dir: base_dir}
      {:ok, state} = Socket.init(%{ctx.deps | defaults: defaults})

      assert {:stop, :normal, 1000, {:text, frame}, _state} =
               Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

      assert %{"code" => "server_error"} = JSON.decode!(frame)
      assert Org.get(ctx.db, key) == nil
      assert map_size(:sys.get_state(ctx.registry).conns) == 0
    end

    model = Model.new("spark/model")
    defaults = %{harness: :pi, model: model, base_dir: base_dir}
    {:ok, state} = Socket.init(%{ctx.deps | defaults: defaults})
    assert {:push, _frames, _state} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)
    assert %{harness: "pi", provider: "local_openai", model: ^model} = Org.get(ctx.db, key)

    assert {:ok, %{provider: "opencode_go", credential_names: []}} =
             Tightbeam.Harness.Route.from_defaults(
               %{defaults | model: Model.new("unqualified-default")},
               Tightbeam.Placement.local_host_name()
             )
  end

  test "without registry routes fresh Main seeds the configured provider unchecked", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "main-legacy",
        claimed_name: "Fixture",
        platform: nil,
        model: nil
      })

    key = Org.personal_session_key(device.user_id)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}
    defaults = %{harness: :fixture, model: Model.new("fixture-model"), provider: "openai"}
    {:ok, state} = Socket.init(%{ctx.deps | defaults: defaults})
    assert {:push, _frames, _state} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)
    assert %{harness: "fixture", provider: "openai"} = Org.get(ctx.db, key)
  end

  test "drain filters a mid-replay push already covered by the replay window", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{device_id: "d1", claimed_name: "Carla", platform: nil, model: nil})

    key = Org.personal_session_key(device.user_id)

    Org.create(ctx.db, %{
      session_key: key,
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

    {:appended, replayed} =
      Projection.append(ctx.db, %{session_key: key, role: "assistant", content: "old"})

    {:ok, state} = Socket.init(ctx.deps)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}
    {:push, _frames, replaying} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

    # The race: a publication for a seq the replay window already sent
    # arrives while replaying (registry watermark was 0 at publish time).
    dupe = {:push_message, key, replayed.seq, %{"type" => "message", "id" => replayed.id}}
    {:ok, buffered} = Socket.handle_info(dupe, replaying)

    # And one genuinely-new message push arrives too.
    fresh = {:push_message, key, replayed.seq + 1, %{"type" => "message", "id" => "s_new"}}
    {:ok, buffered} = Socket.handle_info(fresh, buffered)

    {:push, frames, live} = Socket.handle_info(:finish_replay, buffered)
    decoded = Enum.map(frames, fn {:text, frame} -> JSON.decode!(frame) end)

    assert decoded == [
             %{"type" => "message", "id" => "s_new"},
             %{"type" => "sync_complete"}
           ]

    assert live.phase == :live

    # Once live, message pushes flow straight through (the registry filters
    # nothing; delivery is a hint, the store is truth).
    assert {:push, {:text, _}, _} = Socket.handle_info(fresh, live)
  end

  test "drain never deletes a stalled frame the replay window excluded", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{device_id: "d1", claimed_name: "Carla", platform: nil, model: nil})

    key = Org.personal_session_key(device.user_id)

    Org.create(ctx.db, %{
      session_key: key,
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

    # Three committed rows. Row ONE's publisher stalled between commit and
    # publish; the client saw row TWO live, so its cursor sits at two.
    {:appended, one} =
      Projection.append(ctx.db, %{session_key: key, role: "assistant", content: "stalled"})

    {:appended, two} =
      Projection.append(ctx.db, %{session_key: key, role: "assistant", content: "seen live"})

    {:appended, three} =
      Projection.append(ctx.db, %{session_key: key, role: "assistant", content: "while away"})

    {:ok, state} = Socket.init(ctx.deps)

    # Reconnect with cursor at TWO: replay serves only three (`seq >` two).
    # The cursor OVERSTATES what the client has — it never saw ONE.
    auth = %{
      "type" => "auth",
      "token" => device.token,
      "deviceId" => device.device_id,
      "lastMessageId" => two.id
    }

    {:push, _frames, replaying} = Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

    # ONE's stalled publish finally lands, mid-replay, and is buffered.
    stalled = {:push_message, key, one.seq, %{"type" => "message", "id" => one.id}}
    {:ok, buffered} = Socket.handle_info(stalled, replaying)

    {:push, frames, _live} = Socket.handle_info(:finish_replay, buffered)
    decoded = Enum.map(frames, fn {:text, frame} -> JSON.decode!(frame) end)

    # ONE is below the replay maximum (three.seq) but was NOT replayed — the
    # window excluded it. A high-water drain drops it here, and NOTHING brings
    # it back: every future replay serves `seq >` a cursor that is already past
    # it. It must come through; the client reconciles order by seq.
    assert three.seq > one.seq

    assert decoded == [
             %{"type" => "message", "id" => one.id},
             %{"type" => "sync_complete"}
           ]
  end

  test "work-state-only auth skips chat material, gates inbound chat, and preserves class on re-auth",
       ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{device_id: "state", claimed_name: "State", platform: nil, model: nil})

    {:ok, state} = Socket.init(ctx.deps)

    auth = %{
      "type" => "auth",
      "token" => device.token,
      "deviceId" => device.device_id,
      "subscriptions" => ["work_state"]
    }

    {:push, [{:text, auth_frame}], replaying} =
      Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

    decoded = JSON.decode!(auth_frame)
    assert decoded["type"] == "auth_result"
    assert decoded["sessionKeys"] == []
    refute Map.has_key?(decoded, "streamReadStates")
    assert decoded["streamTailStates"] == %{}
    assert decoded["replayCount"] == 0
    assert Org.list_for_user(ctx.db, device.user_id, false) == []

    {:push, [{:text, sync}], live} = Socket.handle_info(:finish_replay, replaying)
    assert JSON.decode!(sync) == %{"type" => "sync_complete"}

    for frame <- [
          %{"type" => "message", "id" => "c_x", "content" => "no"},
          %{"type" => "stream_read", "sessionKey" => "missing", "lastReadMessageId" => "s_1"}
        ] do
      {:push, {:text, error}, kept} =
        Socket.handle_in({JSON.encode!(frame), opcode: :text}, live)

      assert JSON.decode!(error)["code"] == "invalid_message"
      assert kept.phase == :live
    end

    reauth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}

    {:push, [{:text, _}], reauthing} =
      Socket.handle_in({JSON.encode!(reauth), opcode: :text}, live)

    assert reauthing.conn_ref == live.conn_ref
    assert reauthing.subscriptions == MapSet.new(["work_state"])
    assert Org.list_for_user(ctx.db, device.user_id, false) == []

    {:push, [{:text, _}], live_again} = Socket.handle_info(:finish_replay, reauthing)

    :ok =
      ConnRegistry.publish_work_state(
        ctx.registry,
        device.user_id,
        %{"type" => "work_state_event"},
        fn pid, payload -> send(pid, {:push, payload}) end
      )

    assert_receive {:push, %{"type" => "work_state_event"} = payload}
    assert {:push, {:text, event}, _} = Socket.handle_info({:push, payload}, live_again)

    assert JSON.decode!(event)["type"] == "work_state_event"

    differing = Map.put(reauth, "subscriptions", ["chat"])

    assert {:stop, :normal, 1000, {:text, error}, _} =
             Socket.handle_in({JSON.encode!(differing), opcode: :text}, live_again)

    assert JSON.decode!(error)["code"] == "invalid_message"
  end

  test "default connection re-auth preserves its lifetime class without re-registration", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{
        device_id: "default-reauth",
        claimed_name: "Default",
        platform: nil,
        model: nil
      })

    {:ok, state} = Socket.init(ctx.deps)
    auth = %{"type" => "auth", "token" => device.token, "deviceId" => device.device_id}

    {:push, initial_frames, replaying} =
      Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

    assert Enum.map(initial_frames, fn {:text, frame} -> JSON.decode!(frame)["type"] end) == [
             "auth_result",
             "stream_snapshot"
           ]

    {:push, [{:text, sync}], live} = Socket.handle_info(:finish_replay, replaying)
    assert JSON.decode!(sync) == %{"type" => "sync_complete"}
    assert live.subscriptions == MapSet.new(["chat"])
    assert map_size(:sys.get_state(ctx.registry).conns) == 1

    {:push, reauth_frames, reauthing} =
      Socket.handle_in({JSON.encode!(auth), opcode: :text}, live)

    assert Enum.map(reauth_frames, fn {:text, frame} -> JSON.decode!(frame)["type"] end) == [
             "auth_result",
             "stream_snapshot"
           ]

    assert reauthing.conn_ref == live.conn_ref
    assert reauthing.subscriptions == MapSet.new(["chat"])
    assert map_size(:sys.get_state(ctx.registry).conns) == 1
    refute_receive {:takeover_close}

    {:push, [{:text, second_sync}], live_again} =
      Socket.handle_info(:finish_replay, reauthing)

    assert JSON.decode!(second_sync) == %{"type" => "sync_complete"}
    assert live_again.conn_ref == live.conn_ref
    assert live_again.subscriptions == MapSet.new(["chat"])
  end

  test "invalid subscription sets fail before seeding or registration", ctx do
    {:paired, device} =
      Devices.pair(ctx.db, %{device_id: "bad", claimed_name: "Bad", platform: nil, model: nil})

    for subscriptions <- [[], ["unknown"]] do
      {:ok, state} = Socket.init(ctx.deps)

      auth = %{
        "type" => "auth",
        "token" => device.token,
        "deviceId" => device.device_id,
        "subscriptions" => subscriptions
      }

      assert {:stop, :normal, 1000, {:text, error}, _} =
               Socket.handle_in({JSON.encode!(auth), opcode: :text}, state)

      assert JSON.decode!(error)["code"] == "invalid_message"
      assert map_size(:sys.get_state(ctx.registry).conns) == 0
      assert Org.list_for_user(ctx.db, device.user_id, false) == []
    end
  end
end
