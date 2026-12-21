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
        assert "--ask=" in args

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

    for ask <- [42, false, %{"summary" => "text"}, ["text"]] do
      invalid =
        dispatch_cli(%{ctx | opts: opts}, session.cli_token, %{
          verb: "harklight-send",
          params: %{harklightSession: "new", senderId: "sender", title: "Question", ask: ask}
        })

      assert JSON.decode!(invalid.resp_body)["error"]["code"] == "invalid_harklight_send"
    end

    refute_received {:wire_prepared, _}

    response =
      dispatch_cli(%{ctx | opts: opts}, session.cli_token, %{
        verb: "harklight-send",
        params: %{
          harklightSession: "new",
          senderId: "sender",
          title: "Question",
          body: "Body",
          ask: "",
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

  test "real CLI keeps mementos through prepare, execute, update and original-op settlement",
       ctx do
    previous_accounts = Application.get_env(:tightbeam, :harklight_accounts, %{})
    Application.put_env(:tightbeam, :harklight_accounts, %{"named" => %{}})
    on_exit(fn -> Application.put_env(:tightbeam, :harklight_accounts, previous_accounts) end)
    parent = self()
    values = [" topline:7 ", "Case", "Case", "", "snow ☃", "line\nbreak"]
    handle = "6fa5adf2-b315-4be3-807f-b9832b2ad220"
    journal = start_supervised!({Agent, fn -> %{} end})

    runner = fn args, account ->
      assert account == "named"
      send(parent, {:memento_argv, args})

      op =
        case Enum.find_index(args, &(&1 == "--op-id")) do
          nil -> nil
          index -> Enum.at(args, index + 1)
        end

      case args do
        ["journal-id"] ->
          harklight_frame(%{kind: "journal", journal_id: "memento-journal"})

        ["capabilities", "--local"] ->
          harklight_frame(%{cli_features: %{progress_kind: true}})

        ["send", "--prepare" | _] ->
          metadata = %{
            sender: "sender",
            session: handle,
            message: %{
              title: "Tracking",
              body: "",
              message_type: "progress",
              progress: %{percent: 10, stage: "Build"}
            },
            files: [],
            supersedes: [],
            supersedes_local: []
          }

          # Agent prepare preserves this field at prepared.message.mementos.
          metadata = put_in(metadata, [:message, :mementos], repeated_mementos(args))
          Agent.update(journal, &Map.put(&1, op, metadata))
          harklight_frame(harklight_prepared(op, handle, metadata))

        ["send", "--execute", "--op-id", ^op] ->
          harklight_frame(%{kind: "outcome_unknown", op_id: op}, 7)

        ["retry", "--op-id", ^op, "--journal-id", "memento-journal"] ->
          case Agent.get(journal, &Map.get(&1, op)) do
            {:change, action} ->
              harklight_frame(%{
                kind: "committed",
                operation: action,
                op_id: op,
                response: %{message: %{item_id: "server-item", revision: 2}}
              })

            metadata when is_map(metadata) ->
              harklight_frame(harklight_committed(op, handle, metadata, []))
          end

        ["progress" | _] ->
          Agent.update(journal, &Map.put(&1, op, {:change, "progress"}))
          harklight_frame(%{kind: "outcome_unknown", op_id: op}, 7)

        ["revise" | _] ->
          if "--title" in args do
            harklight_frame(%{
              kind: "committed",
              operation: "revise",
              op_id: op,
              response: %{message: %{item_id: "server-item", revision: 2}}
            })
          else
            Agent.update(journal, &Map.put(&1, op, {:change, "revise"}))
            harklight_frame(%{kind: "outcome_unknown", op_id: op}, 7)
          end
      end
    end

    handlers =
      Gateway.handlers(%{
        db: ctx.db,
        base_dir: ctx.opts[:base_dir],
        harklight_send_runner: runner
      })

    session = create_session(ctx.db, "memento-origin", "carla")
    Org.set_host(ctx.db, session.session_key, Tightbeam.Placement.local_host_name())
    opts = Router.init(Keyword.put(ctx.opts, :handlers, handlers))

    server =
      start_supervised!(
        {Bandit, plug: {Router, opts}, port: 0, ip: {127, 0, 0, 1}, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    base = ctx.opts[:base_dir]
    File.mkdir_p!(base)

    File.write!(
      Path.join(base, ".tightbeam-session"),
      JSON.encode!(%{
        url: "http://127.0.0.1:#{port}",
        token: session.cli_token,
        sessionKey: session.session_key
      })
    )

    run = fn args ->
      System.cmd(Path.expand("../cli/target/release/tightbeam", __DIR__), args,
        cd: base,
        stderr_to_stdout: true,
        env: [
          {"TIGHTBEAM_URL", nil},
          {"TIGHTBEAM_TOKEN", nil},
          {"TIGHTBEAM_SESSION_DISCOVERY_ROOT", base}
        ]
      )
    end

    for command <- ["harklight-send", "harklight-revise", "harklight-progress"] do
      assert {help, 0} = run.([command, "--help"])

      assert help =~
               "A memento is a string an agent attaches to a message so it can track the message back to any internal data structure of its own. Example: a Progress message tracking a topline carries the topline's ID as a memento, so the agent can later find that Progress message by searching for the topline ID. Harklight stores mementos exactly as given and never interprets them. Only agents see them; people never do."

      assert help =~ "--memento"
    end

    flags = Enum.flat_map(values, &["--memento", &1])

    {pending, status} =
      run.(
        [
          "harklight-send",
          "--session",
          "new",
          "--sender-id",
          "sender",
          "--title",
          "Tracking",
          "--body",
          "",
          "--progress",
          "10",
          "--progress-stage",
          "Build",
          "--account",
          "named"
        ] ++ flags
      )

    assert status != 0, pending
    assert pending =~ "outcome_unknown"
    assert_receive {:memento_argv, ["journal-id"]}
    assert_receive {:memento_argv, ["capabilities", "--local"]}
    assert_receive {:memento_argv, ["send", "--prepare" | _] = prepared}
    assert repeated_mementos(prepared) == values
    assert_receive {:memento_argv, ["send", "--execute", "--op-id", op]}
    original = HarklightLifecycle.lookup(ctx.db, op).payload
    assert JSON.decode!(original)["request"]["prepared"]["message"]["mementos"] == values
    assert {settled, 0} = run.(["harklight-settle", "--op-id", op])
    assert settled =~ "committed"
    assert HarklightLifecycle.lookup(ctx.db, op).payload == original
    assert_receive {:memento_argv, ["retry", "--op-id", ^op, "--journal-id", "memento-journal"]}

    for {extra, expected, clear} <- [
          {[], [], false},
          {flags, values, false},
          {["--clear-mementos"], [], true}
        ] do
      for command <- ["harklight-revise", "harklight-progress"] do
        required =
          if command == "harklight-revise",
            do: ["--base-revision", "1", "--title", "Revised"],
            else: ["--percent", "20", "--stage", "Build"]

        {output, code} =
          run.([command, "--message", "server-item", "--account", "named"] ++ required ++ extra)

        assert_receive {:memento_argv, ["journal-id"]}
        assert_receive {:memento_argv, argv}
        assert repeated_mementos(argv) == expected
        assert "--clear-mementos" in argv == clear

        if command == "harklight-progress" do
          assert code != 0, output
          operation = List.last(argv)

          assert {_, 0} =
                   run.(["harklight-settle", "--message", "server-item", "--account", "named"])

          assert_receive {:memento_argv,
                          ["retry", "--op-id", ^operation, "--journal-id", "memento-journal"]}
        else
          assert code == 0, output
        end
      end
    end

    # These forms carry only metadata: no current title/report is invented.
    for {extra, expected, clear} <- [
          {flags, values, false},
          {["--memento", ""], [""], false},
          {["--clear-mementos"], [], true}
        ],
        command <- ["harklight-revise", "harklight-progress"] do
      revision = if command == "harklight-revise", do: ["--base-revision", "2"], else: []

      {output, code} =
        run.([command, "--message", "server-item", "--account", "named"] ++ revision ++ extra)

      assert code != 0, output
      assert output =~ "outcome_unknown"
      assert_receive {:memento_argv, ["journal-id"]}
      assert_receive {:memento_argv, argv}
      assert repeated_mementos(argv) == expected
      assert "--clear-mementos" in argv == clear

      for flag <- [
            "--title",
            "--body",
            "--choice",
            "--clear-choices",
            "--percent",
            "--stage",
            "--note",
            "--blocked",
            "--next-update-due"
          ] do
        refute flag in argv
      end

      if command == "harklight-revise",
        do: assert(Enum.chunk_every(argv, 2, 1) |> Enum.member?(["--base-revision", "2"]))

      operation = List.last(argv)
      assert {_, 0} = run.(["harklight-settle", "--message", "server-item", "--account", "named"])

      assert_receive {:memento_argv,
                      ["retry", "--op-id", ^operation, "--journal-id", "memento-journal"]}
    end

    # No metadata, a partial visible edit, and explicit blank titles keep the
    # ordinary required-input rules, before any Agent invocation.
    for {command, extra, diagnostic} <- [
          {"harklight-revise", ["--base-revision", "2"], "--title is required"},
          {"harklight-revise", ["--base-revision", "2", "--body", "visible", "--memento", "x"],
           "--title is required"},
          {"harklight-revise", ["--base-revision", "2", "--title", "", "--clear-mementos"],
           "--title is required"},
          {"harklight-revise", ["--memento", "x"], "--base-revision is required"},
          {"harklight-progress", [], "--percent must be"},
          {"harklight-progress", ["--note", "visible", "--memento", "x"], "--percent must be"},
          {"harklight-progress", ["--percent", "20", "--clear-mementos"], "--stage requires"},
          {"harklight-progress", ["--memento"], "--memento requires a value"}
        ] do
      {output, code} = run.([command, "--message", "server-item", "--account", "named"] ++ extra)
      assert code != 0
      assert output =~ diagnostic
      refute_receive {:memento_argv, _}
    end

    {missing, code} =
      run.([
        "harklight-send",
        "--session",
        "new",
        "--sender-id",
        "sender",
        "--title",
        "Missing value",
        "--type",
        "fyi",
        "--memento"
      ])

    assert code != 0
    assert missing =~ "--memento requires a value"
    refute_receive {:memento_argv, _}
  end

  defp repeated_mementos(args) do
    args
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.flat_map(fn
      ["--memento", value] -> [value]
      _ -> []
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
