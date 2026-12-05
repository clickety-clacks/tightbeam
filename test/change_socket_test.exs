defmodule Tightbeam.Wire.ChangeSocketTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Devices, Gateway, Ledger, Model, Org, Projection, Roles, StateResources}
  alias Tightbeam.Firehose.{Hub, Registry}
  alias Tightbeam.Wire.ChangeSocket

  setup do
    db = :"change_socket_db_#{System.unique_integer([:positive])}"
    hub = :"change_socket_hub_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({Hub, name: hub})
    :ok = Tightbeam.Schema.ensure_all(db)

    {:paired, device} =
      Devices.pair(db, %{device_id: "d1", claimed_name: "Carla", platform: nil, model: nil})

    {:ok, state} =
      ChangeSocket.init(%{
        db: db,
        firehose_hub: hub,
        cli_token: "org-token",
        firehose_heartbeat_ms: 60_000,
        model_catalog: %{}
      })

    %{db: db, hub: hub, device: device, state: state}
  end

  test "session bearer can subscribe to events from other sessions", ctx do
    session =
      Org.create(ctx.db, %{
        session_key: "agent:session",
        display_name: "Session",
        owner_user_id: ctx.device.user_id,
        origin: "user:#{ctx.device.user_id}",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    {:push, {:text, auth_bytes}, state} =
      inbound(%{"type" => "auth", "token" => session.cli_token}, ctx.state)

    assert %{
             "type" => "auth_result",
             "success" => true,
             "sessionKey" => "agent:session"
           } = JSON.decode!(auth_bytes)

    assert state.principal_kind == :session
    assert state.principal_id == "agent:session"

    {:push, {:text, version_error}, state} =
      inbound(
        %{
          "type" => "subscribe",
          "protocolVersion" => 1,
          "subscriptionId" => "wrong-shape",
          "filters" => %{"sessionKey" => "agent:session"}
        },
        state
      )

    assert JSON.decode!(version_error)["code"] == "invalid_request"

    assert JSON.decode!(version_error)["message"] ==
             "protocolVersion must be 2"

    assert state.subscriptions == %{}

    {:push, {:text, ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "wide",
          "filters" => %{"classes" => ["session."]}
        },
        state
      )

    assert JSON.decode!(ready) == %{
             "type" => "subscription_ready",
             "subscriptionId" => "wide"
           }

    Hub.publish(ctx.hub, %{
      "class" => "session.updated",
      "refs" => %{"sessionKey" => "agent:sibling"},
      "payload" => %{"sessionKey" => "agent:sibling", "rowVersion" => 1}
    })

    assert_receive {:firehose_notice,
                    %{
                      "type" => "change",
                      "subscriptionId" => "wide",
                      "refs" => %{"sessionKey" => "agent:sibling"}
                    }}

    :ok = Hub.delivered(ctx.hub, self())

    {:push, {:text, ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "protocolVersion" => 2,
          "subscriptionId" => "sibling",
          "filters" => %{"sessionKey" => "agent:sibling", "classes" => ["session."]},
          "clientExtension" => %{"ignored" => true}
        },
        state
      )

    assert JSON.decode!(ready) == %{
             "type" => "subscription_ready",
             "subscriptionId" => "sibling"
           }

    assert Map.has_key?(state.subscriptions, "sibling")

    Hub.publish(ctx.hub, %{
      "class" => "session.updated",
      "refs" => %{"sessionKey" => "agent:sibling"},
      "payload" => %{"sessionKey" => "agent:sibling", "rowVersion" => 2}
    })

    deliveries =
      Enum.map(1..2, fn _ ->
        assert_receive {:firehose_notice, notice}
        :ok = Hub.delivered(ctx.hub, self())
        notice["subscriptionId"]
      end)

    assert Enum.sort(deliveries) == ["sibling", "wide"]
  end

  test "organization bearer reads the Firehose as its named user", ctx do
    {:push, {:text, auth_bytes}, state} =
      inbound(
        %{"type" => "auth", "token" => "org-token", "asUser" => ctx.device.user_id},
        ctx.state
      )

    auth_result = JSON.decode!(auth_bytes)

    assert %{
             "type" => "auth_result",
             "success" => true,
             "userId" => user_id,
             "isAdmin" => is_admin
           } = auth_result

    assert user_id == ctx.device.user_id
    assert is_boolean(is_admin)
    refute Map.has_key?(auth_result, "sessionKey")
    assert state.selected_session_key == nil

    {:push, {:text, all_ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "protocolVersion" => 2,
          "subscriptionId" => "all",
          "filters" => %{}
        },
        state
      )

    assert JSON.decode!(all_ready) == %{
             "type" => "subscription_ready",
             "subscriptionId" => "all"
           }

    {:push, {:text, session_ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "protocolVersion" => 2,
          "subscriptionId" => "one-session",
          "filters" => %{"sessionKey" => "selected-session"}
        },
        state
      )

    assert JSON.decode!(session_ready) == %{
             "type" => "subscription_ready",
             "subscriptionId" => "one-session"
           }

    {:push, [{:text, heartbeat}, {:ping, <<>>}], state} =
      ChangeSocket.handle_info(:firehose_heartbeat, state)

    assert JSON.decode!(heartbeat)["type"] == "heartbeat"
    ChangeSocket.terminate(:normal, state)
  end

  test "an unbuildable active notice is reported and subscriptions stay open", ctx do
    session =
      Org.create(ctx.db, %{
        session_key: "agent:notice-recovery",
        display_name: "Notice recovery",
        owner_user_id: ctx.device.user_id,
        origin: "user:#{ctx.device.user_id}",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    enqueue = fn message_id ->
      Ledger.enqueue(ctx.db, %{
        session_key: session.session_key,
        message_id: message_id,
        origin: "user:carla",
        prompt: "queued prompt"
      })
    end

    assert {:ok, malformed_seq} = enqueue.("malformed-notice")
    assert {:ok, valid_seq} = enqueue.("valid-notice")

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE turns SET roleFallback=2 WHERE seq=?1", [malformed_seq])

    {:push, {:text, auth}, state} =
      inbound(%{"type" => "auth", "token" => session.cli_token}, ctx.state)

    assert JSON.decode!(auth)["success"]

    {{:push, {:text, ready}, state}, log} =
      ExUnit.CaptureLog.with_log(fn ->
        subscribe(
          %{
            "type" => "subscribe",
            "protocolVersion" => 2,
            "subscriptionId" => "recovery",
            "filters" => %{"sessionKey" => session.session_key, "classes" => ["turn."]}
          },
          state
        )
      end)

    assert log =~ "active turn notice build failed class=turn.queued turnSeq=#{malformed_seq}"
    assert log =~ "error=ArgumentError"
    assert JSON.decode!(ready)["type"] == "subscription_ready"
    assert state.phase == :live

    assert_receive {:firehose_notice, notice}
    assert notice["class"] == "turn.queued"
    assert notice["refs"]["turnSeq"] == valid_seq

    assert {:push, {:text, queued_event}, state} =
             ChangeSocket.handle_info({:firehose_notice, notice}, state)

    assert JSON.decode!(queued_event)["class"] == "turn.queued"

    assert {:push, [{:text, heartbeat}, {:ping, <<>>}], state} =
             ChangeSocket.handle_info(:firehose_heartbeat, state)

    assert JSON.decode!(heartbeat)["type"] == "heartbeat"

    {{:push, {:text, excluded_ready}, state}, excluded_log} =
      ExUnit.CaptureLog.with_log(fn ->
        subscribe(
          %{
            "type" => "subscribe",
            "protocolVersion" => 2,
            "subscriptionId" => "without-turns",
            "filters" => %{
              "sessionKey" => session.session_key,
              "classes" => ["work_item."]
            }
          },
          state
        )
      end)

    assert excluded_log =~
             "active turn notice build failed class=turn.queued turnSeq=#{malformed_seq}"

    assert JSON.decode!(excluded_ready)["type"] == "subscription_ready"
    assert state.phase == :live
    refute_receive {:firehose_notice, %{"class" => "turn.queued"}}

    assert {:push, [{:text, heartbeat}, {:ping, <<>>}], state} =
             ChangeSocket.handle_info(:firehose_heartbeat, state)

    assert JSON.decode!(heartbeat)["type"] == "heartbeat"

    # A live notice whose payload cannot be encoded closes the feed as before;
    # the log keeps its class and the exception class, not the payload.
    unencodable = put_in(notice, ["payload", "messageId"], %{"secret" => "payload-marker"})

    {closed, closed_log} =
      ExUnit.CaptureLog.with_log(fn ->
        ChangeSocket.handle_info({:firehose_notice, unencodable}, state)
      end)

    assert {:stop, :normal, 1008, _state} = closed
    assert closed_log =~ "change feed notice not delivered phase=encode error=ArgumentError"
    refute closed_log =~ "payload-marker"
    refute closed_log =~ "turn.queued"

    # Malformed class values never reach that log: such a notice is delivered
    # exactly as before this change, and nothing from it is logged.
    for class <- ["secret-class-marker", %{"secret-class-marker" => 1}, 42] do
      malformed = Map.put(notice, "class", class)

      {delivered, delivered_log} =
        ExUnit.CaptureLog.with_log(fn ->
          ChangeSocket.handle_info({:firehose_notice, malformed}, state)
        end)

      assert {:push, {:text, _frame}, _state} = delivered
      refute delivered_log =~ "change feed notice not delivered"
      refute delivered_log =~ "secret-class-marker"
    end

    ChangeSocket.terminate(:normal, state)
  end

  test "a first subscribe starts a credentialless observer for the connection lifetime", ctx do
    {:push, {:text, ready}, observer_state} =
      subscribe(
        %{
          "type" => "subscribe",
          "protocolVersion" => 2,
          "subscriptionId" => "observer",
          "filters" => %{"classes" => ["work_item."]}
        },
        ctx.state
      )

    assert JSON.decode!(ready) == %{
             "type" => "subscription_ready",
             "subscriptionId" => "observer"
           }

    assert observer_state.phase == :live
    assert observer_state.principal_kind == :observer
    assert observer_state.principal_id == "observer"
    assert is_nil(observer_state.credential_digest)
    assert observer_state.subscriptions == %{"observer" => %{"classes" => ["work_item."]}}

    Hub.publish(ctx.hub, notice(ctx, "wi_observer_delivery"))
    assert_receive {:firehose_notice, notice_frame}

    assert {:push, {:text, notice_bytes}, observer_state} =
             ChangeSocket.handle_info({:firehose_notice, notice_frame}, observer_state)

    assert %{"class" => "work_item.updated", "subscriptionId" => "observer"} =
             JSON.decode!(notice_bytes)

    assert {:ok, ^observer_state} =
             inbound(%{"type" => "auth", "token" => "ignored-after-observer"}, observer_state)

    assert {:push, [{:text, heartbeat}, {:ping, <<>>}], heartbeat_state} =
             ChangeSocket.handle_info(:firehose_heartbeat, observer_state)

    assert JSON.decode!(heartbeat)["type"] == "heartbeat"
    assert heartbeat_state.principal_kind == :observer
    assert heartbeat_state.subscriptions == observer_state.subscriptions
    ChangeSocket.terminate(:normal, heartbeat_state)
  end

  test "archetype filters match the subject session and compose with existing filters", ctx do
    state = start_named_hub(ctx)

    {:push, {:text, ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "product-owners",
          "filters" => %{
            "classes" => ["message.created", "tool_call.", "topline.created", "session.spawned"],
            "archetype" => "product-owner"
          }
        },
        state
      )

    assert JSON.decode!(ready)["type"] == "subscription_ready"

    {:push, {:text, scoped_ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "wrong-session",
          "filters" => %{
            "classes" => ["message.created"],
            "archetype" => "product-owner",
            "sessionKey" => "agent:late-coder"
          }
        },
        state
      )

    assert JSON.decode!(scoped_ready)["type"] == "subscription_ready"

    {:push, {:text, unknown_ready}, _state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "unknown-archetype",
          "filters" => %{
            "classes" => ["message.created"],
            "archetype" => "no-such-archetype"
          }
        },
        state
      )

    assert JSON.decode!(unknown_ready)["type"] == "subscription_ready"

    # Both sessions are spawned after subscription_ready (AF3).
    product_owner = create_session(ctx, "agent:late-product-owner", "product-owner")
    coder = create_session(ctx, "agent:late-coder", "coder")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM roles WHERE boundSessionKey=?1", [
               product_owner.session_key
             ])

    with_database_stalled(ctx, fn ->
      for session <- [product_owner, coder], class <- ~w(message.created tool_call.started) do
        Hub.publish(Hub, %{
          "class" => class,
          "refs" => %{"sessionKey" => session.session_key},
          "payload" => %{
            "sessionKey" => session.session_key,
            "sender" => "user:#{ctx.device.user_id}"
          }
        })
      end

      Hub.publish(Hub, %{"class" => "topline.created", "refs" => %{}, "payload" => %{}})
      hub_barrier!()
    end)

    assert received_notices() == [
             {"product-owners", "session.spawned", "agent:late-product-owner"},
             {"product-owners", "message.created", "agent:late-product-owner"},
             {"product-owners", "tool_call.started", "agent:late-product-owner"}
           ]
  end

  test "archetype filters use the current committed archetype after retirement and repointing",
       ctx do
    state = start_named_hub(ctx)
    session = create_session(ctx, "agent:archetype-repoint", "product-owner")
    coder = create_session(ctx, "agent:archetype-role-coder", "coder")

    Roles.create!(ctx.db, "archetype-filter-role", ctx.device.user_id, session.session_key)

    {:push, {:text, po_ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "product-owner",
          "filters" => %{
            "classes" => ["message.created", "session."],
            "archetype" => "product-owner"
          }
        },
        state
      )

    assert JSON.decode!(po_ready)["type"] == "subscription_ready"

    {:push, {:text, reviewer_ready}, _state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "reviewer-code",
          "filters" => %{"classes" => ["session."], "archetype" => "reviewer-code"}
        },
        state
      )

    assert JSON.decode!(reviewer_ready)["type"] == "subscription_ready"

    # Rebinding a role changes no archetype delivery (AF4).
    assert :ok = Roles.bind(ctx.db, "archetype-filter-role", coder.session_key)

    with_database_stalled(ctx, fn ->
      for subject <- [session, coder] do
        Hub.publish(Hub, %{
          "class" => "message.created",
          "refs" => %{"sessionKey" => subject.session_key},
          "payload" => %{"sessionKey" => subject.session_key}
        })
      end

      hub_barrier!()
    end)

    assert received_notices() == [
             {"product-owner", "message.created", "agent:archetype-repoint"}
           ]

    # Retirement keeps the archetype; the committed session.retired matches it (AF4).
    assert %{state: "retired"} =
             Org.retire(ctx.db, session.session_key, "user:#{ctx.device.user_id}", 1_000)

    with_database_stalled(ctx, fn -> hub_barrier!() end)

    assert {"product-owner", "session.retired", "agent:archetype-repoint"} in received_notices()

    # The repoint's own session.updated matches the resulting archetype (AF5).
    assert {:ok, _repointed} =
             Org.repoint_retired_archetype(ctx.db, session.session_key, "reviewer-code")

    with_database_stalled(ctx, fn ->
      Hub.publish(Hub, %{
        "class" => "message.created",
        "refs" => %{"sessionKey" => session.session_key},
        "payload" => %{"sessionKey" => session.session_key}
      })

      hub_barrier!()
    end)

    assert received_notices() == [
             {"reviewer-code", "session.updated", "agent:archetype-repoint"}
           ]
  end

  test "a stalled database does not delay archetype matching or the hub's heartbeat answer",
       ctx do
    state = start_named_hub(ctx)
    product_owner = create_session(ctx, "agent:stall-product-owner", "product-owner")
    coder = create_session(ctx, "agent:stall-coder", "coder")

    {:push, _ready, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "all-messages",
          "filters" => %{"classes" => ["message.created"]}
        },
        state
      )

    {:push, _ready, _state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "product-owners",
          "filters" => %{"archetype" => "product-owner"}
        },
        state
      )

    before = hub_barrier!()

    # The heartbeat asks the hub for this sequence with a 5 second deadline;
    # it must answer while every notice is matched against a stalled database.
    with_database_stalled(ctx, fn ->
      for _ <- 1..50, session <- [product_owner, coder] do
        Hub.publish(Hub, %{
          "class" => "message.created",
          "refs" => %{"sessionKey" => session.session_key},
          "payload" => %{"sessionKey" => session.session_key}
        })
      end

      assert hub_barrier!() == before + 150
    end)

    notices = received_notices()
    assert Enum.count(notices, &match?({"all-messages", _, _}, &1)) == 100

    assert Enum.filter(notices, &match?({"product-owners", _, _}, &1)) ==
             List.duplicate({"product-owners", "message.created", product_owner.session_key}, 50)
  end

  test "a hub started after sessions exist matches them from its start-up load", ctx do
    # No hub is listening by the production name yet, so these spawns reach none.
    product_owner = create_session(ctx, "agent:preexisting-product-owner", "product-owner")
    coder = create_session(ctx, "agent:preexisting-coder", "coder")
    state = start_named_hub(ctx)

    {:push, _ready, _state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "product-owners",
          "filters" => %{"classes" => ["message.created"], "archetype" => "product-owner"}
        },
        state
      )

    with_database_stalled(ctx, fn ->
      for session <- [product_owner, coder] do
        Hub.publish(Hub, %{
          "class" => "message.created",
          "refs" => %{"sessionKey" => session.session_key},
          "payload" => %{"sessionKey" => session.session_key}
        })
      end

      hub_barrier!()
    end)

    assert received_notices() == [
             {"product-owners", "message.created", "agent:preexisting-product-owner"}
           ]
  end

  test "archetype filters accept null and reject non-string values", ctx do
    {:push, {:text, error}, _state} =
      inbound(
        %{
          "type" => "subscribe",
          "subscriptionId" => "invalid-archetype",
          "filters" => %{"archetype" => 7}
        },
        ctx.state
      )

    assert JSON.decode!(error) == %{
             "type" => "error",
             "code" => "invalid_request",
             "message" => "invalid filters"
           }

    {:push, {:text, ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "no-archetype",
          "filters" => %{"archetype" => nil}
        },
        ctx.state
      )

    assert JSON.decode!(ready) == %{
             "type" => "subscription_ready",
             "subscriptionId" => "no-archetype"
           }

    assert state.subscriptions["no-archetype"] == %{"archetype" => nil}

    Hub.publish(ctx.hub, %{"class" => "topline.created", "refs" => %{}, "payload" => %{}})
    _barrier = Hub.sequence(ctx.hub, self())

    assert_receive {:firehose_notice,
                    %{
                      "class" => "topline.created",
                      "subscriptionId" => "no-archetype"
                    }}

    :ok = Hub.delivered(ctx.hub, self())
  end

  test "archetype-only subscriptions do not add active-turn snapshots", ctx do
    session =
      Org.create(ctx.db, %{
        session_key: "agent:active-product-owner",
        display_name: "Active product owner",
        owner_user_id: ctx.device.user_id,
        origin: "user:#{ctx.device.user_id}",
        archetype: "product-owner",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    {:appended, message} =
      Projection.append(ctx.db, %{
        session_key: session.session_key,
        role: "user",
        content: "queued before subscribe"
      })

    assert {:ok, _seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: session.session_key,
               message_id: message.id,
               origin: "user:#{ctx.device.user_id}",
               prompt: message.content
             })

    {:push, {:text, ready}, _state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "archetype-only",
          "filters" => %{"classes" => ["turn."], "archetype" => "product-owner"}
        },
        ctx.state
      )

    assert JSON.decode!(ready)["type"] == "subscription_ready"
    refute_receive {:firehose_notice, _}
  end

  test "credentialless observer remains connected on session retirement without owner", ctx do
    {:push, {:text, ready}, observer_state} =
      subscribe(
        %{
          "type" => "subscribe",
          "protocolVersion" => 2,
          "subscriptionId" => "observer-retirement",
          "filters" => %{"classes" => ["session.retired"]}
        },
        ctx.state
      )

    assert JSON.decode!(ready)["subscriptionId"] == "observer-retirement"

    Hub.publish(ctx.hub, %{
      "class" => "session.retired",
      "refs" => %{"sessionKey" => "agent:retired"},
      "payload" => %{"sessionKey" => "agent:retired"}
    })

    assert_receive {:firehose_notice, notice}
    assert notice["class"] == "session.retired"

    assert {:push, {:text, retired}, live_state} =
             ChangeSocket.handle_info({:firehose_notice, notice}, observer_state)

    assert JSON.decode!(retired)["class"] == "session.retired"
    assert live_state.phase == :live
    assert live_state.principal_kind == :observer
    refute_receive :firehose_revoked
    ChangeSocket.terminate(:normal, live_state)
  end

  test "a stored queued turn precedes another session's running-turn snapshot", ctx do
    Devices.add_user(ctx.db, "other", false)

    subscriber =
      Org.create(ctx.db, %{
        session_key: "agent:other-subscriber",
        display_name: "Other subscriber",
        owner_user_id: "other",
        origin: "user:other",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    target =
      Org.create(ctx.db, %{
        session_key: "agent:carla-target",
        display_name: "Carla target",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO work_items(id,title,ownerUserId,createdByUser,createdAt) " <>
                 "VALUES ('wi_dialog','Dialog','carla','carla',1)"
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,workItemId) " <>
                 "VALUES ('asg_dialog','Dialog',?1,'carla',1,'wi_dialog')",
               [target.session_key]
             )

    assert {:ok, queued_seq} =
             Ledger.enqueue(ctx.db, %{
               session_key: target.session_key,
               message_id: "queued-message",
               origin: "user:carla",
               prompt: "queued prompt"
             })

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO turns " <>
                 "(sessionKey, messageId, origin, prompt, status, createdAt, startedAt, assignmentId) " <>
                 "VALUES (?1, ?2, ?3, ?4, 'running', ?5, ?6, 'asg_dialog')",
               [target.session_key, "target-message", "user:carla", "active prompt", 1, 1]
             )

    {:push, {:text, auth}, state} =
      inbound(%{"type" => "auth", "token" => subscriber.cli_token}, ctx.state)

    assert JSON.decode!(auth)["success"]
    assert state.principal_kind == :session
    assert state.is_admin == false

    {:push, {:text, ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "protocolVersion" => 2,
          "subscriptionId" => "other-session-turn",
          "filters" => %{
            "sessionKey" => target.session_key,
            "classes" => ["turn."]
          }
        },
        state
      )

    assert JSON.decode!(ready)["subscriptionId"] == "other-session-turn"
    assert_receive {:firehose_notice, queued_notice}
    assert queued_notice["class"] == "turn.queued"
    assert queued_notice["refs"]["turnSeq"] == queued_seq
    assert queued_notice["payload"]["status"] == "queued"

    assert {:push, {:text, queued_event}, state} =
             ChangeSocket.handle_info({:firehose_notice, queued_notice}, state)

    assert JSON.decode!(queued_event)["class"] == "turn.queued"

    assert_receive {:firehose_notice, notice}
    assert notice["class"] == "turn.started"
    assert notice["refs"]["sessionKey"] == target.session_key
    assert notice["refs"]["assignmentId"] == "asg_dialog"
    assert notice["refs"]["workItemId"] == "wi_dialog"
    assert notice["payload"]["jobRef"] == nil

    assert {:push, {:text, turn_event}, state} =
             ChangeSocket.handle_info({:firehose_notice, notice}, state)

    assert JSON.decode!(turn_event)["class"] == "turn.started"

    assert {:push, [{:text, heartbeat}, {:ping, <<>>}], state} =
             ChangeSocket.handle_info(:firehose_heartbeat, state)

    assert JSON.decode!(heartbeat)["type"] == "heartbeat"
    ChangeSocket.terminate(:normal, state)
  end

  test "an unusable first auth frame continues as an observer", ctx do
    for auth_frame <- [
          %{"type" => "auth"},
          %{"type" => "auth", "token" => ""},
          %{"type" => "auth", "token" => "unverifiable-token"}
        ] do
      assert {:ok, observer_state} = inbound(auth_frame, ctx.state)
      assert observer_state.phase == :live
      assert observer_state.principal_kind == :observer
      assert observer_state.principal_id == "observer"
      assert is_nil(observer_state.credential_digest)
      assert observer_state.subscriptions == %{}

      {:push, {:text, ready}, subscribed_state} =
        subscribe(
          %{
            "type" => "subscribe",
            "protocolVersion" => 2,
            "subscriptionId" => "observer",
            "filters" => %{}
          },
          observer_state
        )

      assert JSON.decode!(ready) == %{
               "type" => "subscription_ready",
               "subscriptionId" => "observer"
             }

      assert subscribed_state.principal_kind == :observer
      assert subscribed_state.subscriptions == %{"observer" => %{}}
      ChangeSocket.terminate(:normal, subscribed_state)
    end
  end

  test "auth is in-band and subscriptions are multiplexed with conjunctive filters", ctx do
    {:push, {:text, auth_bytes}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    assert %{"type" => "auth_result", "success" => true, "userId" => "carla"} =
             JSON.decode!(auth_bytes)

    {:push, {:text, _ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "work",
          "filters" => %{"classes" => ["work_item."], "workItemId" => "wi_1"}
        },
        state
      )

    {:push, {:text, _ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "all-work",
          "filters" => %{"classes" => ["work_item."]}
        },
        state
      )

    notice = notice(ctx, "wi_1")

    Hub.publish(ctx.hub, notice)

    decoded =
      Enum.map(1..2, fn _ ->
        assert_receive {:firehose_notice, frame}

        assert {:push, {:text, bytes}, ^state} =
                 ChangeSocket.handle_info({:firehose_notice, frame}, state)

        JSON.decode!(bytes)
      end)

    assert Enum.map(decoded, & &1["subscriptionId"]) |> Enum.sort() == ["all-work", "work"]
    assert Enum.map(decoded, & &1["seq"]) |> Enum.sort() == [1, 2]
  end

  test "the 101st subscription is a typed invalid_request", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    state =
      Enum.reduce(1..100, state, fn index, state ->
        {:push, {:text, _ready}, state} =
          subscribe(
            %{
              "type" => "subscribe",
              "subscriptionId" => "s#{index}"
            },
            state
          )

        state
      end)

    {:push, {:text, error}, _state} =
      inbound(
        %{"type" => "subscribe", "subscriptionId" => "s101"},
        state
      )

    assert %{"type" => "error", "code" => "invalid_request", "message" => message} =
             JSON.decode!(error)

    assert message =~ "100"
  end

  test "heartbeat carries the latest connection sequence", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    {:push, {:text, _ready}, state} =
      subscribe(
        %{"type" => "subscribe", "subscriptionId" => "all"},
        state
      )

    Hub.publish(ctx.hub, notice(ctx, "wi_trailing"))
    assert_receive {:firehose_notice, _suppressed_delivery}

    assert {:push, [{:text, bytes}, {:ping, <<>>}], _state} =
             ChangeSocket.handle_info(:firehose_heartbeat, state)

    assert JSON.decode!(bytes) == %{"type" => "heartbeat", "seq" => 1}
    assert bytes == JSON.encode!(%{"type" => "heartbeat", "seq" => 1})
    assert state.credential_digest == :crypto.hash(:sha256, ctx.device.token)
    refute ctx.device.token in Map.values(Map.from_struct(state))
  end

  test "a withheld notice stays silent and does not advance the sequence", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    {:push, {:text, _ready}, state} =
      subscribe(
        %{
          "type" => "subscribe",
          "subscriptionId" => "work",
          "filters" => %{"classes" => ["work_item."]}
        },
        state
      )

    Hub.publish(ctx.hub, notice(ctx, "change-before-withheld"))
    assert_receive {:firehose_notice, first}
    assert first["seq"] == 1

    assert {:push, {:text, _bytes}, state} =
             ChangeSocket.handle_info({:firehose_notice, first}, state)

    withheld =
      notice(ctx, "change-withheld")
      |> Map.update!("payload", &Map.put(&1, "nested", %{"token" => "withheld-test-value"}))

    Hub.publish(ctx.hub, withheld)

    assert Hub.sequence(ctx.hub, self()) == 1
    refute_receive {:firehose_notice, _notice}, 50
    assert is_pid(Process.whereis(ctx.hub))

    Hub.publish(ctx.hub, notice(ctx, "change-after-withheld"))
    assert_receive {:firehose_notice, after_withheld}
    assert after_withheld["seq"] == 2
    assert after_withheld["refs"]["workItemId"] == "change-after-withheld"

    assert {:push, {:text, bytes}, _state} =
             ChangeSocket.handle_info({:firehose_notice, after_withheld}, state)

    assert JSON.decode!(bytes)["seq"] == 2
  end

  test "heartbeat closes a revoked credential without a revocation notice", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    :ok = Devices.revoke(ctx.db, ctx.device.device_id)

    assert {:stop, :normal, 1008, ^state} =
             ChangeSocket.handle_info(:firehose_heartbeat, state)
  end

  test "heartbeat closes a rotated credential without a revocation notice", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    replacement = Devices.approve(ctx.db, ctx.device.device_id)
    assert replacement.status == "allowlisted"
    refute replacement.token == ctx.device.token

    assert {:stop, :normal, 1008, ^state} =
             ChangeSocket.handle_info(:firehose_heartbeat, state)
  end

  test "heartbeat closes a missing device without a revocation notice", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    {:ok, _} =
      DB.query(ctx.db, "DELETE FROM device_versions WHERE deviceId = ?1", [ctx.device.device_id])

    {:ok, _} = DB.query(ctx.db, "DELETE FROM devices WHERE deviceId = ?1", [ctx.device.device_id])
    assert Devices.by_id(ctx.db, ctx.device.device_id) == nil

    assert {:stop, :normal, 1008, ^state} =
             ChangeSocket.handle_info(:firehose_heartbeat, state)
  end

  test "heartbeat closes a disallowed device even if its credential is unchanged", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    {:ok, _} =
      DB.query(ctx.db, "UPDATE devices SET status = 'denied' WHERE deviceId = ?1", [
        ctx.device.device_id
      ])

    assert Devices.by_id(ctx.db, ctx.device.device_id).token == ctx.device.token

    assert {:stop, :normal, 1008, ^state} =
             ChangeSocket.handle_info(:firehose_heartbeat, state)
  end

  test "a retirement affecting the authenticated owner closes with policy code", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    retirement = %{
      "class" => "session.retired",
      "refs" => %{"sessionKey" => "agent:worker"},
      "payload" => %{"sessionKey" => "agent:worker", "ownerUserId" => "carla"}
    }

    Hub.publish(ctx.hub, retirement)
    assert_receive :firehose_revoked

    assert {:stop, :normal, 1008, ^state} =
             ChangeSocket.handle_info(:firehose_revoked, state)
  end

  test "publication before the registration cut is never delivered", ctx do
    {:push, {:text, _auth}, _state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    socket = self()
    :ok = :sys.suspend(ctx.hub)
    Hub.publish(ctx.hub, notice(ctx, "wi_before"))
    subscribe = Task.async(fn -> Hub.subscribe(ctx.hub, socket, "work", %{}) end)
    :ok = :sys.resume(ctx.hub)
    assert :ok = Task.await(subscribe)
    refute_receive {:firehose_notice, _notice}, 50

    Hub.publish(ctx.hub, notice(ctx, "wi_after"))
    assert_receive {:firehose_notice, %{"refs" => %{"workItemId" => "wi_after"}, "seq" => 1}}
  end

  test "a matching archetype event over the byte backlog closes with retryable code", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, start_named_hub(ctx))

    session = create_session(ctx, "agent:backlog-product-owner", "product-owner")

    :ok =
      Hub.subscribe(Hub, self(), "work", %{
        "classes" => ["message.created"],
        "archetype" => "product-owner"
      })

    Hub.publish(Hub, %{
      "class" => "message.created",
      "refs" => %{"sessionKey" => session.session_key},
      "payload" => %{"content" => String.duplicate("x", 65 * 1_024 * 1_024)}
    })

    assert Hub.sequence(Hub, self()) == 1
    assert %{overflowed: true, seq: 1} = Hub.connection_stats(Hub, self())
    assert_receive :firehose_overflow, 5_000
    refute_receive {:firehose_notice, _notice}

    assert {:stop, :normal, 4008, {:text, reload}, ^state} =
             ChangeSocket.handle_info(:firehose_overflow, state)

    assert JSON.decode!(reload) == %{
             "type" => "reload_required",
             "reason" => "backlog_overflow"
           }

    ChangeSocket.terminate(:normal, state)
  end

  test "more than 1,000 matching notices fit below the byte backlog limit", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    :ok = Hub.subscribe(ctx.hub, self(), "work", %{"classes" => ["work_item."]})
    :ok = :sys.suspend(ctx.hub)

    try do
      Enum.each(1..1_500, fn index ->
        id = "work-#{index}"

        Hub.publish(ctx.hub, %{
          "class" => "work_item.updated",
          "refs" => %{"workItemId" => id},
          "payload" => %{"id" => id}
        })
      end)
    after
      :ok = :sys.resume(ctx.hub)
    end

    assert Hub.sequence(ctx.hub, self()) == 1_500
    assert %{overflowed: false, queued: 1_500, seq: 1_500} = Hub.connection_stats(ctx.hub, self())
    refute_received :firehose_overflow
    assert_receive {:firehose_notice, %{"seq" => 1}}
    assert_receive {:firehose_notice, %{"seq" => 1_500}}

    ChangeSocket.terminate(:normal, state)
  end

  test "gateway shutdown closes change sockets with restarting code", ctx do
    {:push, {:text, _auth}, state} =
      inbound(%{"type" => "auth", "token" => ctx.device.token}, ctx.state)

    shutdown = Task.async(fn -> Hub.shutdown(ctx.hub) end)
    assert_receive :firehose_shutdown
    refute Task.yield(shutdown, 0)
    assert {:stop, :normal, 1012, ^state} = ChangeSocket.handle_info(:firehose_shutdown, state)
    assert :ok = Task.await(shutdown)
  end

  test "gateway shutdown closes an upgraded pre-auth socket with restarting code", ctx do
    state = ctx.state
    shutdown = Task.async(fn -> Hub.shutdown(ctx.hub) end)
    assert_receive :firehose_shutdown
    refute Task.yield(shutdown, 0)

    assert {:stop, :normal, 1012, ^state} =
             ChangeSocket.handle_info(:firehose_shutdown, state)

    assert :ok = Task.await(shutdown)
  end

  test "registry rows are both-way unique and cover effects from the real gateway table", ctx do
    rows = Registry.rows()
    config = %{db: ctx.db}
    handlers = Gateway.handlers(config)
    handler_effects = Gateway.handler_effects(config)
    {:module, Tightbeam.StateResources} = Code.ensure_loaded(Tightbeam.StateResources)

    assert map_size(rows) ==
             rows |> Map.values() |> Enum.map(& &1.class) |> Enum.uniq() |> length()

    assert Enum.all?(rows, fn {class, row} ->
             class == row.class and row.op in ~w(upsert delete) and
               function_exported?(Tightbeam.StateResources, row.serializer, 1)
           end)

    assert Enum.all?(Registry.observational_classes(), &match?(:error, Registry.fetch(&1)))

    assert Enum.sort(
             Map.keys(rows) ++
               Map.keys(Registry.invalidation_rows()) ++ Registry.observational_classes()
           ) == Registry.classes()

    assert Map.keys(handlers) |> Enum.sort() == Map.keys(handler_effects) |> Enum.sort()
    assert_registry_match!(handler_effects, rows)

    assert_raise ArgumentError, ~r/every executable handler must bind/, fn ->
      Gateway.compile_handler_specs!(%{"unclassified-mutator" => fn _call -> %{} end})
    end

    assert_raise ArgumentError,
                 ~r/registry mismatch.*extra classes=\["critical_lease.updated"\]/,
                 fn ->
                   assert_registry_match!(
                     handler_effects,
                     Map.delete(rows, "critical_lease.updated")
                   )
                 end

    extra_row = %{class: "unregistered.extra", op: "upsert", serializer: :work_item}

    assert_raise ArgumentError,
                 ~r/registry mismatch.*missing classes=\["unregistered.extra"\]/,
                 fn ->
                   assert_registry_match!(
                     handler_effects,
                     Map.put(rows, "unregistered.extra", extra_row)
                   )
                 end

    expected_admin_rows = %{
      "config.updated" => {"config", ["key"], :query_config, :config, :config_visible?},
      "host_env.updated" =>
        {"host environment", ["host", "harness", "name"], :query_host_environment,
         :host_environment, :host_environment_visible?},
      "identity.updated" =>
        {"identity", ["name"], :query_identity, :identity, :identity_visible?},
      "host.registered" => {"hosts", ["host"], :query_host, :host, :host_visible?},
      "kungfu.updated" => {"kungfu", ["name"], :query_kungfu, :kungfu, :kungfu_visible?},
      "user.promoted" => {"users", ["userId"], :query_user, :user, :user_visible?},
      "user.demoted" => {"users", ["userId"], :query_user, :user, :user_visible?}
    }

    assert Map.new(expected_admin_rows, fn {class, expected} ->
             row = Map.fetch!(rows, class)

             actual =
               {row.resource, row.primary_refs, row.query, row.serializer, row.visibility}

             assert actual == expected
             {class, actual}
           end) == expected_admin_rows
  end

  test "condition facts share owner visibility and critical state is admin-only", ctx do
    fact = %{
      "class" => "condition_fact.filed",
      "refs" => %{"principal" => "user:carla"},
      "payload" => %{"factId" => 1, "origin" => "user:carla"}
    }

    assert Tightbeam.StateVisibility.visible?(ctx.db, fact, "carla", false)
    refute Tightbeam.StateVisibility.visible?(ctx.db, fact, "other", false)

    critical = %{
      "class" => "critical_lease.updated",
      "refs" => %{"sessionKey" => "agent:worker"},
      "payload" => %{"sessionKey" => "agent:worker"}
    }

    assert Tightbeam.StateVisibility.visible?(ctx.db, critical, "carla", true)
    refute Tightbeam.StateVisibility.visible?(ctx.db, critical, "carla", false)
  end

  # Session writes hand their committed rows to the hub registered under the
  # production name, as in the gateway. Archetype tests subscribe through it.
  defp start_named_hub(ctx) do
    start_supervised!(Supervisor.child_spec({Hub, name: Hub, db: ctx.db}, id: :named_hub))

    {:ok, state} =
      ChangeSocket.init(%{
        db: ctx.db,
        firehose_hub: Hub,
        cli_token: "org-token",
        firehose_heartbeat_ms: 60_000,
        model_catalog: %{}
      })

    state
  end

  defp create_session(ctx, session_key, archetype) do
    Org.create(ctx.db, %{
      session_key: session_key,
      display_name: session_key,
      owner_user_id: ctx.device.user_id,
      origin: "user:#{ctx.device.user_id}",
      archetype: archetype,
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })
  end

  # Holds the database owner, as a slow database does, while `fun` runs.
  defp with_database_stalled(ctx, fun) do
    db = GenServer.whereis(ctx.db)
    :ok = :sys.suspend(db)

    try do
      fun.()
    after
      :ok = :sys.resume(db)
    end
  end

  # The hub call a socket heartbeat makes; it fails if the hub cannot answer in time.
  defp hub_barrier!, do: GenServer.call(Hub, {:sequence, self()}, 1_000)

  defp received_notices do
    receive do
      {:firehose_notice, notice} ->
        [
          {notice["subscriptionId"], notice["class"], notice["refs"]["sessionKey"]}
          | received_notices()
        ]
    after
      0 -> []
    end
  end

  defp inbound(payload, state),
    do: ChangeSocket.handle_in({JSON.encode!(payload), opcode: :text}, state)

  defp subscribe(payload, state) do
    assert {:ok, subscribed} = inbound(payload, state)
    assert_receive {:firehose_control, ready}
    result = ChangeSocket.handle_info({:firehose_control, ready}, subscribed)
    :ok = Hub.delivered(subscribed.deps.firehose_hub, self())
    result
  end

  defp assert_registry_match!(handler_effects, rows) do
    # The cleanup worker and explicit release commit these lifecycle events.
    # The archival tests verify the emitted classes.
    {:module, Tightbeam.Artifacts} = Code.ensure_loaded(Tightbeam.Artifacts)
    assert function_exported?(Tightbeam.Artifacts, :archive_cleaned_in_txn, 3)
    assert function_exported?(Tightbeam.Artifacts, :release, 2)

    # TurnEvents commits these event rows outside the executable Gateway handlers.
    declared =
      Enum.sort(
        Gateway.emitted_state_classes(handler_effects) ++
          ~w(message.segment_recorded tool_call.event_recorded)
      )

    registered =
      rows
      |> Enum.reject(fn {_class, row} -> row[:snapshot_only] end)
      |> Enum.map(fn {class, _row} -> class end)
      |> Enum.sort()

    extra = declared -- registered
    missing = registered -- declared

    if extra != [] or missing != [] do
      raise ArgumentError,
            "firehose registry mismatch: extra classes=#{inspect(extra)} " <>
              "missing classes=#{inspect(missing)}"
    end

    :ok
  end

  defp notice(ctx, id) do
    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO work_items(id,title,ownerUserId,state,createdByUser,createdAt)
        VALUES (?1,'Socket fixture','carla','open','carla',1)
        """,
        [id]
      )

    payload =
      StateResources.query_work_item(ctx.db, id, %{principal: {:user, "carla"}})
      |> StateResources.work_item()

    %{
      "class" => "work_item.updated",
      "resource" => "work-items",
      "op" => "upsert",
      "occurredAt" => 1,
      "refs" => %{"workItemId" => id, "ownerUserId" => "carla"},
      "payload" => payload
    }
  end
end
