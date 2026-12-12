defmodule Tightbeam.Wire.SeamTest do
  @moduledoc """
  A param the CLI puts on the wire must reach the handler that acts on it.

  `assign --reviews` was underscored to `:reviews`, which no handler reads, so
  every review link silently landed NULL and the unknown-target check that
  guards it never ran.

  Proven from the wire shape through the real router and the real handler to the
  persisted row. The bodies here are written by hand to match what the CLI emits
  — `cli/src/dispatch.rs`'s own tests pin those bytes, and this file's business
  is what the substrate does with them. Asserting at `atomize_params/2` alone
  would not have caught the defect, because a name can translate correctly and
  still be read under a different one downstream.
  """

  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  import Plug.Test
  import Plug.Conn

  alias Tightbeam.{
    DB,
    Gateway,
    HarklightLifecycle,
    Org,
    Roles,
    Rules,
    Wakes,
    WorkItems
  }

  alias Tightbeam.Wire.Router

  setup do
    db = :"wire_seam_db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = Tightbeam.Schema.ensure_all(db)

    {:ok, _} =
      DB.query(db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1)")

    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-wire-seam-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(base_dir) end)
    Tightbeam.Archetypes.load!(base_dir)

    handlers = Gateway.handlers(%{db: db, base_dir: base_dir, wake_tick_ms: 1_000})
    Rules.load!(System.tmp_dir!(), Map.keys(handlers))

    %{
      db: db,
      opts: [
        db: db,
        base_dir: base_dir,
        handlers: handlers,
        cli_token: "tbc_wire_seam",
        session_status: fn _ -> nil end
      ]
    }
  end

  test "work-item-icebox reason crosses the camelCase wire into the handler", ctx do
    owner = "wire-test-owner"

    {:ok, _} =
      DB.query(ctx.db, "INSERT INTO users (userId, isAdmin, createdAt) VALUES (?1, 0, 1)", [owner])

    item =
      WorkItems.__handle__(ctx.db, "work-item-create", %{
        verb: "work-item-create",
        origin: "user:#{owner}",
        principal: {:user, owner},
        session_key: nil,
        params: %{title: "Wire icebox reason"}
      })

    result =
      ok!(
        dispatch_cli(ctx, "tbc_wire_seam", %{
          verb: "work-item-icebox",
          asUser: owner,
          params: %{
            "workItemId" => item.id,
            "reason" => "waiting for review"
          }
        })
      )

    assert result["workItem"]["state"] == "iceboxed"
    assert result["workItem"]["failReason"] == "waiting for review"

    assert {:ok, [["iceboxed", "waiting for review"]]} =
             DB.query(ctx.db, "SELECT state, failReason FROM work_items WHERE id=?1", [item.id])
  end

  test "authenticated wake cancellation crosses the wire with exact envelopes", ctx do
    wake =
      Wakes.schedule(ctx.db, %{
        session_key: "wire-cancel",
        origin: "user:carla",
        prompt: "cancel through the wire",
        due_at: 1_000
      })

    wrong_origin =
      Wakes.schedule(ctx.db, %{
        session_key: "wire-cancel",
        origin: "user:other",
        prompt: "do not cancel through the wire",
        due_at: 2_000
      })

    assert ok!(
             dispatch_cli(ctx, "tbc_wire_seam", %{
               verb: "wake",
               asUser: "carla",
               params: %{"cancelWakeId" => wake.wake_id}
             })
           ) == %{"canceled" => true}

    assert {:ok, [[event_id, causal_source_id]]} =
             DB.query(
               ctx.db,
               """
               SELECT e.id, c.causalSourceId
               FROM events e
               JOIN wake_cancellations c ON c.causalSourceId=CAST(e.id AS TEXT)
               WHERE c.wakeId=?1 AND e.kind='verb' AND e.verb='wake'
               """,
               [wake.wake_id]
             )

    assert event_id > 0
    assert causal_source_id == Integer.to_string(event_id)

    assert ok!(
             dispatch_cli(ctx, "tbc_wire_seam", %{
               verb: "wake",
               asUser: "carla",
               params: %{"cancelWakeId" => wrong_origin.wake_id}
             })
           ) == %{"canceled" => false}

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1",
               [wake.wake_id]
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1",
               [wrong_origin.wake_id]
             )

    assert Wakes.get(ctx.db, wake.wake_id).state == "canceled"
    assert Wakes.get(ctx.db, wrong_origin.wake_id).state == "pending"
  end

  test "a holder withdraws its own dependency wake through the wire", ctx do
    holder = create_session(ctx.db, "g23-holder", "carla")
    resolver = create_session(ctx.db, "g23-resolver", "carla")
    verifier = create_session(ctx.db, "g23-verifier", "carla")
    stranger = create_session(ctx.db, "g23-stranger", "carla")

    Roles.create!(ctx.db, "g23-holder-role", "carla", holder.session_key)
    Roles.create!(ctx.db, "g23-stranger-role", "carla", stranger.session_key)

    rules_dir = Path.join(ctx.opts[:base_dir], "identity/rules")
    File.mkdir_p!(rules_dir)

    File.write!(Path.join(rules_dir, "verification.toml"), """
    [[policy]]
    name = "accountable-dependency-verifier"
    purpose = "wait-verification-admission"
    when = [
      { fact = "verifier.open", op = "eq", value = true },
      { fact = "verifier.holder_is_other", op = "eq", value = true },
    ]
    verification = { trigger = "registration", terminal = "bound-verdict-or-obligation-terminal", fallback = "wake-due-at" }
    """)

    Rules.load!(ctx.opts[:base_dir], Map.keys(ctx.opts[:handlers]))

    for {session, subject} <- [
          {holder, "g23 holder assignment"},
          {resolver, "g23 resolver assignment"},
          {verifier, "g23 verifier assignment"}
        ] do
      assert is_map(
               ok!(
                 dispatch_cli(ctx, holder.cli_token, %{
                   verb: "assign",
                   as: "g23-holder-role",
                   sessionKey: session.session_key,
                   params: %{subject: subject}
                 })
               )
             )
    end

    holder_assignment = assignment_id(ctx.db, "g23 holder assignment")
    resolver_assignment = assignment_id(ctx.db, "g23 resolver assignment")
    verifier_assignment = assignment_id(ctx.db, "g23 verifier assignment")

    assert {:ok, [["open"], ["open"], ["open"]]} =
             DB.query(
               ctx.db,
               "SELECT state FROM assignments WHERE id IN (?1, ?2, ?3) ORDER BY id",
               [holder_assignment, resolver_assignment, verifier_assignment]
             )

    predicate = %{
      "conditions" => [
        %{"fact" => "assignment.state", "op" => "eq", "value" => "completed"}
      ],
      "bindings" => %{"assignmentId" => resolver_assignment},
      "resolverRef" => %{"kind" => "assignment", "id" => resolver_assignment},
      "necessity" => "The named resolver owns the prerequisite output.",
      "verificationRef" => %{"kind" => "assignment", "id" => verifier_assignment}
    }

    assert is_map(
             ok!(
               dispatch_cli(ctx, holder.cli_token, %{
                 verb: "wake",
                 as: "g23-holder-role",
                 sessionKey: holder.session_key,
                 params: %{
                   prompt: "wait for the resolver",
                   afterMs: 60_000,
                   waitReason: "Waiting for the resolver disposition",
                   assignmentId: holder_assignment,
                   predicate: predicate,
                   nudge: false
                 }
               })
             )
           )

    assert {:ok, [[wake_id]]} =
             DB.query(
               ctx.db,
               "SELECT wakeId FROM wakes WHERE assignmentId=?1 AND waitMode='dependency'",
               [holder_assignment]
             )

    assert Wakes.get(ctx.db, wake_id).state == "pending"

    # A different session principal cannot cancel the holder's origin, and the
    # refusal must not consume the pending wake or write provenance.
    assert ok!(
             dispatch_cli(ctx, stranger.cli_token, %{
               verb: "wake",
               as: "g23-stranger-role",
               sessionKey: holder.session_key,
               params: %{"cancelWakeId" => wake_id}
             })
           ) == %{"canceled" => false}

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1", [wake_id])

    assert Wakes.get(ctx.db, wake_id).state == "pending"

    assert ok!(
             dispatch_cli(ctx, holder.cli_token, %{
               verb: "wake",
               as: "g23-holder-role",
               sessionKey: holder.session_key,
               params: %{"cancelWakeId" => wake_id}
             })
           ) == %{"canceled" => true}

    assert Wakes.get(ctx.db, wake_id).state == "canceled"
    assert assignment_state(ctx.db, holder_assignment) == "open"
    assert assignment_state(ctx.db, resolver_assignment) == "open"

    assert {:ok,
            [
              [
                "session",
                holder_session_key,
                "requester_withdrew",
                "verb_call",
                causal_source_id,
                "no_replacement",
                nil,
                nil,
                "no_linked_work",
                nil,
                nil,
                0
              ]
            ]} =
             DB.query(
               ctx.db,
               """
               SELECT requesterKind, requesterId, reasonKind, causalSourceKind, causalSourceId,
                      outcomeKind, primaryWorkKind, primaryWorkId, workImpactKind,
                      livenessTriggerKind, livenessTriggerId, actionNeeded
               FROM wake_cancellations WHERE wakeId=?1
               """,
               [wake_id]
             )

    assert holder_session_key == holder.session_key
    assert is_binary(causal_source_id) and causal_source_id != ""

    # Replay is a refusal, not a second cancellation or a second liveness action.
    assert ok!(
             dispatch_cli(ctx, holder.cli_token, %{
               verb: "wake",
               as: "g23-holder-role",
               sessionKey: holder.session_key,
               params: %{"cancelWakeId" => wake_id}
             })
           ) == %{"canceled" => false}

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1", [wake_id])

    assert {:ok, []} = DB.query(ctx.db, "SELECT seq FROM turns WHERE wakeId=?1", [wake_id])
  end

  test "authenticated session-po-set dispatch returns and inspects the exact association", ctx do
    target = create_session(ctx.db, "po-target", "carla")
    po = create_session(ctx.db, "po-reader", "carla")
    Roles.create!(ctx.db, "product-owner:wire", "carla", po.session_key)

    result =
      ok!(
        dispatch_cli(ctx, "tbc_wire_seam", %{
          verb: "session-po-set",
          asUser: "carla",
          params: %{
            sessionKey: target.session_key,
            poRole: "product-owner:wire",
            idempotencyKey: "wire-association"
          }
        })
      )

    assert result["changed"]
    assert result["association"]["sessionKey"] == target.session_key
    assert result["association"]["poRole"] == "product-owner:wire"

    inspected =
      ok!(
        dispatch_cli(ctx, "tbc_wire_seam", %{
          verb: "inspect",
          asUser: "carla"
        })
      )

    target_readback =
      Enum.find(inspected["sessions"], &(&1["sessionKey"] == target.session_key))

    assert target_readback["poAssociation"] == result["association"]
  end

  test "the assign wire word `reviews` normalizes to the edge it sets" do
    # The spec pins both spellings — wire `reviews`, atomized
    # `:reviews_assignment_id` (p3-observables-producers-v1 §Review-of relation) —
    # because the word the caller says names the REVIEWED assignment while the
    # column it sets names the link.
    assert Router.atomize_params_for_test("assign", %{
             "subject" => "review the fix",
             "reviews" => "asg_reviewed"
           }) == %{subject: "review the fix", reviews_assignment_id: "asg_reviewed"}
  end

  test "a session token supplies transport provenance independently of the asserted actor", ctx do
    session = create_session(ctx.db, "transport-provenance", "carla")

    opts =
      Keyword.update!(ctx.opts, :handlers, fn handlers ->
        Map.put(handlers, "facts-read", fn call ->
          %{transport_session_key: call.transport_session_key, principal: inspect(call.principal)}
        end)
      end)

    session_result =
      ok!(dispatch_cli(%{ctx | opts: opts}, session.cli_token, %{verb: "facts-read"}))

    assert session_result["transportSessionKey"] == session.session_key
    assert session_result["principal"] == inspect({:session, session.session_key})

    org_result =
      ok!(
        dispatch_cli(%{ctx | opts: opts}, "tbc_wire_seam", %{
          verb: "facts-read",
          asUser: "carla"
        })
      )

    assert org_result["transportSessionKey"] == nil
  end

  test "the sender operation requires the session transport before any external call", ctx do
    body = %{
      verb: "harklight-send",
      params: %{harklightSession: "new", senderId: "sender", title: "Question"}
    }

    org = dispatch_cli(ctx, "tbc_wire_seam", Map.put(body, :asUser, "carla"))
    assert JSON.decode!(org.resp_body)["error"]["code"] == "harklight_origin_unavailable"

    session = create_session(ctx.db, "send-origin", "carla")
    Org.set_host(ctx.db, session.session_key, Tightbeam.Placement.local_host_name())
    local = dispatch_cli(ctx, session.cli_token, %{body | params: %{}})
    assert JSON.decode!(local.resp_body)["error"]["code"] == "invalid_harklight_send"
  end

  test "Harklight wire keys reach prepare and uncertain sends settle by operation ID", ctx do
    handle = "069c53c7-765f-48d1-bda7-98b58ad94194"

    prepared = %{
      sender: "sender",
      session: handle,
      message: %{title: "Question", body: "Body", message_type: "request"},
      files: [%{name: "file", size: 4, sha256: String.duplicate("a", 64)}],
      supersedes: ["old"],
      supersedes_local: []
    }

    runner = fn
      ["journal-id"] ->
        harklight_frame(%{kind: "journal", journal_id: "wire-fixture-journal"})

      ["send", "--prepare", "--op-id", op | _] = args ->
        refute "--reply" in args
        refute "--vendor-session-id" in args

        for pair <- [
              ["--session", "new"],
              ["--sender-id", "sender"],
              ["--title", "Question"],
              ["--type", "request"],
              ["--kind", "blocker"],
              ["--importance", "high"],
              ["--stake", "the demo slips"],
              ["--by-when", "2026-11-01T17:00:00Z"],
              ["--body", "Body"],
              ["--choice", "Yes"],
              ["--file", "/tmp/file"],
              ["--supersedes", "old"]
            ] do
          assert pair in Enum.chunk_every(args, 2, 1, :discard)
        end

        send(self(), {:wire_prepared, op})
        harklight_frame(harklight_prepared(op, handle, prepared))

      ["send", "--execute", "--op-id", op] ->
        send(self(), {:wire_executed, op})
        harklight_frame(%{kind: "outcome_unknown", operation: "send", op_id: op}, 7)

      ["retry", "--op-id", op, "--journal-id", "wire-fixture-journal"] ->
        send(self(), {:wire_retried, op})
        harklight_frame(harklight_committed(op, handle, prepared, []))
    end

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.opts[:base_dir],
        harklight_send_runner: runner
      })

    opts = Keyword.put(ctx.opts, :handlers, handlers)
    session = create_session(ctx.db, "wire-harklight", "carla")
    Org.set_host(ctx.db, session.session_key, Tightbeam.Placement.local_host_name())

    response =
      dispatch_cli(%{ctx | opts: opts}, session.cli_token, %{
        verb: "harklight-send",
        params: %{
          harklightSession: "new",
          senderId: "sender",
          title: "Question",
          body: "Body",
          messageType: "request",
          messageKind: "blocker",
          importance: "high",
          stake: "the demo slips",
          byWhen: "2026-11-01T17:00:00Z",
          reply: true,
          vendorSessionId: "vendor",
          choices: ["Yes"],
          files: ["/tmp/file"],
          supersedes: ["old"]
        }
      })

    error = JSON.decode!(response.resp_body)["error"]
    assert_received {:wire_prepared, op}
    assert_received {:wire_executed, ^op}
    assert error["opId"] == op
    refute Map.has_key?(error, "messageId")
    assert error["handle"] == handle
    assert error["messageType"] == "request"
    assert error["messageTypeLabel"] == "Request"
    assert error["outcome"] == "outcome_unknown"
    assert error["wakeEffect"] == "none"
    assert error["reason"] =~ "harklight-settle --op-id #{op}"

    assert {:ok, [["vendor", "pending"]]} =
             DB.query(
               ctx.db,
               """
               SELECT json_extract(payload,'$.request.vendor_session_id'),state
               FROM harklight_send_operations WHERE opId=?1
               """,
               [op]
             )

    result =
      ok!(
        dispatch_cli(%{ctx | opts: opts}, session.cli_token, %{
          verb: "harklight-settle",
          params: %{opId: op}
        })
      )

    assert_received {:wire_retried, ^op}

    assert %{
             "opId" => ^op,
             "messageId" => "server-item",
             "outcome" => "committed",
             "wakeEffect" => "subscribed"
           } = result
  end

  test "a Progress due time crosses the wire to the Agent on send and update, and settles with them",
       ctx do
    handle = "069c53c7-765f-48d1-bda7-98b58ad94194"
    parent = self()

    prepared = %{
      sender: "sender",
      session: handle,
      message: %{
        title: "Index rebuild",
        message_type: "progress",
        progress: %{percent: 10, stage: "Build"}
      },
      files: [],
      supersedes: [],
      supersedes_local: []
    }

    progress_committed = fn op, revision ->
      harklight_frame(%{
        kind: "committed",
        operation: "progress",
        op_id: op,
        response: %{message: %{item_id: "server-item", revision: revision}}
      })
    end

    runner = fn
      ["capabilities", "--local"] ->
        harklight_frame(%{cli_features: %{progress_kind: true}})

      ["journal-id"] ->
        harklight_frame(%{kind: "journal", journal_id: "wire-fixture-journal"})

      ["send", "--prepare", "--op-id", op | args] ->
        send(parent, {:prepare_args, args})
        harklight_frame(harklight_prepared(op, handle, prepared))

      ["send", "--execute", "--op-id", op] ->
        harklight_frame(harklight_committed(op, handle, prepared, []))

      ["progress" | rest] = args ->
        op = List.last(rest)
        send(parent, {:progress_args, Enum.drop(args, -2)})

        if "--next-update-due" in args or "--progress-plan-json" in args,
          do: harklight_frame(%{kind: "outcome_unknown", operation: "progress", op_id: op}, 7),
          else: progress_committed.(op, 3)

      ["retry", "--op-id", op, "--journal-id", "wire-fixture-journal"] ->
        send(parent, {:progress_retried, op})
        progress_committed.(op, 2)
    end

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.opts[:base_dir],
        harklight_send_runner: runner
      })

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}
    session = create_session(ctx.db, "wire-harklight-progress-due", "carla")
    Org.set_host(ctx.db, session.session_key, Tightbeam.Placement.local_host_name())

    sent =
      ok!(
        dispatch_cli(ctx, session.cli_token, %{
          verb: "harklight-send",
          params: %{
            harklightSession: "new",
            senderId: "sender",
            title: "Index rebuild",
            messageType: "progress",
            progress: 10,
            progressStage: "Build",
            blocked: "Waiting for the index snapshot",
            nextUpdateDue: "2026-12-10T09:33:20Z"
          }
        })
      )

    assert sent["outcome"] == "committed"
    assert_received {:prepare_args, args}

    assert [
             "--blocked=Waiting for the index snapshot",
             "--next-update-due",
             "2026-12-10T09:33:20Z"
           ] =
             Enum.take(args, -3)

    assert {:ok, [["2026-12-10T09:33:20Z", "Waiting for the index snapshot"]]} =
             DB.query(
               ctx.db,
               "SELECT json_extract(payload,'$.request.next_update_due'), json_extract(payload,'$.request.blocked') FROM harklight_send_operations WHERE opId=?1",
               [sent["opId"]]
             )

    rejected =
      dispatch_cli(ctx, session.cli_token, %{
        verb: "harklight-progress",
        params: %{messageId: "server-item", percent: 40, stage: "Index", blocked: nil}
      })

    assert JSON.decode!(rejected.resp_body)["error"]["code"] == "invalid_harklight_progress"
    refute_received {:progress_args, _}

    # The update's outcome is uncertain: its saved request carries the due time
    # and settling retries that same operation.
    uncertain =
      JSON.decode!(
        dispatch_cli(ctx, session.cli_token, %{
          verb: "harklight-progress",
          params: %{
            messageId: "server-item",
            percent: 40,
            stage: "Index",
            blocked: "- Snapshot is still pending",
            nextUpdateDue: "6h"
          }
        }).resp_body
      )["error"]

    assert uncertain["outcome"] == "outcome_unknown"
    op = uncertain["opId"]

    assert_received {:progress_args, progress_args}

    assert progress_args == [
             "progress",
             "--session",
             handle,
             "--request",
             "server-item",
             "--percent",
             "40",
             "--stage",
             "Index",
             "--blocked=- Snapshot is still pending",
             "--next-update-due",
             "6h"
           ]

    assert %{request: saved} = HarklightLifecycle.lookup_change(ctx.db, "server-item")
    assert saved == progress_args ++ ["--op-id", op]

    settled =
      ok!(
        dispatch_cli(ctx, session.cli_token, %{
          verb: "harklight-settle",
          params: %{messageId: "server-item"}
        })
      )

    assert_received {:progress_retried, ^op}
    assert settled["outcome"] == "committed"

    # Omitted, nothing is passed and Harklight applies its default.
    updated =
      ok!(
        dispatch_cli(ctx, session.cli_token, %{
          verb: "harklight-progress",
          params: %{messageId: "server-item", percent: 60, stage: "Index"}
        })
      )

    assert updated["outcome"] == "committed"
    assert_received {:progress_args, omitted}
    refute "--next-update-due" in omitted

    rejected =
      dispatch_cli(ctx, session.cli_token, %{
        verb: "harklight-progress",
        params: %{messageId: "server-item", percent: 40, stage: "Index", progressPlanJson: nil}
      })

    assert JSON.decode!(rejected.resp_body)["error"]["code"] == "invalid_harklight_progress"
    refute_received {:progress_args, _}

    plan = ~s({"current_step":null})

    planned =
      JSON.decode!(
        dispatch_cli(ctx, session.cli_token, %{
          verb: "harklight-progress",
          params: %{messageId: "server-item", progressPlanJson: plan}
        }).resp_body
      )["error"]

    assert planned["outcome"] == "outcome_unknown"
    plan_op = planned["opId"]
    assert_received {:progress_args, plan_args}

    assert plan_args == [
             "progress",
             "--session",
             handle,
             "--request",
             "server-item",
             "--progress-plan-json",
             plan
           ]

    assert %{request: saved_plan} = HarklightLifecycle.lookup_change(ctx.db, "server-item")
    assert saved_plan == plan_args ++ ["--op-id", plan_op]

    settled_plan =
      ok!(
        dispatch_cli(ctx, session.cli_token, %{
          verb: "harklight-settle",
          params: %{messageId: "server-item"}
        })
      )

    assert_received {:progress_retried, ^plan_op}
    assert settled_plan["outcome"] == "committed"
  end

  test "committed Harklight sends expose mapped contradiction matches in the result", ctx do
    handle = "069c53c7-765f-48d1-bda7-98b58ad94194"

    warning =
      "these possibly contradictory messages are still active, please talk to its poster to reconcile them"

    contradictions = %{
      "status" => "complete",
      "unchecked" => 0,
      "warning" => warning,
      "messages" => [
        %{
          "sender_id" => "sender-a",
          "sender_name" => "Agent A",
          "message_id" => "open-a",
          "title" => "Open request"
        }
      ]
    }

    prepared = %{
      sender: "sender",
      session: handle,
      message: %{title: "Question", message_type: "request"},
      files: [],
      supersedes: [],
      supersedes_local: []
    }

    advisory = Map.put(contradictions, "advisory_type", "possible_contradictions")

    runner = fn
      ["journal-id"] ->
        harklight_frame(%{kind: "journal", journal_id: "wire-fixture-journal"})

      ["send", "--prepare", "--op-id", op | _] ->
        harklight_frame(harklight_prepared(op, handle, prepared))

      ["send", "--execute", "--op-id", op] ->
        harklight_frame(harklight_committed(op, handle, prepared, [advisory]))
    end

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.opts[:base_dir],
        harklight_send_runner: runner
      })

    opts = Keyword.put(ctx.opts, :handlers, handlers)

    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO users(userId,isAdmin,createdAt) VALUES('wire-test-owner',0,1)"
      )

    session = create_session(ctx.db, "wire-harklight-contradictions", "wire-test-owner")
    Org.set_host(ctx.db, session.session_key, Tightbeam.Placement.local_host_name())

    result =
      ok!(
        dispatch_cli(%{ctx | opts: opts}, session.cli_token, %{
          verb: "harklight-send",
          params: %{
            harklightSession: "new",
            senderId: "sender",
            title: "Question",
            messageType: "request",
            reply: true
          }
        })
      )

    assert result["outcome"] == "committed"
    assert result["messageId"] == "server-item"

    assert result["possibleContradictions"] == %{
             "status" => "complete",
             "unchecked" => 0,
             "warning" => warning,
             "messages" => [
               %{
                 "senderId" => "sender-a",
                 "senderName" => "Agent A",
                 "messageId" => "open-a",
                 "title" => "Open request"
               }
             ]
           }
  end

  test "follow crosses the CLI, router, and gateway and refuses an unknown message", ctx do
    session = create_session(ctx.db, "wire-harklight-follow", "test-agent")
    Org.set_host(ctx.db, session.session_key, Tightbeam.Placement.local_host_name())

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.opts[:base_dir]
      })

    response =
      dispatch_cli(
        %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)},
        session.cli_token,
        %{
          verb: "harklight-follow",
          params: %{messageId: "raw-message"}
        }
      )

    assert response.status != 200

    assert %{
             "command" => "follow",
             "outcome" => "refused",
             "wakeEffect" => "none",
             "reason" => reason
           } = JSON.decode!(response.resp_body)["error"]

    assert reason =~ "only messages and conversations sent through tightbeam harklight-send"
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM harklight_wake_follows")
  end

  test "focus subscribe crosses the router with the calling session as subscriber", ctx do
    previous = Application.fetch_env(:tightbeam, :harklight_focus_optin)
    Application.put_env(:tightbeam, :harklight_focus_optin, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :harklight_focus_optin, value)
        :error -> Application.delete_env(:tightbeam, :harklight_focus_optin)
      end
    end)

    :ok = Tightbeam.HarklightFocus.ensure_schema(ctx.db)
    session = create_session(ctx.db, "wire-harklight-focus", "carla")

    response =
      dispatch_cli(ctx, session.cli_token, %{verb: "harklight-focus-subscribe", params: %{}})

    assert response.status == 200

    assert %{"subscribed" => true, "expiresAt" => expires_at} =
             JSON.decode!(response.resp_body)["result"]

    assert {:ok, [["wire-harklight-focus", ^expires_at]]} =
             DB.query(ctx.db, "SELECT sessionKey,expiresAt FROM harklight_focus_subscriptions")

    refused =
      dispatch_cli(ctx, session.cli_token, %{
        verb: "harklight-focus-subscribe",
        params: %{minutes: 60}
      })

    assert refused.status == 400
  end

  test "assignment-stop-turn crosses dispatch and refuses a non-opener", ctx do
    holder = create_session(ctx.db, "stop-holder", "carla")

    ok!(
      dispatch_cli(ctx, "tbc_wire_seam", %{
        verb: "assign",
        asUser: "carla",
        sessionKey: holder.session_key,
        params: %{subject: "stop only by the opener"}
      })
    )

    assignment = assignment_id(ctx.db, "stop only by the opener")

    response =
      dispatch_cli(ctx, "tbc_wire_seam", %{
        verb: "cancel",
        asUser: "other",
        params: %{
          assignmentId: assignment,
          reason: "replacement is waiting"
        }
      })

    assert response.status == 403
    assert JSON.decode!(response.resp_body)["error"]["code"] == "not_authorized"
  end

  test "assign --reviews lands the review link on the row", ctx do
    producer = create_session(ctx.db, "producer", "carla")
    reviewer = create_session(ctx.db, "reviewer", "carla")

    ok!(
      dispatch_cli(ctx, "tbc_wire_seam", %{
        verb: "assign",
        asUser: "carla",
        sessionKey: producer.session_key,
        params: %{subject: "fix the seam"}
      })
    )

    produced = assignment_id(ctx.db, "fix the seam")

    ok!(
      dispatch_cli(ctx, "tbc_wire_seam", %{
        verb: "assign",
        asUser: "carla",
        sessionKey: reviewer.session_key,
        params: %{subject: "review the fix", reviews: produced}
      })
    )

    {:ok, [[link]]} =
      DB.query(
        ctx.db,
        "SELECT reviewsAssignmentId FROM assignments WHERE subject = ?1",
        ["review the fix"]
      )

    assert link == produced
  end

  test "assign --reviews on an unknown assignment is refused, not ignored", ctx do
    # The handler's existing UnknownReviewTarget check is unreachable while the
    # param is dropped, so a typo'd id used to open an ordinary unlinked
    # assignment. Reaching the refusal is itself proof the id arrives.
    reviewer = create_session(ctx.db, "reviewer", "carla")

    response =
      dispatch_cli(ctx, "tbc_wire_seam", %{
        verb: "assign",
        asUser: "carla",
        sessionKey: reviewer.session_key,
        params: %{subject: "review a ghost", reviews: "asg_never_existed"}
      })

    assert JSON.decode!(response.resp_body)["error"]["code"] == "unknown_review_target"
    assert assignment_id(ctx.db, "review a ghost") == nil
  end

  test "connection collisions settle the original operation and deliver only to its origin",
       ctx do
    handles = %{
      nil => "8bffb988-609c-4359-94d4-25da815ef9da",
      "hosted" => "b86ca416-9025-4c66-a071-0cc8adad9aa2",
      "default" => "cf7ec490-6dd5-46cf-90b9-1d7dd211d74e"
    }

    previous = Application.get_env(:tightbeam, :harklight_accounts, %{})
    Application.put_env(:tightbeam, :harklight_accounts, %{"hosted" => %{}, "default" => %{}})
    on_exit(fn -> Application.put_env(:tightbeam, :harklight_accounts, previous) end)
    parent = self()

    runner = fn args, account ->
      handle = Map.fetch!(handles, account)

      metadata = %{
        sender: "sender",
        session: handle,
        message: %{title: "Question", body: "", message_type: "fyi"},
        files: [],
        supersedes: [],
        supersedes_local: []
      }

      case args do
        ["journal-id"] ->
          harklight_frame(%{kind: "journal", journal_id: "wire-fixture-journal"})

        ["send", "--prepare", "--op-id", op | _] ->
          harklight_frame(harklight_prepared(op, handle, metadata))

        ["send", "--execute", "--op-id", op] ->
          send(parent, {:executed, account, op})
          harklight_frame(harklight_committed(op, handle, metadata, []))

        ["retry", "--op-id", op, "--journal-id", "wire-fixture-journal"] ->
          send(parent, {:retried, account, op})
          harklight_frame(harklight_committed(op, handle, metadata, []))

        [command | args] when command in ["progress", "revise", "retract"] ->
          assert "server-item" in args
          send(parent, {:changed, command, account})
          revision = Map.fetch!(%{"progress" => 2, "revise" => 3, "retract" => 4}, command)

          harklight_frame(%{
            kind: "committed",
            operation: command,
            op_id: List.last(args),
            response: %{message: %{item_id: "server-item", revision: revision}}
          })

        ["show", "--item-id", "server-item", "--op-id", op] ->
          send(parent, {:shown, account})
          harklight_frame(%{kind: "committed", operation: "show", op_id: op, response: %{}})
      end
    end

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.opts[:base_dir],
        harklight_send_runner: runner
      })

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}

    origins =
      for name <- ["connection-one", "connection-two"] do
        session = create_session(ctx.db, name, "carla")
        Org.set_host(ctx.db, session.session_key, Tightbeam.Placement.local_host_name())
        session
      end

    [local, hosted] = origins

    params = %{
      harklightSession: "new",
      senderId: "sender",
      title: "Question",
      body: "",
      messageType: "fyi"
    }

    first = ok!(dispatch_cli(ctx, local.cli_token, %{verb: "harklight-send", params: params}))
    assert first["outcome"] == "committed"
    assert_received {:executed, nil, local_op}

    # Reproduce the deployed constraint after a successful Server commit. The
    # gateway must keep the second operation pending with its original bytes.
    :ok =
      DB.execute(ctx.db, """
      DROP INDEX harklight_send_bound_request;
      DROP INDEX harklight_send_bound_account_request;
      CREATE UNIQUE INDEX harklight_send_bound_request ON harklight_send_operations(senderId,messageId);
      DELETE FROM harklight_connection_binding_migration;
      """)

    failed =
      dispatch_cli(ctx, hosted.cli_token, %{
        verb: "harklight-send",
        params: Map.put(params, :account, "hosted")
      })

    failed_body = JSON.decode!(failed.resp_body)
    pending = failed_body["result"] || failed_body["error"]
    assert pending["outcome"] == "outcome_unknown"
    op = pending["opId"]
    assert_received {:executed, "hosted", ^op}

    assert %{state: "pending", account: "hosted", handle: hosted_handle} =
             HarklightLifecycle.lookup(ctx.db, op)

    assert hosted_handle == handles["hosted"]
    original_payload = HarklightLifecycle.lookup(ctx.db, op).payload

    :ok = Tightbeam.HarklightBindingSchema.ensure_schema(ctx.db)
    :ok = Tightbeam.HarklightBindingSchema.ensure_schema(ctx.db)

    settled =
      ok!(dispatch_cli(ctx, hosted.cli_token, %{verb: "harklight-settle", params: %{opId: op}}))

    assert settled["outcome"] == "committed"
    assert settled["opId"] == op
    assert settled["handle"] == hosted_handle
    assert_received {:retried, "hosted", ^op}
    assert HarklightLifecycle.lookup(ctx.db, op).payload == original_payload
    assert HarklightLifecycle.lookup(ctx.db, local_op).account == nil

    assert {:ok, [[2]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM harklight_wake_requests WHERE messageId='server-item'"
             )

    again = dispatch_cli(ctx, hosted.cli_token, %{verb: "harklight-settle", params: %{opId: op}})
    assert JSON.decode!(again.resp_body)["error"]["code"] == "harklight_already_settled"
    refute_received {:executed, _, _}
    refute_received {:retried, _, _}

    conflict =
      dispatch_cli(ctx, local.cli_token, %{
        verb: "harklight-send",
        params: params |> Map.put(:harklightSession, handles[nil]) |> Map.put(:account, "hosted")
      })

    conflict_error = JSON.decode!(conflict.resp_body)["error"]
    assert conflict_error["code"] == "harklight_account_mismatch"
    assert conflict_error["outcome"] == "refused"
    assert conflict_error["reason"] =~ "implicit gateway connection"
    assert conflict_error["reason"] =~ "Drop --account"
    refute_received {:executed, _, _}

    named_default =
      ok!(
        dispatch_cli(ctx, local.cli_token, %{
          verb: "harklight-send",
          params: Map.put(params, :account, "default")
        })
      )

    assert named_default["outcome"] == "committed"
    assert_received {:executed, "default", _}

    bare =
      dispatch_cli(ctx, hosted.cli_token, %{
        verb: "harklight-show",
        params: %{messageId: "server-item"}
      })

    ambiguity = JSON.decode!(bare.resp_body)["error"]
    assert ambiguity["code"] == "harklight_item_ambiguous"
    assert "--account=" in ambiguity["connections"]
    assert "--account 'hosted'" in ambiguity["connections"]

    for {selector, account} <- [{"hosted", "hosted"}, {"", nil}, {"default", "default"}] do
      selected =
        ok!(
          dispatch_cli(ctx, hosted.cli_token, %{
            verb: "harklight-show",
            params: %{messageId: "server-item", account: selector}
          })
        )

      assert selected["outcome"] == "committed"
      assert_received {:shown, ^account}
    end

    Application.put_env(:tightbeam, :harklight_accounts, %{"hosted" => %{}})

    assert %{"outcome" => "committed"} =
             ok!(
               dispatch_cli(ctx, local.cli_token, %{
                 verb: "harklight-show",
                 params: %{messageId: "server-item", account: "default"}
               })
             )

    assert_received {:shown, nil}

    followers =
      for {selector, key} <- [{"default", "follow-local"}, {"hosted", "follow-hosted"}] do
        follower = create_session(ctx.db, key, "carla")
        Org.set_host(ctx.db, follower.session_key, Tightbeam.Placement.local_host_name())

        assert %{"outcome" => "committed", "wakeEffect" => "subscribed"} =
                 ok!(
                   dispatch_cli(ctx, follower.cli_token, %{
                     verb: "harklight-follow",
                     params: %{messageId: "server-item", account: selector}
                   })
                 )

        follower
      end

    [local_follower, hosted_follower] = followers

    for {session, handle, follower} <- [
          {local, handles[nil], local_follower},
          {hosted, hosted_handle, hosted_follower}
        ] do
      chat = %{
        "kind" => "entry",
        "rev" => 1,
        "data" => %{
          "item_id" => "server-item",
          "entry_id" => "same-entry",
          "request_revision" => 1,
          "kind" => "reply",
          "author" => "person",
          "text" => "Reply"
        }
      }

      assert :ok = Tightbeam.HarklightWakes.capture_feed(ctx.db, handle, 1, [chat], :live)

      assert {:ok, [[recipient]]} =
               DB.query(
                 ctx.db,
                 "SELECT w.sessionKey FROM harklight_wake_entries e JOIN wakes w ON w.wakeId=e.wakeId WHERE e.handle=?1",
                 [handle]
               )

      assert recipient == session.session_key

      assert {:ok, recipients} =
               DB.query(
                 ctx.db,
                 "SELECT d.sessionKey FROM harklight_wake_deliveries d JOIN harklight_wake_entries e ON e.handle=d.handle AND e.eventId=d.eventId WHERE e.handle=?1 AND e.entryKind='discussion' ORDER BY d.sessionKey",
                 [handle]
               )

      assert List.flatten(recipients) == Enum.sort([session.session_key, follower.session_key])
    end

    terminal = %{
      "kind" => "message",
      "rev" => 2,
      "data" => %{
        "item_id" => "server-item",
        "session" => hosted_handle,
        "revision" => 1,
        "sender" => "sender",
        "terminal" => %{"state" => "superseded", "at_ms" => 2}
      }
    }

    assert :ok =
             Tightbeam.HarklightWakes.capture_feed(ctx.db, hosted_handle, 2, [terminal], :live)

    assert {:ok, terminal_recipients} =
             DB.query(
               ctx.db,
               "SELECT d.sessionKey FROM harklight_wake_deliveries d JOIN harklight_wake_entries e ON e.handle=d.handle AND e.eventId=d.eventId WHERE e.handle=?1 AND e.entryKind='terminal' ORDER BY d.sessionKey",
               [hosted_handle]
             )

    assert List.flatten(terminal_recipients) ==
             Enum.sort([hosted.session_key, hosted_follower.session_key])

    assert {:ok, [[^hosted_handle]]} =
             DB.query(
               ctx.db,
               "SELECT handle FROM harklight_follow_message_ends WHERE messageId='server-item'"
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM harklight_subscription_ends WHERE handle=?1",
               [handles[nil]]
             )

    assert {:ok, [["open"]]} =
             DB.query(
               ctx.db,
               "SELECT state FROM harklight_wake_follows WHERE sessionKey=?1 AND handle=?2",
               [local_follower.session_key, handles[nil]]
             )

    assert :ok =
             Tightbeam.HarklightWakes.capture_feed(
               ctx.db,
               handles[nil],
               2,
               [put_in(terminal, ["data", "session"], handles[nil])],
               :live
             )

    assert {:ok, local_terminal_recipients} =
             DB.query(
               ctx.db,
               "SELECT d.sessionKey FROM harklight_wake_deliveries d JOIN harklight_wake_entries e ON e.handle=d.handle AND e.eventId=d.eventId WHERE e.handle=?1 AND e.entryKind='terminal' ORDER BY d.sessionKey",
               [handles[nil]]
             )

    assert List.flatten(local_terminal_recipients) ==
             Enum.sort([local.session_key, local_follower.session_key])

    for {verb, extra} <- [
          {"harklight-progress", %{percent: 42, stage: "Review"}},
          {"harklight-progress", %{progressPlanJson: ~s({"steps":null,"current_step":null})}},
          {"harklight-revise", %{baseRevision: 2, title: "Revised"}},
          {"harklight-retract", %{}}
        ] do
      result =
        ok!(
          dispatch_cli(ctx, hosted.cli_token, %{
            verb: verb,
            params: Map.merge(%{messageId: "server-item", account: "hosted"}, extra)
          })
        )

      assert result["outcome"] == "committed"
      assert_received {:changed, command, "hosted"}
      assert verb == "harklight-" <> command
    end

    assert {:ok, [[^hosted_handle]]} =
             DB.query(
               ctx.db,
               "SELECT handle FROM harklight_subscription_ends WHERE messageId='server-item'"
             )
  end

  test "a known handle keeps its account for matching and omitted selections before refusing a conflict",
       ctx do
    previous = Application.get_env(:tightbeam, :harklight_accounts, %{})
    Application.put_env(:tightbeam, :harklight_accounts, %{"hosted" => %{}, "other" => %{}})
    on_exit(fn -> Application.put_env(:tightbeam, :harklight_accounts, previous) end)
    handle = "2dfbdb62-3ce2-494a-933a-628750712743"

    metadata = %{
      sender: "sender",
      session: handle,
      message: %{title: "Question", body: "", message_type: "fyi"},
      files: [],
      supersedes: [],
      supersedes_local: []
    }

    parent = self()

    runner = fn
      ["journal-id"], _account ->
        harklight_frame(%{kind: "journal", journal_id: "wire-fixture-journal"})

      ["send", "--prepare", "--op-id", op | _], account ->
        send(parent, {:prepared, account})
        harklight_frame(harklight_prepared(op, handle, metadata))

      ["send", "--execute", "--op-id", op], account ->
        send(parent, {:sent, account})

        harklight_committed(op, handle, metadata, [])
        |> Map.put(:item_id, op)
        |> put_in([:response, :message, :item_id], op)
        |> harklight_frame()
    end

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.opts[:base_dir],
        harklight_send_runner: runner
      })

    ctx = %{ctx | opts: Keyword.put(ctx.opts, :handlers, handlers)}
    session = create_session(ctx.db, "known-handle-account", "carla")
    Org.set_host(ctx.db, session.session_key, Tightbeam.Placement.local_host_name())
    base = %{senderId: "sender", title: "Question", body: "", messageType: "fyi"}

    for selection <- [
          %{harklightSession: "new", account: "hosted"},
          %{harklightSession: handle},
          %{harklightSession: handle, account: "hosted"}
        ] do
      result =
        ok!(
          dispatch_cli(ctx, session.cli_token, %{
            verb: "harklight-send",
            params: Map.merge(base, selection)
          })
        )

      assert result["outcome"] == "committed"
      assert result["handle"] == handle
      assert_received {:prepared, "hosted"}
      assert_received {:sent, "hosted"}
    end

    refused =
      dispatch_cli(ctx, session.cli_token, %{
        verb: "harklight-send",
        params: Map.merge(base, %{harklightSession: handle, account: "other"})
      })

    error = JSON.decode!(refused.resp_body)["error"]
    assert error["outcome"] == "refused"
    assert error["code"] == "harklight_account_mismatch"
    assert error["reason"] =~ "hosted"
    assert error["reason"] =~ "Drop --account"
    refute_received {:prepared, _}
    refute_received {:sent, _}
    assert {:ok, [[3]]} = DB.query(ctx.db, "SELECT count(*) FROM harklight_send_operations")
  end

  test "binding upgrade rolls back atomically and preserves legacy and named-default rows", ctx do
    session = create_session(ctx.db, "binding-upgrade", "carla")
    host = Tightbeam.Placement.local_host_name()
    handles = for _ <- 1..3, do: Tightbeam.Id.uuid4()

    for {payload, handle, item} <-
          Enum.zip([
            [~s({}), ~s({"account":null}), ~s({"account":"default"})],
            handles,
            ["legacy", "null", "named"]
          ]) do
      assert {:ok, _} =
               DB.query(
                 ctx.db,
                 "INSERT INTO harklight_wake_handles(handle,sessionKey,host,state,createdAt,updatedAt) VALUES(?1,?2,?3,'active',1,1)",
                 [handle, session.session_key, host]
               )

      assert {:ok, _} =
               DB.query(
                 ctx.db,
                 "INSERT INTO harklight_send_operations(opId,sessionKey,host,payload,result,handle,senderId,messageId,state,createdAt,updatedAt) VALUES(?1,?2,?3,?4,'{}',?5,'sender',?6,'bound',1,1)",
                 [Tightbeam.Id.uuid4(), session.session_key, host, payload, handle, item]
               )

      assert {:ok, _} =
               DB.query(ctx.db, "INSERT INTO harklight_wake_requests VALUES('sender',?1,?2)", [
                 item,
                 handle
               ])

      assert {:ok, _} =
               DB.query(
                 ctx.db,
                 "INSERT INTO harklight_subscription_ends(senderId,messageId,handle,opId,state,acknowledgment) VALUES('sender',?1,?2,'operation','ended','not_needed')",
                 [item, handle]
               )
    end

    tables =
      ~w(harklight_send_operations harklight_wake_requests harklight_subscription_ends harklight_follow_message_ends)

    snapshot = fn ->
      for table <- tables, do: DB.query(ctx.db, "SELECT * FROM " <> table <> " ORDER BY 1,2,3")
    end

    before = snapshot.()

    :ok =
      DB.execute(ctx.db, """
      DROP INDEX harklight_send_bound_request;
      DROP INDEX harklight_send_bound_account_request;
      CREATE UNIQUE INDEX harklight_send_bound_request ON harklight_send_operations(senderId,messageId);
      DELETE FROM harklight_connection_binding_migration;
      CREATE TRIGGER refuse_binding_marker BEFORE INSERT ON harklight_connection_binding_migration BEGIN SELECT RAISE(ABORT,'injected migration failure'); END;
      """)

    assert {:error, _} = Tightbeam.HarklightBindingSchema.ensure_schema(ctx.db)
    assert snapshot.() == before
    assert {:ok, []} = DB.query(ctx.db, "SELECT * FROM harklight_connection_binding_migration")

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT name FROM sqlite_master WHERE name='harklight_send_bound_account_request'"
             )

    :ok = DB.execute(ctx.db, "DROP TRIGGER refuse_binding_marker")
    assert :ok = Tightbeam.HarklightBindingSchema.ensure_schema(ctx.db)
    assert :ok = Tightbeam.HarklightBindingSchema.ensure_schema(ctx.db)
    assert snapshot.() == before
    [handle | _] = handles

    insert = fn payload ->
      DB.query(
        ctx.db,
        "INSERT INTO harklight_send_operations(opId,sessionKey,host,payload,result,handle,senderId,messageId,state,createdAt,updatedAt) VALUES(?1,?2,?3,?4,'{}',?5,'sender','legacy','bound',1,1)",
        [Tightbeam.Id.uuid4(), session.session_key, host, payload, handle]
      )
    end

    assert {:error, _} = insert.(~s({"account":null}))
    assert {:error, _} = insert.(~s({}))
    assert {:ok, _} = insert.(~s({"account":"default"}))
    assert {:error, _} = insert.(~s({"account":"default"}))
    assert {:ok, _} = insert.(~s({"account":"hosted"}))
    previous = Application.fetch_env(:tightbeam, :harklight_item_id_capture)
    Application.put_env(:tightbeam, :harklight_item_id_capture, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :harklight_item_id_capture, value)
        :error -> Application.delete_env(:tightbeam, :harklight_item_id_capture)
      end
    end)

    :ok =
      DB.execute(ctx.db, """
      DROP TABLE IF EXISTS harklight_connection_item_ids_migration;
      DROP TABLE IF EXISTS harklight_item_ids;
      CREATE TABLE harklight_item_ids (
        handle TEXT NOT NULL REFERENCES harklight_wake_handles(handle), senderId TEXT NOT NULL,
        messageId TEXT NOT NULL, itemId TEXT NOT NULL UNIQUE, PRIMARY KEY(handle,senderId,messageId)
      );
      """)

    [first, second | _] = handles

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO harklight_item_ids VALUES(?1,'sender','legacy-one','same-server-id')",
               [first]
             )

    assert :ok = Tightbeam.HarklightItemIds.ensure_schema(ctx.db)

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "INSERT INTO harklight_item_ids VALUES(?1,'sender','legacy-two','same-server-id')",
               [second]
             )

    assert {:ok, {{:ok, ^first, "sender", "legacy-one"}, {:ok, ^second, "sender", "legacy-two"}}} =
             DB.transaction(ctx.db, fn txn ->
               {
                 Tightbeam.HarklightItemIds.migrated_in_txn(txn, "same-server-id", first),
                 Tightbeam.HarklightItemIds.migrated_in_txn(txn, "same-server-id", second)
               }
             end)
  end

  defp harklight_frame(frame, status \\ 0), do: {JSON.encode!(frame) <> "\n", status}

  defp harklight_prepared(op, handle, metadata) do
    %{
      kind: "prepared",
      operation: "send",
      op_id: op,
      request_id: op,
      session_handle: handle,
      prepared: metadata
    }
  end

  defp harklight_committed(op, handle, metadata, advisories) do
    %{
      kind: "committed",
      operation: "send",
      op_id: op,
      request_id: op,
      session_handle: handle,
      item_id: "server-item",
      prepared: metadata,
      response: %{
        rev: 12,
        message: %{
          item_id: "server-item",
          session: handle,
          sender: metadata.sender,
          revision: 1,
          message: metadata.message,
          advisories: advisories
        }
      }
    }
  end

  # A refusal here is the interesting failure, and the raw Plug.Conn dump buries
  # it, so the body rides on the assertion message.
  defp ok!(response) do
    assert response.status == 200, "dispatch refused: #{response.resp_body}"
    JSON.decode!(response.resp_body)["result"]
  end

  defp dispatch_cli(ctx, bearer, body) do
    conn(:post, "/agent/dispatch", JSON.encode!(Map.put_new(body, :params, %{})))
    |> put_req_header("authorization", "Bearer #{bearer}")
    |> put_req_header("x-tightbeam-cli-version", Tightbeam.CliCompatibility.required_version())
    |> Router.call(Router.init(ctx.opts))
  end

  defp create_session(db, key, owner) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable"),
      host: "lab1"
    })
  end

  defp assignment_id(db, subject) do
    case DB.query(db, "SELECT id FROM assignments WHERE subject = ?1", [subject]) do
      {:ok, [[id]]} -> id
      {:ok, []} -> nil
    end
  end

  defp assignment_state(db, assignment_id) do
    case DB.query(db, "SELECT state FROM assignments WHERE id=?1", [assignment_id]) do
      {:ok, [[state]]} -> state
      {:ok, []} -> nil
    end
  end
end
