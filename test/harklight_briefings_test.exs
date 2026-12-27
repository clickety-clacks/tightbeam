defmodule Tightbeam.HarklightBriefingsTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    DB,
    Devices,
    Escalation,
    Gateway,
    HarklightBriefings,
    HarklightFollows,
    HarklightSend,
    HarklightWakes,
    Id,
    Model,
    Org,
    Placement,
    Rules
  }

  @owner "briefing-test-owner"

  setup tags do
    db = :"harklight_briefings_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = ensure_all_schemas(db)
    Devices.add_user(db, @owner, true)

    main = create_session(db, Org.personal_session_key(@owner), "Main")
    compiler = create_session(db, "briefing-compiler", "Compiler", main.session_key)
    consumer = create_session(db, "briefing-consumer", "Consumer", main.session_key)
    if tags[:satellite_origin], do: Org.set_host(db, compiler.session_key, "satellite")

    base_dir =
      Path.join(System.tmp_dir!(), "harklight-briefings-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(base_dir, "identity/rules"))
    Rules.load!(Path.join(System.tmp_dir!(), "missing-harklight-briefings"), [])

    on_exit(fn ->
      File.rm_rf!(base_dir)
      Rules.load!(System.tmp_dir!() <> "/missing-harklight-briefings-reset", [])
    end)

    %{
      db: db,
      base_dir: base_dir,
      main: main,
      compiler: compiler,
      consumer: consumer,
      call: session_call(compiler.session_key)
    }
  end

  for topology <- [:same_compiler, :distinct_compilers] do
    test "exact selectors preserve later-schema bindings for #{topology}", ctx do
      assert_exact_bindings(ctx, unquote(topology))
    end
  end

  defp assert_exact_bindings(ctx, topology) do
    request = open_request(ctx, "Choose one route?")
    request_id = request.id

    # Schema boot ran the registered rebuild, so the ledger is keyed by
    # request and binding and the multi-binding marker is recorded.
    assert {:ok, [["requestId", 1], ["bindingKey", 2]]} =
             DB.query(
               ctx.db,
               """
               SELECT name,pk FROM pragma_table_info('harklight_decision_briefings')
               WHERE pk>0 ORDER BY pk
               """
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               """
               SELECT 1 FROM supervision_liveness_migrations
               WHERE migrationId='harklight-briefing-multi-binding/v1'
               """
             )

    receiver_b = ctx.compiler.session_key
    receiver_a = if topology == :same_compiler, do: receiver_b, else: ctx.consumer.session_key

    set_multi_binding_for_test(true)

    [binding_a, binding_b] =
      for {rule, session_key} <- [{"rule-a", receiver_a}, {"rule-b", receiver_b}] do
        load_briefing_rule(ctx, session_key, rule)
        {binding, wake_id} = deliver_filing_notice(ctx, request_id, rule, session_key)
        call = %{session_call(session_key) | params: %{filing_wake_id: wake_id}}

        assert {:ok, %{action: :start, op_id: operation}} =
                 HarklightBriefings.reserve_send(ctx.db, call, request_id)

        %{rule: rule, key: binding, wake: wake_id, call: call, operation: operation}
      end

    operation_a = binding_a.operation
    operation_b = binding_b.operation
    refute operation_a == operation_b

    assert {:ok, rows} =
             DB.query(
               ctx.db,
               "SELECT bindingKey,sendOpId FROM harklight_decision_briefings WHERE requestId=?1",
               [request_id]
             )

    assert MapSet.new(rows) ==
             MapSet.new([[binding_a.key, operation_a], [binding_b.key, operation_b]])

    Application.put_env(:tightbeam, :harklight_multi_binding, false)

    assert %{harklight_briefings: associations} = exact_briefings(ctx, request_id)

    assert MapSet.new(
             associations,
             &{&1.originating_session_key, &1.filing_wake_id, &1.send_op_id}
           ) ==
             MapSet.new([
               {receiver_a, binding_a.wake, operation_a},
               {receiver_b, binding_b.wake, operation_b}
             ])

    for %{rule: rule, key: binding, wake: wake_id, call: call, operation: operation} <-
          [binding_b, binding_a] do
      catchup_call = %{ctx.call | params: %{rule: rule, limit: 1}}

      for _attempt <- 1..2 do
        assert %{
                 ok: true,
                 requests: [
                   %{binding_key: ^binding, filing_wake_id: ^wake_id, send_op_id: ^operation}
                 ]
               } = HarklightBriefings.catchup(ctx.db, catchup_call, authorized: true)

        assert {:ok, %{action: :start, op_id: ^operation}} =
                 HarklightBriefings.reserve_send(ctx.db, call, request_id)
      end
    end

    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)

    if topology == :same_compiler do
      assert {:error, "harklight_briefing_association_unresolved", _} =
               HarklightBriefings.reserve_send(ctx.db, ctx.call, request_id)
    else
      assert {:ok, %{action: :start, op_id: ^operation_b}} =
               HarklightBriefings.reserve_send(ctx.db, ctx.call, request_id)
    end

    payload = JSON.encode!(%{"decision_request_id" => request_id})

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               assert :ok =
                        HarklightBriefings.validate_send_binding_in_txn(
                          txn,
                          operation_b,
                          receiver_b,
                          payload,
                          "handle-b",
                          "sender",
                          "item-b"
                        )

               HarklightBriefings.bind_send_in_txn(
                 txn,
                 operation_b,
                 receiver_b,
                 payload,
                 "handle-b",
                 "sender",
                 "item-b"
               )
             end)

    assert {:ok, rows} =
             DB.query(
               ctx.db,
               """
               SELECT sendOpId,state,messageId FROM harklight_decision_briefings
               WHERE requestId=?1
               """,
               [request_id]
             )

    assert MapSet.new(rows) ==
             MapSet.new([[operation_a, "reserved", nil], [operation_b, "bound", "item-b"]])

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               assert :ok =
                        HarklightBriefings.bind_send_in_txn(
                          txn,
                          operation_a,
                          receiver_a,
                          payload,
                          "handle-a",
                          "sender",
                          "item-a"
                        )

               for {handle, compiler} <- [{"handle-a", receiver_a}, {"handle-b", receiver_b}] do
                 DB.Txn.q(
                   txn,
                   """
                   INSERT INTO harklight_wake_handles
                     (handle,sessionKey,host,state,createdAt,updatedAt)
                   VALUES (?1,?2,'fixture','active',1,1)
                   """,
                   [handle, compiler]
                 )
               end

               assert HarklightBriefings.chat_prompt_context_in_txn(
                        txn,
                        "handle-a",
                        "sender",
                        "item-a"
                      ) =~
                        request_id

               assert HarklightBriefings.chat_prompt_context_in_txn(
                        txn,
                        "handle-b",
                        "sender",
                        "item-b"
                      ) =~
                        request_id

               assert HarklightBriefings.chat_prompt_context_in_txn(
                        txn,
                        "handle-a",
                        "sender",
                        "item-b"
                      ) ==
                        ""

               :ok
             end)
  end

  test "flag-off first reservation remains visible to legacy catchup before preparation", ctx do
    set_multi_binding_for_test(false)
    rule = "harklight-decision-request-briefing"
    session = ctx.consumer.session_key
    request = open_request(ctx, "Choose one route?")
    load_briefing_rule(ctx, session, rule)
    {_action, wake} = deliver_filing_notice(ctx, request.id, rule, session)

    assert {:ok, %{action: :start, op_id: operation}} =
             HarklightBriefings.reserve_send(ctx.db, session_call(session), request.id)

    assert {:ok, [["legacy", "reserved", ^operation]]} =
             DB.query(
               ctx.db,
               """
               SELECT bindingKey,state,sendOpId FROM harklight_decision_briefings
               WHERE requestId=?1
               """,
               [request.id]
             )

    assert %{
             ok: true,
             requests: [%{state: "reuse_staged", wake_id: ^wake, send_op_id: ^operation}]
           } =
             catchup(ctx, 0)

    assert %{ok: true, requests: [%{state: "reused", wake_id: ^wake, send_op_id: ^operation}]} =
             catchup(ctx, 1)
  end

  test "the migrated ledger admits a second binding only with the flag on", ctx do
    set_multi_binding_for_test(false)
    request = open_request(ctx, "Choose one route?")

    [first, second] =
      for {rule, session_key} <- [
            {"rule-a", ctx.consumer.session_key},
            {"rule-b", ctx.compiler.session_key}
          ] do
        load_briefing_rule(ctx, session_key, rule)
        {_action, wake} = deliver_filing_notice(ctx, request.id, rule, session_key)
        %{session_call(session_key) | params: %{filing_wake_id: wake}}
      end

    assert {:ok, %{action: :start, op_id: first_op}} =
             HarklightBriefings.reserve_send(ctx.db, first, request.id)

    assert {:error, "harklight_briefing_association_unresolved",
            "this release cannot admit a second binding for the request"} =
             HarklightBriefings.reserve_send(ctx.db, second, request.id)

    assert {:ok, [["legacy", ^first_op]]} =
             DB.query(
               ctx.db,
               "SELECT bindingKey,sendOpId FROM harklight_decision_briefings WHERE requestId=?1",
               [request.id]
             )

    Application.put_env(:tightbeam, :harklight_multi_binding, true)

    assert {:ok, %{action: :start, op_id: second_op}} =
             HarklightBriefings.reserve_send(ctx.db, second, request.id)

    refute second_op == first_op

    assert {:ok, [[_action_key, ^second_op], ["legacy", ^first_op]]} =
             DB.query(
               ctx.db,
               """
               SELECT bindingKey,sendOpId FROM harklight_decision_briefings
               WHERE requestId=?1 ORDER BY bindingKey='legacy'
               """,
               [request.id]
             )
  end

  defp set_multi_binding_for_test(enabled) do
    previous = Application.fetch_env(:tightbeam, :harklight_multi_binding)
    Application.put_env(:tightbeam, :harklight_multi_binding, enabled)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:tightbeam, :harklight_multi_binding, value)
        :error -> Application.delete_env(:tightbeam, :harklight_multi_binding)
      end
    end)
  end

  defp deliver_filing_notice(ctx, request_id, rule, session_key) do
    assert {:ok, binding} =
             DB.transaction(ctx.db, fn txn ->
               [[fact_id]] =
                 DB.Txn.q(txn, "SELECT id FROM condition_facts WHERE scope=?1", [request_id])

               wake =
                 Tightbeam.RowReactions.Notice.schedule_filing_rule_in_txn(
                   txn,
                   request_id,
                   rule,
                   %{row_id: fact_id, owner_user_id: @owner},
                   %{
                     session_key: session_key,
                     origin: "remedy:#{rule}",
                     prompt: "Investigate #{request_id}",
                     due_at: System.system_time(:millisecond),
                     summon: true,
                     filing_rule: %{
                       "source" => "identity",
                       "owner" => "substrate",
                       "name" => rule
                     }
                   }
                 )

               assert {:ok, _seq} =
                        Tightbeam.Ledger.enqueue_in_txn(txn, %{
                          session_key: session_key,
                          message_id: Id.uuid4(),
                          wake_id: wake.wake_id,
                          origin: "remedy:#{rule}",
                          prompt: wake.prompt
                        })

               actions =
                 Tightbeam.RowReactions.Store.actions(
                   txn,
                   @owner,
                   "decision-request-filed:" <> request_id
                 )

               action = Enum.find(actions, &(&1["result"]["scheduled_wake_id"] == wake.wake_id))
               {action["id"], wake.wake_id}
             end)

    binding
  end

  test "catchup stages every open request and admits only the requested number once", ctx do
    requests = Enum.map(1..3, fn n -> open_request(ctx, "Question #{n}?") end)
    load_briefing_rule(ctx, ctx.consumer.session_key)

    assert %{ok: true, listed: 3, admitted: 1, staged: 2, requests: first} =
             catchup(ctx, 1)

    assert MapSet.new(Enum.map(first, & &1.request_id)) == MapSet.new(Enum.map(requests, & &1.id))
    assert briefing_wake_count(ctx.db) == 1

    assert %{ok: true, listed: 3, admitted: 2, staged: 1, requests: second} =
             catchup(ctx, 1)

    assert Enum.count(second, &(&1.state == "admitted")) == 2
    assert briefing_wake_count(ctx.db) == 2

    assert %{ok: true, listed: 3, admitted: 3, staged: 0, requests: third} =
             catchup(ctx, 10)

    assert Enum.count(third, &(&1.state == "admitted")) == 3
    assert briefing_wake_count(ctx.db) == 3
    assert %{ok: true, listed: 3, admitted: 3} = catchup(ctx, 10)
    assert briefing_wake_count(ctx.db) == 3
  end

  test "a refused linked briefing send says the request itself already stands as a proper ask",
       ctx do
    load_briefing_rule(ctx, ctx.consumer.session_key)
    request = open_request(ctx, "Choose one route?")

    request_id = request.id

    assert %{
             outcome: "refused",
             code: "harklight_briefing_route_unavailable",
             reason: reason,
             decision_request_id: ^request_id
           } =
             HarklightSend.send_request(ctx.db, briefing_send_call(ctx.call, request_id),
               runner: fn _ -> flunk("reservation refusal must precede the Harklight send") end
             )

    assert reason =~ "The message was not sent."
    assert reason =~ "The decision request itself already stands as a proper ask"
    assert reason =~ "does not block it"

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT status FROM decision_requests WHERE id=?1", [request.id])
  end

  test "a missing linked request gets no assurance that the ask stands", ctx do
    request_id = "dr_" <> Id.uuid4()

    assert %{
             outcome: "refused",
             code: "decision_request_not_found",
             reason: "The message was not sent. decision request does not exist",
             decision_request_id: ^request_id
           } =
             HarklightSend.send_request(ctx.db, briefing_send_call(ctx.call, request_id),
               runner: fn _ -> flunk("a missing request must prevent the Harklight send") end
             )
  end

  for stage <- ["prepare", "execute"] do
    test "a linked send refused during #{stage} says the request still stands", ctx do
      load_briefing_rule(ctx, ctx.consumer.session_key)
      request = open_request(ctx, "Choose one route?")
      call = briefing_send_call(session_call(ctx.consumer.session_key), request.id)
      refusal = "Harklight refused during #{unquote(stage)}"
      refusal_flag = "--" <> unquote(stage)

      runner = fn
        ["journal-id"] ->
          {JSON.encode!(%{kind: "journal", journal_id: "briefing-journal"}), 0}

        ["send", ^refusal_flag, "--op-id", op_id | _] ->
          {JSON.encode!(%{kind: "refused", operation: "send", op_id: op_id, reason: refusal}), 2}

        ["send", "--prepare", "--op-id", op_id | _] ->
          prepared = %{
            kind: "prepared",
            operation: "send",
            op_id: op_id,
            request_id: op_id,
            session_handle: "a1424ed8-763c-4b13-9a0d-55a70cd65b17",
            prepared: %{
              sender: call.params.sender_id,
              session: "a1424ed8-763c-4b13-9a0d-55a70cd65b17",
              files: [],
              message: %{
                title: call.params.title,
                message_type: "request"
              }
            }
          }

          {JSON.encode!(prepared), 0}
      end

      assert %{outcome: "refused", code: "harklight_refused", reason: reason} =
               HarklightSend.send_request(ctx.db, call, runner: runner)

      assert reason =~ refusal
      assert reason =~ "The decision request itself already stands as a proper ask"
      assert reason =~ "does not block it"
    end
  end

  test "a linked send after a definite Harklight refusal sends with a fresh operation", ctx do
    load_briefing_rule(ctx, ctx.consumer.session_key)
    request = open_request(ctx, "Choose one route?")
    call = briefing_send_call(session_call(ctx.consumer.session_key), request.id)
    handle = "a1424ed8-763c-4b13-9a0d-55a70cd65b17"
    parent = self()

    prepared = fn op_id ->
      %{
        kind: "prepared",
        operation: "send",
        op_id: op_id,
        request_id: op_id,
        session_handle: handle,
        prepared: %{
          sender: call.params.sender_id,
          session: handle,
          files: [],
          message: %{title: call.params.title, message_type: "request"}
        }
      }
    end

    runner = fn refuse? ->
      fn
        ["journal-id"] ->
          {JSON.encode!(%{kind: "journal", journal_id: "briefing-journal"}), 0}

        ["send", "--prepare", "--op-id", op_id | _] ->
          send(parent, {:prepared, op_id})
          {JSON.encode!(prepared.(op_id)), 0}

        ["send", "--execute", "--op-id", op_id] when refuse? ->
          {JSON.encode!(%{
             kind: "refused",
             operation: "send",
             op_id: op_id,
             status: 403,
             error: "forbidden"
           }), 2}

        ["send", "--execute", "--op-id", op_id] ->
          {JSON.encode!(%{
             kind: "committed",
             operation: "send",
             op_id: op_id,
             request_id: op_id,
             item_id: "resent-item",
             prepared: prepared.(op_id).prepared,
             response: %{
               rev: 2,
               message: %{
                 item_id: "resent-item",
                 sender: call.params.sender_id,
                 session: handle,
                 revision: 1
               }
             }
           }), 0}
      end
    end

    assert %{outcome: "refused", op_id: refused_op} =
             HarklightSend.send_request(ctx.db, call, runner: runner.(true))

    assert_received {:prepared, ^refused_op}

    assert %{outcome: "committed", op_id: resent_op, message_id: "resent-item"} =
             HarklightSend.send_request(ctx.db, call, runner: runner.(false))

    assert resent_op != refused_op
    assert_received {:prepared, ^resent_op}

    assert {:ok, [["refused"]]} =
             DB.query(ctx.db, "SELECT outcome FROM harklight_command_results WHERE opId=?1", [
               refused_op
             ])

    assert {:ok, %{action: :existing, op_id: ^resent_op, message_id: "resent-item"}} =
             HarklightBriefings.reserve_send(ctx.db, call, request.id)
  end

  test "an open linked progress send returns the exact Agent prepare refusal", ctx do
    load_briefing_rule(ctx, ctx.consumer.session_key)
    request = open_request(ctx, "Choose one route?")
    call = briefing_send_call(session_call(ctx.consumer.session_key), request.id)
    call = %{call | params: Map.merge(call.params, %{progress: 42, progress_stage: "Review"})}
    reason = "Progress cannot be combined with --type request; use --type progress"

    runner = fn
      ["journal-id"] ->
        {JSON.encode!(%{kind: "journal", journal_id: "briefing-journal"}), 0}

      ["send", "--prepare", "--op-id", key | args] ->
        assert ["--type", "request"] in Enum.chunk_every(args, 2, 1, :discard)
        assert ["--progress", "42"] in Enum.chunk_every(args, 2, 1, :discard)

        {JSON.encode!(%{
           kind: "refused",
           operation: "send",
           op_id: key,
           error: "invalid_field",
           reason: reason
         }), 2}
    end

    assert %{outcome: "refused", code: "invalid_field", reason: ^reason} =
             HarklightSend.send_request(ctx.db, call, runner: runner)

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT status FROM decision_requests WHERE id=?1", [request.id])
  end

  @tag satellite_origin: true
  test "a filed request wake is reused and its compiler reserves one durable send identity",
       ctx do
    load_briefing_rule(ctx, ctx.consumer.session_key)
    request = open_request(ctx, "Choose one route?")

    assert briefing_wake_count(ctx.db) == 1

    assert %{ok: true, listed: 1, admitted: 1, requests: [%{request_id: id, state: "admitted"}]} =
             catchup(ctx, 1)

    assert id == request.id

    assert briefing_wake_count(ctx.db) == 1

    send_call = %{
      session_call(ctx.consumer.session_key)
      | params: %{
          harklight_session: "new",
          sender_id: "briefing-sender",
          title: "Decision briefing",
          message_type: "request",
          reply: true,
          decision_request_id: request.id
        }
    }

    assert {:ok, %{action: :start, op_id: first_op}} =
             HarklightBriefings.reserve_send(ctx.db, send_call, request.id)

    assert {:ok, %{action: :start, op_id: ^first_op}} =
             HarklightBriefings.reserve_send(ctx.db, send_call, request.id)

    assert {:ok, [["reserved", ^first_op, session_key]]} =
             DB.query(
               ctx.db,
               "SELECT state,sendOpId,sessionKey FROM harklight_decision_briefings WHERE requestId=?1",
               [request.id]
             )

    assert session_key == ctx.consumer.session_key

    assert {:error, "harklight_briefing_origin_mismatch", _} =
             HarklightBriefings.reserve_send(ctx.db, ctx.call, request.id)

    handle = "a1424ed8-763c-4b13-9a0d-55a70cd65b17"
    message_id = "decision-briefing-thread"
    display_name = ctx.consumer.display_name
    display_name_arg = "--display-name=#{display_name}"

    prepared = %{
      "sender" => "briefing-sender",
      "session" => handle,
      "message" => %{
        "title" => "Decision briefing",
        "display_name" => display_name,
        "message_type" => "request",
        "answer_ui" => %{
          "schema" => "attention-client.actions/1",
          "actions" => [%{"id" => "reply", "label" => "Reply", "kind" => "text"}]
        }
      },
      "files" => [],
      "supersedes_local" => []
    }

    runner = fn
      ["journal-id"] ->
        {JSON.encode!(%{kind: "journal", journal_id: "briefing-journal"}), 0}

      [
        "send",
        "--prepare",
        "--op-id",
        ^first_op,
        "--session",
        "new",
        "--sender-id",
        "briefing-sender",
        "--title",
        "Decision briefing",
        "--type",
        "request",
        ^display_name_arg,
        "--reply"
      ] ->
        {JSON.encode!(%{
           kind: "prepared",
           operation: "send",
           op_id: first_op,
           request_id: first_op,
           session_handle: handle,
           prepared: prepared
         }), 0}

      ["send", "--execute", "--op-id", ^first_op] ->
        {JSON.encode!(%{
           kind: "committed",
           operation: "send",
           op_id: first_op,
           request_id: first_op,
           item_id: message_id,
           prepared: prepared,
           response: %{
             rev: 2,
             message: %{
               item_id: message_id,
               sender: "briefing-sender",
               session: handle,
               revision: 1
             }
           }
         }), 0}
    end

    assert %{outcome: "committed", message_id: ^message_id, op_id: ^first_op} =
             HarklightSend.send_request(ctx.db, send_call, runner: runner)

    assert {:ok, %{action: :existing, op_id: ^first_op, message_id: ^message_id}} =
             HarklightBriefings.reserve_send(ctx.db, send_call, request.id)

    assert %{ok: true, reused: 1, requests: [%{state: "reused", session_key: session_key}]} =
             catchup(ctx, 10)

    assert session_key == ctx.consumer.session_key
    assert briefing_wake_count(ctx.db) == 1

    assert %{
             harklight_briefings: [
               %{
                 originating_session_key: ^session_key,
                 send_op_id: ^first_op,
                 send_outcome: "committed",
                 handle: ^handle,
                 sender_id: "briefing-sender",
                 message_id: ^message_id
               }
             ]
           } = exact_briefings(ctx, request.id)

    follow_call = %{
      session_call(ctx.main.session_key)
      | verb: "harklight-follow",
        params: %{handle: handle}
    }

    assert %{outcome: "committed"} =
             HarklightFollows.follow(ctx.db, follow_call, activate: false)

    chat_entry = %{
      "kind" => "entry",
      "rev" => 3,
      "data" => %{
        "entry_id" => "chat-1",
        "item_id" => message_id,
        "request_revision" => 1,
        "kind" => "reply",
        "author" => "person",
        "text" => "I choose accept."
      }
    }

    assert :ok = HarklightWakes.capture_feed(ctx.db, handle, 3, [chat_entry], :live)

    assert {:ok, [[prompt]]} =
             DB.query(
               ctx.db,
               """
               SELECT w.prompt FROM wakes w
               JOIN harklight_wake_deliveries d ON d.wakeId=w.wakeId
               WHERE d.sessionKey=?1
               """,
               [session_key]
             )

    assert prompt =~ request.id
    assert prompt =~ "same session and thread"
    assert prompt =~ "quote the exact choice"

    assert {:ok, [[prior_follower_wake, prior_follower_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT w.wakeId,w.prompt FROM harklight_wake_deliveries d JOIN wakes w ON w.wakeId=d.wakeId WHERE d.sessionKey=?1",
               [ctx.main.session_key]
             )

    assert prior_follower_prompt =~ request.id
    assert prior_follower_prompt =~ "same session and thread"
    assert %{state: "retired"} = Org.retire(ctx.db, session_key, "user:#{@owner}", 60_000)

    assert {:ok, [[new_follower_wake, handoff_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT w.wakeId,w.prompt FROM harklight_wake_deliveries d JOIN wakes w ON w.wakeId=d.wakeId WHERE d.sessionKey=?1",
               [ctx.main.session_key]
             )

    refute new_follower_wake == prior_follower_wake
    assert handoff_prompt =~ "has retired"
    assert handoff_prompt =~ request.id
    assert handoff_prompt =~ "same session and thread"

    assert {:ok, [[^prior_follower_prompt]]} =
             DB.query(ctx.db, "SELECT prompt FROM wakes WHERE wakeId=?1", [prior_follower_wake])
  end

  test "briefing recovery logs safe association and lookup causes without changing disposition",
       ctx do
    load_briefing_rule(ctx, ctx.consumer.session_key)
    request = open_request(ctx, "Choose one route?")
    call = briefing_send_call(session_call(ctx.consumer.session_key), request.id)

    assert {:ok, %{action: :start, op_id: op_id}} =
             HarklightBriefings.reserve_send(ctx.db, call, request.id)

    marker = "private-briefing-binding"
    payload = JSON.encode!(%{decision_request_id: request.id})

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO harklight_send_operations
                 (opId,sessionKey,host,payload,state,createdAt,updatedAt,handle,senderId,messageId,result)
               VALUES (?1,?2,?3,?4,'bound',1,1,?5,'sender','item','{}')
               """,
               [op_id, ctx.consumer.session_key, ctx.consumer.host, payload, marker]
             )

    for {state, stored_handle, cause} <- [
          {"excluded", nil, "harklight_briefing_association_missing"},
          {"reserved", marker, "harklight_briefing_association_mismatch"}
        ] do
      assert {:ok, []} =
               DB.query(
                 ctx.db,
                 """
                 UPDATE harklight_decision_briefings SET state=?2,handle=?3 WHERE requestId=?1
                 """,
                 [request.id, state, stored_handle]
               )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, "harklight_briefing_association_unresolved",
                  "bound send does not match its durable request association"} =
                   HarklightBriefings.reserve_send(ctx.db, call, request.id)
        end)

      assert log =~ "briefing bound send association failed (#{cause})"
      refute log =~ marker
    end

    assert :ok = DB.execute(ctx.db, "DROP TABLE harklight_wake_handles")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %{ok: true, requests: [%{state: "unresolved", disposition: disposition}]} =
                 catchup(ctx, 10)

        assert disposition ==
                 "existing Harklight operation has no recoverable handle, message subscription, or originating session"
      end)

    assert log =~ "briefing thread handle lookup failed (sqlite_missing_table)"
    refute log =~ marker
  end

  test "catchup excludes resolved requests and reports all remaining requests", ctx do
    open = open_request(ctx, "Still open?")
    resolved = open_request(ctx, "Already settled?")
    open_id = open.id
    resolved_id = resolved.id

    rule_call = %{
      verb: "operator-rule",
      origin: "user:#{@owner}",
      principal: {:user, @owner},
      params: %{request_id: resolved_id, decision: "accept", rationale: "Prior decision"}
    }

    assert %{status: "ruled", decision: "accept"} =
             Escalation.operator_rule(ctx.db, rule_call, authorized: true)

    load_briefing_rule(ctx, ctx.consumer.session_key)

    assert %{ok: true, listed: 2, admitted: 1, excluded: 1, requests: entries} = catchup(ctx, 5)

    assert %{state: "admitted", request_id: ^open_id} =
             Enum.find(entries, &(&1.request_id == open_id))

    assert %{state: "excluded", request_id: ^resolved_id} =
             Enum.find(entries, &(&1.request_id == resolved_id))

    assert briefing_wake_count(ctx.db) == 1
  end

  test "catchup marks rejected authorized decisions without staging them", ctx do
    open = open_request(ctx, "Readable open request?")
    rejected = open_request(ctx, "Rejected terminal request?")
    open_id = open.id
    rejected_id = rejected.id

    assert %{status: "ruled"} =
             Escalation.operator_rule(
               ctx.db,
               %{
                 verb: "operator-rule",
                 origin: "user:#{@owner}",
                 principal: {:user, @owner},
                 params: %{request_id: rejected_id, decision: "accept"}
               },
               authorized: true
             )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               """
               INSERT INTO lifecycle_events (ts, kind, subject, detail)
               VALUES (?1, 'decision_request_ruled', ?2, NULL)
               """,
               [System.system_time(:millisecond), rejected_id]
             )

    load_briefing_rule(ctx, ctx.consumer.session_key)

    assert %{
             ok: true,
             listed: 1,
             admitted: 0,
             partial: true,
             omissions: [%{request_id: ^rejected_id, fields: ["rulingLifecycleEvent"]}],
             requests: [%{request_id: ^open_id}]
           } = catchup(ctx, 0)

    assert briefing_wake_count(ctx.db) == 0
    assert %{ok: true, admitted: 1, requests: [%{request_id: ^open_id}]} = catchup(ctx, 1)
    assert briefing_wake_count(ctx.db) == 1
  end

  test "catchup refuses callers without the gateway admin authorization", ctx do
    assert %{ok: false, code: "not_owner"} =
             HarklightBriefings.catchup(ctx.db, ctx.call, authorized: false)

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM harklight_decision_briefings")
  end

  test "a same-ID briefing edit publishes one role notice and preserves filing", ctx do
    rule = "briefing-lifecycle"
    target = ctx.consumer.session_key
    source = ctx.compiler.session_key
    Tightbeam.Roles.create!(ctx.db, rule, @owner, target)
    load_briefing_rule(ctx, target)

    File.write!(Path.join(ctx.base_dir, "identity/rules/#{rule}.toml"), """
    [[rule]]
    name = "#{rule}"
    archetypes = ["*"]
    verb = "condition"
    edges = ["row-commit"]
    effect = "notice"
    text = "synchronize the briefing"
    deny_when = [
      { fact = "condition_fact.kind", op = "eq", value = "decision-request-lifecycle" },
      { fact = "condition_fact.matches", op = "eq", value = true },
      { fact = "decision_request.lifecycle_transition", op = "eq", value = "updated" }
    ]

    [rule.notice]
    target_role = "#{rule}"
    prompt = "Sync {decision_request_id} {decision_request_transition} {decision_request_status} {decision_request_resolver_principal} {decision_request_resolver_session}"
    """)

    handlers = Gateway.handlers(%{db: ctx.db, wake_tick_ms: 1_000})
    Rules.load!(ctx.base_dir, Map.keys(handlers))

    request = open_request(ctx, "Approve the draft?")
    id = request.id
    assert %{harklight_briefings: []} = exact_briefings(ctx, id)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Tightbeam.DB.Txn.q(txn, "UPDATE decision_requests SET question=?2 WHERE id=?1", [
                 id,
                 "Approve the revised draft?"
               ])

               updated =
                 Escalation.publish_decision_transition_in_txn(
                   txn,
                   request,
                   request,
                   Tightbeam.Firehose.Hub,
                   ctx.call
                 )

               assert updated.question == "Approve the revised draft?"

               assert ^updated =
                        Escalation.publish_decision_transition_in_txn(
                          txn,
                          updated,
                          updated,
                          Tightbeam.Firehose.Hub,
                          ctx.call
                        )

               Tightbeam.Wakes.row_commit_in_txn(txn, [])
               :ok
             end)

    assert {:ok, [["decision-request-filed", _], ["decision-request-lifecycle", encoded]]} =
             DB.query(
               ctx.db,
               "SELECT kind,payload FROM condition_facts WHERE scope=?1 ORDER BY id",
               [
                 id
               ]
             )

    principal = "session:" <> source

    assert %{
             "requestId" => ^id,
             "transition" => "updated",
             "previousStatus" => "open",
             "status" => "open",
             "resolverPrincipal" => ^principal,
             "resolverSessionKey" => ^source
           } = JSON.decode!(encoded)

    prompt = "Sync #{id} updated open #{principal} #{source}"

    assert {:ok, [[^target, ^rule, ^prompt]]} =
             DB.query(ctx.db, "SELECT sessionKey,targetRole,prompt FROM wakes WHERE origin=?1", [
               "remedy:" <> rule
             ])

    assert briefing_wake_count(ctx.db) == 1
  end

  defp exact_briefings(ctx, request_id) do
    handler = Gateway.handlers(%{db: ctx.db, wake_tick_ms: 1_000})["decision-request"]
    handler.(%{ctx.call | params: %{request_id: request_id, harklight_briefings: true}})
  end

  defp catchup(ctx, limit) do
    HarklightBriefings.catchup(ctx.db, Map.put(ctx.call, :params, %{limit: limit}),
      authorized: true
    )
  end

  defp briefing_send_call(call, request_id) do
    %{
      call
      | params: %{
          harklight_session: "new",
          sender_id: "briefing-sender",
          title: "Decision briefing",
          message_type: "request",
          reply: true,
          decision_request_id: request_id
        }
    }
  end

  defp open_request(ctx, question) do
    {:session, session_key} = ctx.call.principal

    Escalation.operator_ask(ctx.db, %{
      ctx.call
      | verb: "operator-ask",
        params:
          Tightbeam.TestSupport.OperatorAskFixture.link(ctx.db, session_key, %{
            question: question
          })
    })
  end

  defp load_briefing_rule(ctx, target, name \\ "harklight-decision-request-briefing") do
    rules_dir = Path.join(ctx.base_dir, "identity/rules")

    File.write!(
      Path.join(rules_dir, "#{name}.toml"),
      """
      [[rule]]
      name = "#{name}"
      archetypes = ["*"]
      verb = "condition"
      edges = ["row-commit"]
      effect = "notice"
      text = "route a filed decision request"
      deny_when = [
        { fact = "condition_fact.kind", op = "eq", value = "decision-request-filed" },
        { fact = "decision_request.addressed_principal", op = "eq", value = "user:#{@owner}" },
        { fact = "condition_fact.matches", op = "eq", value = true }
      ]

      [rule.notice]
      target_session = #{inspect(target)}
      prompt = "Investigate {decision_request_id}"
      """
    )

    handlers = Gateway.handlers(%{db: ctx.db, wake_tick_ms: 1_000})
    Rules.load!(ctx.base_dir, Map.keys(handlers))
  end

  defp briefing_wake_count(db) do
    assert {:ok, [[count]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM wakes WHERE origin='remedy:harklight-decision-request-briefing'"
             )

    count
  end

  defp session_call(session_key) do
    %{
      verb: "harklight-briefings-catchup",
      origin: "agent:#{session_key}",
      principal: {:session, session_key},
      session_key: session_key,
      transport_session_key: session_key,
      params: %{}
    }
  end

  defp create_session(db, session_key, display_name, parent \\ nil) do
    Org.create(db, %{
      session_key: session_key,
      display_name: display_name,
      kind: if(session_key == Org.personal_session_key(@owner), do: "main", else: "custom"),
      owner_user_id: @owner,
      origin: "user:#{@owner}",
      spawned_by: parent,
      archetype: "default",
      host: Placement.local_host_name(),
      harness: "codex",
      provider: "openai",
      model: Model.new("fable")
    })
  end
end
