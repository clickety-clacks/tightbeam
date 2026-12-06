defmodule Tightbeam.HarklightFollowupDiagnosticsTest do
  use Tightbeam.TestCase, async: false

  import ExUnit.CaptureLog

  alias Tightbeam.{
    DB,
    HarklightAgentActions,
    HarklightBounces,
    HarklightFailures,
    HarklightItemIds,
    HarklightReceipts,
    HarklightSend
  }

  defmodule FailingDB do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state)
    def init(state), do: {:ok, state}

    def handle_call({:query, sql, _} = request, _from, {db, responses} = state) do
      reply =
        case Enum.find(responses, fn {match, _} ->
               is_binary(match) and String.contains?(sql, match)
             end) do
          {_, response} -> response
          nil -> GenServer.call(db, request, :infinity)
        end

      {:reply, reply, state}
    end

    def handle_call({:transaction, _} = request, _from, {db, responses} = state) do
      reply =
        case List.keyfind(responses, :transaction, 0) do
          {:transaction, response} -> response
          nil -> GenServer.call(db, request, :infinity)
        end

      {:reply, reply, state}
    end

    def handle_call(request, _from, {db, _} = state),
      do: {:reply, GenServer.call(db, request, :infinity), state}
  end

  test "Harklight database diagnostics preserve conservative fallbacks and omit binds" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    marker = "private-harklight-handle"

    log =
      capture_log(fn ->
        assert {:error, "harklight_item_id_unavailable"} =
                 HarklightItemIds.resolve(db, %{
                   handle: marker,
                   sender_id: "sender",
                   message_id: "item"
                 })

        assert {:ok, true} = HarklightBounces.ack_owed(db)

        assert {:error, "harklight_recovery_guard_unavailable"} =
                 HarklightFailures.guarded_attempt(db, marker, :automatic, fn ->
                   flunk("Agent ran without an operation guard")
                 end)

        assert {:error, "Tightbeam could not read the saved Harklight operation."} =
                 HarklightReceipts.settle_paused(db, "session", marker, [])
      end)

    for step <- [
          "item ID lookup",
          "bounce pending acknowledgment lookup",
          "operation guard acquisition",
          "receipt saved operation lookup"
        ] do
      assert log =~ "Harklight #{step} failed (sqlite_missing_table)"
    end

    refute log =~ marker
  end

  test "native read retains its origin refusal and keeps the handle out of the diagnostic" do
    {db, session} = local_origin()
    marker = "private-native-action-handle"
    assert :ok = DB.execute(db, "DROP TABLE harklight_wake_handles")

    call = %{
      session_key: session.session_key,
      principal: {:session, session.session_key},
      transport_session_key: session.session_key,
      params: %{handle: marker}
    }

    log =
      capture_log(fn ->
        assert %{
                 outcome: "refused",
                 code: "harklight_origin_unavailable",
                 reason: "This session has no active Harklight origin on this host."
               } = HarklightAgentActions.read(db, call)
      end)

    assert log =~ "Harklight action origin lookup failed (sqlite_missing_table)"
    refute log =~ marker
  end

  test "item page failures keep the exception class without the exception message" do
    marker = "private Harklight page contents"

    log =
      capture_log(fn ->
        assert {:error, "harklight_messages_unavailable"} =
                 HarklightItemIds.read_sent(fn ["messages"] -> raise marker end, [], &Kernel.++/2)
      end)

    assert log =~ "Harklight item ID page read failed (RuntimeError)"
    refute log =~ marker
  end

  test "receipt invocations preserve pending on exceptions and exits without exposing terms" do
    marker = "private Harklight invocation contents"

    for {runner, class} <- [
          {fn _ -> raise marker end, "RuntimeError"},
          {fn _ -> :erlang.error({:enoent, marker}) end, "ErlangError, enoent"},
          {fn _ -> :erlang.error(:eacces, [marker]) end, "ErlangError, eacces"},
          {fn _ -> exit({:timeout, {GenServer, :call, [marker]}}) end, "exit, timeout"},
          {fn _ -> exit({:noproc, marker}) end, "exit, noproc"},
          {fn _ -> exit({:runner_exit, marker}) end, "exit, tuple error"}
        ] do
      log =
        capture_log(fn ->
          assert {:error, :pending} =
                   HarklightReceipts.recover_operation(
                     runner,
                     ["receipt", "--item-id", marker],
                     "operation",
                     "journal",
                     ["receipt"]
                   )
        end)

      assert log =~ "Harklight receipt Agent invocation failed (#{class})"
      refute log =~ marker
    end
  end

  test "Progress keeps the FYI fallback and logs only actual capability probe failures" do
    {db, session} = local_origin()
    marker = "private-probe-content"

    call = %{
      session_key: session.session_key,
      principal: {:session, session.session_key},
      transport_session_key: session.session_key,
      params: %{
        harklight_session: "new",
        title: "Progress update",
        sender_id: "sender",
        progress: 42,
        progress_stage: "Review"
      }
    }

    for {probe, expected} <- [
          {fn -> {"unknown option --local", 2} end, nil},
          {fn -> {"{}", 0} end, nil},
          {fn -> {JSON.encode!(%{cli_features: %{unrelated: true}}), 0} end, nil},
          {fn -> {JSON.encode!(%{cli_features: %{progress_kind: false}}), 0} end, nil},
          {fn -> {JSON.encode!(%{cli_features: %{progress_kind: marker}}), 0} end,
           "Agent capabilities probe failed (unexpected response shape)"},
          {fn -> {JSON.encode!(%{cli_features: marker}), 0} end,
           "Agent capabilities probe failed (unexpected response shape)"},
          {fn -> {marker, 9} end, "Agent capabilities probe failed (exit status 9)"},
          {fn -> {marker, 0} end, "Agent capabilities decoding failed"},
          {fn -> raise marker end, "Agent capabilities probe failed (RuntimeError)"}
        ] do
      runner = fn
        ["journal-id"] ->
          {JSON.encode!(%{kind: "journal", journal_id: "probe-journal"}), 0}

        ["capabilities", "--local"] ->
          probe.()

        ["send", "--prepare", "--op-id", _key | args] ->
          assert ["--type", "fyi"] in Enum.chunk_every(args, 2, 1, :discard)
          {"Agent refused the prepared send", 2}
      end

      log =
        capture_log(fn ->
          assert %{
                   outcome: "refused",
                   code: "harklight_refused",
                   reason: "The message was not sent. Agent refused the prepared send"
                 } =
                   HarklightSend.send_request(db, call, runner: runner)
        end)

      if expected, do: assert(log =~ expected), else: refute(log =~ "Agent capabilities")
      refute log =~ marker
    end
  end

  test "native reply retains the caller result when its lookup or persistence fails" do
    {db, session} = local_origin()
    marker = "private-native-reply"
    error = missing_table(marker)
    handle = "conversation-handle"
    item = "request"
    event = "event"

    call = %{
      session_key: session.session_key,
      principal: {:session, session.session_key},
      transport_session_key: session.session_key,
      params: %{handle: handle, request_id: item, in_reply_to: event, body: marker}
    }

    line = JSON.encode!(%{kind: "entry", item_id: item, data: %{entry_id: event}})
    origin = {"SELECT 1 FROM harklight_wake_handles h WHERE h.handle", {:ok, [[1]]}}
    delivered = {"SELECT d.wakeId,MIN(l.turnSeq)", {:ok, [["wake", 1, item, line]]}}

    for {query, lookup, expected_code} <- [
          {elem(delivered, 0), "action delivered entry lookup", "harklight_event_unavailable"},
          {"SELECT sessionKey,host,payload FROM harklight_send_operations",
           "action saved journal lookup", "harklight_action_unavailable"},
          {"SELECT effects FROM harklight_command_results", "action cached result lookup",
           "harklight_action_unavailable"}
        ] do
      proxy = start_proxy(db, [{query, error}, origin, delivered])

      assert_safe_log(lookup, marker, fn ->
        assert %{outcome: "failed", code: ^expected_code} =
                 HarklightAgentActions.reply(proxy, call,
                   runner: fn ["journal-id"] ->
                     frame(%{kind: "journal", journal_id: "journal"})
                   end
                 )
      end)
    end

    op = "e8149cb5-da37-48f9-bacf-e2a8c9a1db30"
    journal_call = put_in(call.params[:op_id], op)

    saved = %{
      "operation_kind" => "action",
      "handle" => handle,
      "event_id" => event,
      "args" => [
        "reply",
        "--item-id",
        item,
        "--in-reply-to",
        event,
        "--body",
        marker,
        "--op-id",
        op
      ]
    }

    shape = "action saved journal decoding failed (unexpected payload shape)"

    for {payload, diagnostic} <- [
          {marker, "action saved journal decoding failed (json_invalid_byte)"},
          {JSON.encode!(marker), shape},
          {JSON.encode!(saved), shape},
          {JSON.encode!(Map.put(saved, "journal_id", [marker])), shape},
          {JSON.encode!(Map.merge(saved, %{"journal_id" => "valid", "handle" => "other"})), nil}
        ] do
      proxy =
        start_proxy(db, [
          {"SELECT sessionKey,host,payload FROM harklight_send_operations",
           {:ok, [[session.session_key, session.host, payload]]}},
          origin,
          delivered
        ])

      log =
        capture_log(fn ->
          assert %{outcome: "refused", code: "harklight_send_mismatch"} =
                   HarklightAgentActions.reply(proxy, journal_call,
                     runner: fn _ -> flunk("invalid journal reached the Agent") end
                   )
        end)

      if diagnostic,
        do: assert(log =~ diagnostic),
        else: refute(log =~ "action saved journal decoding")

      refute log =~ marker
    end

    proxy = start_proxy(db, [origin, delivered])

    runner = fn
      ["journal-id"] ->
        frame(%{kind: "journal", journal_id: "journal"})

      ["retry", "--op-id", op, "--journal-id", "journal"] ->
        frame(%{kind: "operation_absent", op_id: op, journal_id: "journal"}, 1)

      ["reply", "--item-id", ^item, "--in-reply-to", ^event, "--body", ^marker, "--op-id", op] ->
        :ok = DB.execute(db, "DROP TABLE harklight_command_results")

        frame(%{
          kind: "committed",
          operation: "reply",
          op_id: op,
          response: %{
            entry: %{
              kind: "reply",
              author: "origin",
              item_id: item,
              in_reply_to: event,
              text: marker
            }
          }
        })
    end

    assert_safe_log("action result persistence", marker, fn ->
      assert %{
               outcome: "outcome_unknown",
               code: "harklight_action_unavailable",
               reason:
                 "Tightbeam could not save the Agent outcome. Retry the unchanged action with the same operation ID."
             } =
               HarklightAgentActions.reply(proxy, call, runner: runner)
    end)
  end

  test "item ID migration failures retain the unavailable result" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    marker = "private-item-migration-handle"
    existing = Application.fetch_env(:tightbeam, :harklight_item_id_capture)
    Application.put_env(:tightbeam, :harklight_item_id_capture, true)

    on_exit(fn ->
      case existing do
        {:ok, value} -> Application.put_env(:tightbeam, :harklight_item_id_capture, value)
        :error -> Application.delete_env(:tightbeam, :harklight_item_id_capture)
      end
    end)

    assert_safe_log("item ID migration lookup", marker, fn ->
      assert {:error, "harklight_item_id_unavailable"} =
               HarklightItemIds.ensure_handle(db, marker)
    end)

    assert_safe_log("item ID pending count", marker, fn ->
      assert {:error, "harklight_item_id_unavailable"} = HarklightItemIds.capture_status(db)
    end)
  end

  test "guard cleanup and pause persistence failures retain the operation disposition" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = HarklightFailures.ensure_schema(db)
    marker = "private-operation-database-cause"
    error = missing_table(marker)

    proxy =
      start_proxy(db, [
        {"DELETE FROM harklight_operation_guards", error},
        {"INSERT INTO harklight_operation_pauses", error}
      ])

    assert_safe_log("operation guard removal", marker, fn ->
      assert {:ok, :committed} =
               HarklightFailures.guarded_attempt(proxy, "operation", :automatic, fn ->
                 :committed
               end)
    end)

    assert_safe_log("recovery pause persistence", marker, fn ->
      assert {:pause_unrecorded, reason} =
               HarklightFailures.hold_operation(proxy, "send", "operation", "request")

      assert reason =~ "The attempt guard requires explicit settlement."
      refute reason =~ marker
    end)

    assert {:error, "harklight_recovery_held"} =
             HarklightFailures.guarded_attempt(proxy, "operation", :automatic, fn ->
               flunk("failed pause write must retain the guard")
             end)
  end

  test "bounce lookup and completion failures keep an acknowledgment outstanding" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    marker = "private-bounce-item"

    proxy =
      start_proxy(db, [
        {"SELECT advisoryId,itemId,ackOpId,ackJournalId",
         {:ok, [["advisory", marker, "op", "journal", "handle"]]}},
        {"SELECT json_extract(payload,'$.account')", {:ok, []}},
        {"UPDATE harklight_bounces SET ackCompletedAt", missing_table(marker)}
      ])

    log =
      capture_log(fn ->
        assert {:ok, true} =
                 HarklightBounces.ack_owed(proxy,
                   runner: fn
                     ["retry" | _] -> frame(%{kind: "outcome_unknown", op_id: "op"}, 7)
                     ["message-get", "--item-id", ^marker] -> :erlang.error({:eacces, marker})
                   end
                 )
      end)

    assert log =~ "bounce message lookup failed (ErlangError, eacces)"
    refute log =~ marker

    assert_safe_log("bounce acknowledgment completion", marker, fn ->
      assert {:ok, true} =
               HarklightBounces.ack_owed(proxy,
                 runner: fn ["retry" | _] ->
                   frame(%{
                     kind: "committed",
                     operation: "advisory-ack",
                     op_id: "op",
                     response: %{advisory_id: "advisory", delivered: true}
                   })
                 end
               )
    end)
  end

  test "receipt discovery and pending lookup retain their retry dispositions" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    marker = "private-receipt-database-cause"
    error = missing_table(marker)
    # Startup discovery reads the turn range first, then scans it in batches.
    one_turn = {"SELECT MIN(seq),MAX(seq) FROM turns", {:ok, [[1, 1]]}}
    discovery_db = start_proxy(db, [one_turn, {:transaction, error}])

    pending_db =
      start_proxy(db, [
        one_turn,
        {:transaction, {:ok, :ok}},
        {"SELECT argv,opId,journalId FROM harklight_handoff_receipts", error}
      ])

    assert_safe_log("receipt discovery", marker, fn ->
      assert {:deferred, true} = HarklightReceipts.drain(discovery_db, :all)
    end)

    assert_safe_log("receipt pending lookup", marker, fn ->
      assert {:ok, true} = HarklightReceipts.drain(pending_db, :all)
    end)
  end

  test "bounce worker rescue logs the safe class and preserves acknowledgment retry" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    marker = "private-bounce-worker-row"

    proxy =
      start_proxy(db, [
        {"SELECT advisoryId,itemId,ackOpId,ackJournalId", {:ok, [marker]}}
      ])

    log =
      capture_log(fn ->
        assert {:ok, state} =
                 HarklightBounces.init(
                   db: proxy,
                   ack_delays: [60_000],
                   runner: fn _ -> flunk("unexpected Agent call") end
                 )

        assert_received :ack_tick
        assert_received :read_tick

        assert {:noreply, %{ack: %{ref: ref}} = started} =
                 HarklightBounces.handle_info(:ack_tick, state)

        assert_receive {^ref, {:ack, {:ok, true}}} = reply, 5_000

        assert {:noreply, %{ack: nil, ack_attempts: 1, ack_timer: timer}} =
                 HarklightBounces.handle_info(reply, started)

        assert is_integer(Process.cancel_timer(timer))
      end)

    assert log =~ "Harklight bounce worker failed (acknowledgment, FunctionClauseError)"
    refute log =~ marker
  end

  test "bounce journal persistence failure keeps the acknowledgment pending" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    marker = "private-bounce-journal"

    proxy =
      start_proxy(db, [
        {"SELECT advisoryId,itemId,ackOpId,ackJournalId",
         {:ok, [["advisory", "item", "op", nil, "handle"]]}},
        {"SELECT json_extract(payload,'$.account')", {:ok, []}},
        {"UPDATE harklight_bounces SET ackJournalId", missing_table(marker)}
      ])

    assert_safe_log("bounce acknowledgment journal persistence", marker, fn ->
      assert {:ok, true} =
               HarklightBounces.ack_owed(proxy,
                 runner: fn ["journal-id"] -> frame(%{kind: "journal", journal_id: marker}) end
               )
    end)
  end

  test "explicit receipt acknowledgment retains unavailable on lookup or discovery failure" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    marker = "private-receipt-wake"
    query = "SELECT argv,opId,journalId,completedAt FROM harklight_handoff_receipts"
    error = missing_table(marker)

    for {responses, step} <- [
          {[{query, error}], "receipt acknowledgment lookup"},
          {[{query, {:ok, []}}, {:transaction, error}], "receipt discovery"}
        ] do
      proxy = start_proxy(db, responses)

      assert_safe_log(step, marker, fn ->
        assert {:error,
                "The dispatch receipt is not available yet. Retry acknowledgment for the same event."} =
                 HarklightReceipts.acknowledge(proxy, marker, 1, [])
      end)
    end
  end

  defp start_proxy(db, responses),
    do: start_supervised!({FailingDB, {db, responses}}, id: make_ref())

  defp missing_table(marker),
    do: {:error, %MatchError{term: {:error, "no such table: " <> marker}}}

  defp frame(data, status \\ 0), do: {JSON.encode!(data), status}

  defp assert_safe_log(step, marker, fun) do
    log = capture_log(fun)
    assert log =~ "Harklight #{step} failed (sqlite_missing_table)"
    refute log =~ marker
  end

  defp local_origin do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = ensure_all_schemas(db)

    assert {:ok, []} =
             DB.query(
               db,
               "INSERT INTO users(userId,isAdmin,creationKind,createdAt) VALUES('owner',0,'admin_add',1)"
             )

    {db, ensure_main_session(db, "owner")}
  end
end
