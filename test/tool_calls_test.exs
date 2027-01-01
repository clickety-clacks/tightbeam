defmodule Tightbeam.ToolCallsTest do
  use Tightbeam.TestCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Tightbeam.{
    Archetypes,
    DB,
    Devices,
    Identity,
    Ledger,
    Org,
    Projection,
    StateResources,
    TurnEvents
  }

  alias Tightbeam.Firehose.{Hub, Publisher}
  alias Tightbeam.{ToolActivity, ToolCalls}
  alias Tightbeam.Wire.Router

  setup context do
    base_dir =
      Path.join(System.tmp_dir!(), "tightbeam-tool-calls-#{System.unique_integer([:positive])}")

    File.mkdir_p!(base_dir)
    :initialized = Identity.init!(base_dir)
    Archetypes.load!(base_dir)

    db = String.to_atom("tool_calls_db_#{System.unique_integer([:positive])}")
    start_supervised!({DB, path: ":memory:", name: db})
    start_supervised!({Hub, name: Hub})

    if context[:historical_messages] do
      # Exact pre-tool-call bootstrap, including its evidence root stamp.
      Tightbeam.HistoricalSchemaFixture.load!(
        db,
        "tool_calls_predecessor_51de4df3",
        "cbd036156edb64eec721bc1cbde4800f0cfc5c9c672d34a9284ad487f8199d91"
      )
    else
      :ok = ensure_all_schemas(db)
    end

    {:paired, device} =
      Devices.pair(db, %{
        device_id: "tool-calls-device",
        claimed_name: "Test Device",
        platform: nil,
        model: nil
      })

    session =
      if context[:historical_messages] do
        # Seed only columns in the pinned predecessor. Current Org readers also
        # require retirement tables that did not exist at this migration boundary.
        session_key = Org.personal_session_key("tool-call-owner")

        {:ok, _} =
          DB.query(
            db,
            """
            INSERT INTO sessions
              (sessionKey, displayName, kind, isBuiltIn, ownerUserId, origin,
               archetype, harness, provider, model, host, createdAt, updatedAt)
            VALUES (?1, 'Main', 'main', 1, 'tool-call-owner', 'user:tool-call-owner',
                    'default', 'claude', 'anthropic', 'fable', 'testhost', 1, 1)
            """,
            [session_key]
          )

        %{session_key: session_key}
      else
        ensure_main_session(db, "tool-call-owner")
      end

    prompt_message =
      if context[:historical_messages] do
        insert_historical_message(
          db,
          session.session_key,
          "user",
          "Record the prompt before the tool call."
        )
      else
        {:appended, message} =
          Projection.append(db, %{
            session_key: session.session_key,
            role: "user",
            content: "Record the prompt before the tool call."
          })

        message
      end

    turn_attrs = %{
      session_key: session.session_key,
      message_id: prompt_message.id,
      origin: "user:tool-call-owner",
      prompt: prompt_message.content
    }

    {:ok, turn_seq} =
      if context[:historical_messages],
        do: insert_historical_turn(db, turn_attrs),
        else: Ledger.enqueue(db, turn_attrs)

    opts = [
      db: db,
      base_dir: base_dir,
      handlers: %{},
      cli_token: "tool-calls-cli",
      firehose_hub: Hub,
      model_catalog: %{},
      session_status: fn _session_key -> nil end
    ]

    :ok =
      Hub.register(Hub, self(), %{
        mode: :subscribed,
        db: db,
        user_id: "tool-call-owner",
        is_admin: false
      })

    on_exit(fn -> File.rm_rf!(base_dir) end)

    %{
      db: db,
      opts: opts,
      token: device.token,
      session_key: session.session_key,
      turn_seq: turn_seq,
      anchor: prompt_message.seq,
      prompt_message_id: prompt_message.id
    }
  end

  test "persists the start and terminal update and shares exact REST and Firehose item bytes",
       ctx do
    :ok = subscribe(ctx, "tool-call-records", ["tool_call.", "transition.recorded"])

    start =
      ToolCalls.normalize_notification(%{
        "title" => "Read source",
        "kind" => "read",
        "status" => "in_progress",
        "rawInput" => %{"path" => "lib/tightbeam/gateway.ex"},
        "_meta" => %{"claudeCode" => %{"toolName" => "Read"}}
      })

    assert {:ok, :started} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "call-read-1",
               start,
               %{},
               nil
             )

    started = receive_notice("tool_call.started")
    assert started["refs"]["sessionKey"] == ctx.session_key
    assert started["refs"]["turnSeq"] == ctx.turn_seq
    refute Map.has_key?(started["refs"], "assignmentId")

    intermediate =
      ToolCalls.normalize_notification(%{
        "status" => "in_progress",
        "rawOutput" => %{"partial" => true}
      })

    assert {:ok, :buffered} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "call-read-1",
               intermediate,
               %{},
               nil
             )

    assert %{row_version: 1} = raw_row(ctx.db, ctx.session_key, "call-read-1")

    terminal =
      ToolCalls.normalize_notification(%{
        "status" => "completed",
        "rawOutput" => %{"lines" => ["module Tightbeam.Gateway"]},
        "content" => [%{"type" => "content", "content" => %{"type" => "text", "text" => "done"}}]
      })

    assert {:ok, :ended} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "call-read-1",
               terminal,
               intermediate,
               nil
             )

    ended = receive_notice("tool_call.ended")
    row = raw_row(ctx.db, ctx.session_key, "call-read-1")
    item = StateResources.tool_call(row)

    assert item["status"] == "completed"
    assert item["rowVersion"] == 2
    assert item["afterMessageSeq"] == ctx.anchor
    assert item["rawInput"] == %{"path" => "lib/tightbeam/gateway.ex"}
    assert item["rawOutput"] == %{"lines" => ["module Tightbeam.Gateway"]}
    terminal_content = terminal[:content] |> Map.fetch!(:encoded) |> JSON.decode!()
    assert item["content"] == terminal_content
    assert ended["payload"] == item

    assert {:ok, [[raw_output_gzip, content_gzip]]} =
             DB.query(
               ctx.db,
               "SELECT rawOutputGzip,contentGzip FROM tool_call_full_outputs WHERE toolCallId=?1",
               [row.id]
             )

    assert :zlib.gunzip(raw_output_gzip) ==
             StateResources.encode_json_value(%{"lines" => ["module Tightbeam.Gateway"]})

    assert :zlib.gunzip(content_gzip) == StateResources.encode_json_value(terminal_content)

    item_bytes = StateResources.encode_item("tool calls", item)
    assert String.contains?(Publisher.encode_wire_notice(ended), "\"payload\":" <> item_bytes)

    detail = get(ctx, "/api/sessions/#{ctx.session_key}/tool-calls/#{row.id}")
    assert detail.status == 200, detail.resp_body
    assert JSON.decode!(detail.resp_body)["item"] == item
    assert String.contains?(detail.resp_body, "\"item\":" <> item_bytes)

    collection =
      get(
        ctx,
        "/api/sessions/#{ctx.session_key}/tool-calls?afterMessageSeqFromInclusive=#{ctx.anchor}&afterMessageSeqToExclusive=#{ctx.anchor + 1}"
      )

    assert collection.status == 200, collection.resp_body
    assert JSON.decode!(collection.resp_body)["items"] == [item]
    assert String.contains?(collection.resp_body, "\"items\":[" <> item_bytes <> "]")

    outside_slice =
      get(
        ctx,
        "/api/sessions/#{ctx.session_key}/tool-calls?afterMessageSeqToExclusive=#{ctx.anchor}"
      )

    assert JSON.decode!(outside_slice.resp_body)["items"] == []

    compaction =
      ToolCalls.normalize_notification(%{
        "title" => "Compact conversation",
        "kind" => "think",
        "status" => "completed",
        "_meta" => %{"contextCompaction" => %{}}
      })

    assert {:ok, :ended} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "compaction-call",
               compaction,
               %{},
               "151200/200000 tokens"
             )

    _ = receive_notice("tool_call.ended")
    transition = receive_notice("transition.recorded")

    assert transition["payload"]["marker"] == %{
             "kind" => "context-compacted",
             "from" => "151200/200000 tokens",
             "to" => "compacted"
           }

    assert String.starts_with?(transition["payload"]["content"], "[context compacted]")
  end

  test "turn events retain received interleaving across REST pages and Firehose rebuild", ctx do
    :ok =
      subscribe(ctx, "turn-event-order", ["message.segment_recorded", "tool_call.event_recorded"])

    message_id = "s_" <> Tightbeam.Id.uuid4()
    first_content = %{"type" => "text", "text" => "A"}
    second_content = %{"type" => "text", "text" => "B"}
    third_content = %{"type" => "text", "text" => "C"}

    assert {:ok, first} =
             TurnEvents.append_assistant_segment(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               message_id,
               first_content
             )

    first_notice = receive_notice("message.segment_recorded")
    first_item = StateResources.turn_event(first)
    first_bytes = StateResources.encode_item("turn events", first_item)
    assert first.turn_event_seq == 1
    assert first.message_id == message_id
    assert first_notice["refs"]["turnEventId"] == first.id
    assert first_notice["refs"]["messageId"] == message_id
    assert first_notice["payload"] == first_item

    assert {:ok, rebuilt_first} =
             Tightbeam.Firehose.Rebuild.fetch(
               ctx.db,
               first_notice["class"],
               first_notice["refs"],
               "tool-call-owner",
               false
             )

    assert rebuilt_first == first_item

    assert String.contains?(
             Publisher.encode_wire_notice(first_notice),
             "\"payload\":" <> first_bytes
           )

    start =
      ToolCalls.normalize_notification(%{
        "title" => "Run command",
        "kind" => "execute",
        "status" => "in_progress",
        "rawInput" => %{"command" => "printf done"}
      })

    assert {:ok, :started} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "turn-order-call",
               start,
               %{},
               nil
             )

    start_notice = receive_notice("tool_call.event_recorded")
    start_item = start_notice["payload"]
    assert start_item["turnEventSeq"] == 2
    assert start_item["kind"] == "tool.started"
    assert start_item["toolCall"]["rowVersion"] == 1
    assert start_item["toolCall"]["status"] == "in_progress"

    assert {:ok, second} =
             TurnEvents.append_assistant_segment(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               message_id,
               second_content
             )

    second_notice = receive_notice("message.segment_recorded")
    assert second.turn_event_seq == 3
    assert second.message_id == message_id
    assert second_notice["payload"]["id"] == second.id
    assert second_notice["payload"]["content"] == second_content

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Tightbeam.DB.Txn.q(
                 txn,
                 "UPDATE sessions SET clearedThroughSeq=?1 WHERE sessionKey=?2",
                 [ctx.anchor + 100, ctx.session_key]
               )

               :ok
             end)

    terminal =
      ToolCalls.normalize_notification(%{
        "status" => "completed",
        "rawOutput" => %{"stdout" => "done"}
      })

    assert {:ok, :ended} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "turn-order-call",
               terminal,
               %{},
               nil
             )

    end_notice = receive_notice("tool_call.event_recorded")
    end_item = end_notice["payload"]
    assert end_item["turnEventSeq"] == 4
    assert end_item["kind"] == "tool.ended"
    assert end_item["toolCall"]["rowVersion"] == 2
    assert end_item["toolCall"]["status"] == "completed"

    assert {:ok, rebuilt_end} =
             Tightbeam.Firehose.Rebuild.fetch(
               ctx.db,
               end_notice["class"],
               end_notice["refs"],
               "tool-call-owner",
               false
             )

    assert rebuilt_end == end_item

    assert {:ok, third} =
             TurnEvents.append_assistant_segment(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               message_id,
               third_content
             )

    third_notice = receive_notice("message.segment_recorded")
    assert third.turn_event_seq == 5
    assert third.message_id == message_id
    assert third_notice["payload"]["id"] == third.id

    {:appended, whole_message} =
      Projection.append(ctx.db, %{
        id: message_id,
        session_key: ctx.session_key,
        role: "assistant",
        content: "ABC"
      })

    assert whole_message.id == message_id

    detail = get(ctx, "/api/sessions/#{ctx.session_key}/turn-events/#{first.id}")
    assert detail.status == 200, detail.resp_body
    assert JSON.decode!(detail.resp_body)["item"] == first_item
    assert String.contains?(detail.resp_body, "\"item\":" <> first_bytes)

    latest =
      get(ctx, "/api/sessions/#{ctx.session_key}/turn-events?turnSeq=#{ctx.turn_seq}&limit=2")

    assert latest.status == 200, latest.resp_body
    latest_page = JSON.decode!(latest.resp_body)
    assert Enum.map(latest_page["items"], & &1["turnEventSeq"]) == [4, 5]
    assert latest_page["page"]["hasMoreBefore"]

    prior =
      get(
        ctx,
        "/api/sessions/#{ctx.session_key}/turn-events?turnSeq=#{ctx.turn_seq}&limit=2&before=" <>
          URI.encode_www_form(latest_page["page"]["oldestCursor"])
      )

    assert prior.status == 200, prior.resp_body
    prior_page = JSON.decode!(prior.resp_body)
    assert Enum.map(prior_page["items"], & &1["turnEventSeq"]) == [2, 3]
    assert prior_page["page"]["hasMoreBefore"]

    oldest =
      get(
        ctx,
        "/api/sessions/#{ctx.session_key}/turn-events?turnSeq=#{ctx.turn_seq}&limit=2&before=" <>
          URI.encode_www_form(prior_page["page"]["oldestCursor"])
      )

    assert oldest.status == 200, oldest.resp_body
    oldest_page = JSON.decode!(oldest.resp_body)
    assert Enum.map(oldest_page["items"], & &1["turnEventSeq"]) == [1]
    refute oldest_page["page"]["hasMoreBefore"]

    assert Enum.map(
             oldest_page["items"] ++ prior_page["items"] ++ latest_page["items"],
             & &1["turnEventSeq"]
           ) == [1, 2, 3, 4, 5]
  end

  # Shapes follow the adapters' own renderers at the pinned versions:
  # codex-acp 2.18.0 AcpToolCallRenderer (terminal_output_delta client, so a
  # command's end carries _meta.terminal_exit) and claude-agent-acp 0.120.1
  # sdk-to-acp (status from the SDK result's is_error, no exit code).
  test "a turn's end records the tool calls it left open, once", ctx do
    assert {:ok, %{seq: seq} = turn} =
             Ledger.claim_next(ctx.db, ctx.session_key, "tool-coverage-owner")

    assert seq == ctx.turn_seq

    observe = fn call_id, update ->
      ToolCalls.observe(
        ctx.db,
        ctx.session_key,
        seq,
        call_id,
        ToolCalls.normalize_notification(update),
        %{},
        nil
      )
    end

    coverage = fn ->
      {:ok, [[value]]} = DB.query(ctx.db, "SELECT toolCoverage FROM turns WHERE seq=?1", [seq])
      value && JSON.decode!(value)
    end

    assert {:ok, :ended} = observe.("call-done", %{"kind" => "read", "status" => "completed"})
    assert {:ok, :started} = observe.("call-late", %{"kind" => "execute", "status" => "pending"})
    assert {:ok, :ended} = observe.("call-late", %{"status" => "failed"})

    assert {:ok, :started} =
             observe.("call-open", %{"kind" => "execute", "status" => "in_progress"})

    assert {:ok, :started} = observe.("call-b-open", %{"kind" => "read", "status" => "pending"})
    assert coverage.() == nil

    assert :ok = Ledger.finish(ctx.db, seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert coverage.() == %{"v" => 1, "openCalls" => ["call-b-open", "call-open"]}

    # A call that ends after its turn still commits exact evidence; the
    # snapshot of what was open at the end stays as written.
    assert {:ok, :ended} = observe.("call-open", %{"status" => "completed"})

    assert :already_terminal =
             Ledger.finish(ctx.db, seq, "failed", nil, owner_lease: turn.owner_lease)

    assert coverage.() == %{"v" => 1, "openCalls" => ["call-b-open", "call-open"]}
  end

  test "a turn still ends when its tool coverage cannot be written", ctx do
    assert {:ok, %{seq: seq} = turn} =
             Ledger.claim_next(ctx.db, ctx.session_key, "tool-coverage-owner")

    assert {:ok, :started} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               seq,
               "call-open",
               ToolCalls.normalize_notification(%{"kind" => "execute", "status" => "pending"}),
               %{},
               nil
             )

    :ok =
      DB.execute(ctx.db, """
      CREATE TEMP TRIGGER refuse_tool_coverage BEFORE UPDATE OF toolCoverage ON turns
      BEGIN SELECT RAISE(ABORT, 'coverage refused'); END
      """)

    assert :ok = Ledger.finish(ctx.db, seq, "delivered", nil, owner_lease: turn.owner_lease)
    :ok = DB.execute(ctx.db, "DROP TRIGGER temp.refuse_tool_coverage")

    assert {:ok, [["delivered", nil]]} =
             DB.query(ctx.db, "SELECT status, toolCoverage FROM turns WHERE seq=?1", [seq])
  end

  test "the ended callback sees each committed tool.ended event inside its transaction", ctx do
    test_pid = self()

    on_ended = fn txn, event ->
      [[count]] =
        DB.Txn.q(txn, "SELECT COUNT(*) FROM turn_events WHERE id=?1", [event.id])

      send(test_pid, {:ended, event.kind, event.tool_call["harnessToolCallId"], count})
      :ok
    end

    observe = fn call_id, update, pending ->
      ToolCalls.observe(
        ctx.db,
        ctx.session_key,
        ctx.turn_seq,
        call_id,
        ToolCalls.normalize_notification(update),
        pending,
        nil,
        on_ended
      )
    end

    running = %{"kind" => "execute", "status" => "in_progress"}
    done = %{"status" => "completed"}

    assert {:ok, :started} = observe.("call-late", running, %{})
    assert {:ok, :buffered} = observe.("call-late", running, %{})
    refute_received {:ended, _, _, _}

    assert {:ok, :ended} = observe.("call-late", done, %{})
    assert_received {:ended, "tool.ended", "call-late", 1}

    assert {:ok, :unchanged} = observe.("call-late", done, %{})
    assert {:ok, :ended} = observe.("call-first", Map.put(running, "status", "failed"), %{})
    assert_received {:ended, "tool.ended", "call-first", 1}
    refute_received {:ended, _, _, _}

    # A failing callback rolls back the event it was shown.
    refused = fn _txn, _event -> {:error, :refused} end

    assert {:error, _} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "call-refused",
               ToolCalls.normalize_notification(done),
               %{},
               nil,
               refused
             )

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM tool_calls WHERE harnessToolCallId=?1", [
               "call-refused"
             ])
  end

  test "tool events carry the adapter's mapped activity and unmapped reports stay unwitnessed",
       ctx do
    :ok = subscribe(ctx, "tool-activity", ["tool_call.event_recorded"])
    codex = ToolActivity.mapping(:codex, Tightbeam.Harness.Codex.adapter_version())
    claude = ToolActivity.mapping(:claude, Tightbeam.Harness.Claude.adapter_version())
    assert codex == "codex-acp@2.18.0"
    assert claude == "claude-agent-acp@0.120.1"
    assert ToolActivity.mapping(:pi, Tightbeam.Harness.Pi.adapter_version()) == nil
    assert ToolActivity.mapping(:codex, "2.19.0") == nil

    observe = fn call_id, mapping, update, pending ->
      fields = ToolCalls.normalize_notification(update)

      fields =
        if mapping,
          do: Map.put(fields, :activity_input, ToolActivity.input(mapping, update)),
          else: fields

      result =
        ToolCalls.observe(ctx.db, ctx.session_key, ctx.turn_seq, call_id, fields, pending, nil)

      {result, receive_notice("tool_call.event_recorded")["payload"]}
    end

    codex_start = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "call-exec-1",
      "kind" => "execute",
      "title" => "mix test",
      "status" => "in_progress",
      "rawInput" => %{"command" => "mix test", "cwd" => "/work"}
    }

    assert {{:ok, :started}, started} = observe.("call-exec-1", codex, codex_start, %{})
    row = raw_row(ctx.db, ctx.session_key, "call-exec-1")

    assert started["activity"] == %{
             "v" => 1,
             "mapping" => "codex-acp@2.18.0/tool",
             "phase" => "started",
             "reportedStatus" => "in_progress",
             "termination" => nil,
             "covers" => ["reportedStatus"],
             "omitted" => [],
             "observedAt" => row.started_at
           }

    codex_end = %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "call-exec-1",
      "status" => "failed",
      "_meta" => %{
        "terminal_output_delta" => %{"data" => "1 failure", "terminal_id" => "call-exec-1"},
        "terminal_exit" => %{"exit_code" => 2, "signal" => nil, "terminal_id" => "call-exec-1"}
      }
    }

    assert {{:ok, :ended}, ended} = observe.("call-exec-1", codex, codex_end, %{})
    row = raw_row(ctx.db, ctx.session_key, "call-exec-1")

    assert ended["activity"] == %{
             "v" => 1,
             "mapping" => "codex-acp@2.18.0/execute",
             "phase" => "ended",
             "reportedStatus" => "failed",
             "termination" => %{"kind" => "exit", "exitCode" => 2},
             "covers" => ["reportedStatus", "termination"],
             "omitted" => [],
             "observedAt" => row.ended_at
           }

    # A report already terminal is not replaced by a later update.
    assert {:ok, :unchanged} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "call-exec-1",
               ToolCalls.normalize_notification(%{codex_end | "status" => "completed"}),
               %{},
               nil
             )

    # An exit code of the wrong type is not coerced; the gap is named.
    {:ok, :started} =
      elem(observe.("call-exec-2", codex, %{codex_start | "toolCallId" => "call-exec-2"}, %{}), 0)

    {_, untyped} =
      observe.(
        "call-exec-2",
        codex,
        %{
          codex_end
          | "toolCallId" => "call-exec-2",
            "_meta" => %{"terminal_exit" => %{"exit_code" => "0"}}
        },
        %{}
      )

    assert untyped["activity"]["termination"] == nil
    assert untyped["activity"]["omitted"] == ["termination"]

    # Claude reports a status only; an exit-shaped field is not mapped for it.
    claude_start = %{
      "sessionUpdate" => "tool_call",
      "toolCallId" => "toolu-1",
      "kind" => "execute",
      "title" => "`mix test`",
      "status" => "pending",
      "rawInput" => %{"command" => "mix test"},
      "_meta" => %{"claudeCode" => %{"toolName" => "Bash"}}
    }

    {{:ok, :started}, _} = observe.("toolu-1", claude, claude_start, %{})

    claude_end = %{
      "sessionUpdate" => "tool_call_update",
      "toolCallId" => "toolu-1",
      "status" => "completed",
      "rawOutput" => "ok",
      "_meta" => %{
        "claudeCode" => %{"toolName" => "Bash"},
        "terminal_exit" => %{"exit_code" => 0}
      }
    }

    {{:ok, :ended}, claude_ended} = observe.("toolu-1", claude, claude_end, %{})

    assert Map.take(
             claude_ended["activity"],
             ~w(mapping reportedStatus termination covers omitted)
           ) ==
             %{
               "mapping" => "claude-agent-acp@0.120.1/tool",
               "reportedStatus" => "completed",
               "termination" => nil,
               "covers" => ["reportedStatus"],
               "omitted" => []
             }

    # No mapping: the event is recorded as before, with no activity at all.
    {{:ok, :ended}, unmapped} =
      observe.("pi-call-1", nil, %{codex_end | "toolCallId" => "pi-call-1"}, %{})

    refute Map.has_key?(unmapped, "activity")

    # Replay: REST detail and collection return the same committed block.
    detail = get(ctx, "/api/sessions/#{ctx.session_key}/turn-events/#{ended["id"]}")
    assert detail.status == 200, detail.resp_body
    assert JSON.decode!(detail.resp_body)["item"] == ended

    collection = get(ctx, "/api/sessions/#{ctx.session_key}/turn-events?turnSeq=#{ctx.turn_seq}")
    assert collection.status == 200, collection.resp_body
    items = JSON.decode!(collection.resp_body)["items"]
    assert Enum.find(items, &(&1["id"] == ended["id"])) == ended
    refute Map.has_key?(Enum.find(items, &(&1["id"] == unmapped["id"])), "activity")

    # The stored block is immutable and only tool events may carry one.
    assert {:error, _} =
             DB.query(ctx.db, "UPDATE turn_events SET activity=NULL WHERE id=?1", [ended["id"]])

    assert {:error, _} =
             DB.query(
               ctx.db,
               """
               INSERT INTO turn_events
                 (id, sessionKey, turnSeq, turnEventSeq, kind, messageId, content, activity, rowVersion)
               VALUES (?1, ?2, ?3, 999, 'assistant.segment', 's_x', '{}', '{"v":1}', 1)
               """,
               ["te_" <> Tightbeam.Id.uuid4(), ctx.session_key, ctx.turn_seq]
             )
  end

  test "bounds each canonical JSON field and reports the original byte lengths", ctx do
    input = %{"v" => String.duplicate("🙂", 17_000)}
    output = %{"result" => String.duplicate("x", 70_000)}

    content = [
      %{
        "type" => "content",
        "content" => %{"type" => "text", "text" => String.duplicate("y", 70_000)}
      }
    ]

    fields =
      ToolCalls.normalize_notification(%{
        "title" => "Large result",
        "kind" => "execute",
        "status" => "completed",
        "rawInput" => input,
        "rawOutput" => output,
        "content" => content
      })

    assert {:ok, :ended} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "large-call",
               fields,
               %{},
               nil
             )

    row = raw_row(ctx.db, ctx.session_key, "large-call")
    item = StateResources.tool_call(row)
    canonical_input = StateResources.encode_json_value(input)
    expected_input_prefix = utf8_prefix(canonical_input, 65_536)

    assert {:ok, [[raw_output_gzip, content_gzip]]} =
             DB.query(
               ctx.db,
               "SELECT rawOutputGzip,contentGzip FROM tool_call_full_outputs WHERE toolCallId=?1",
               [row.id]
             )

    assert :zlib.gunzip(raw_output_gzip) == StateResources.encode_json_value(output)
    assert :zlib.gunzip(content_gzip) == StateResources.encode_json_value(content)

    assert item["rawInput"] == expected_input_prefix
    assert byte_size(item["rawInput"]) <= 65_536
    assert String.valid?(item["rawInput"])

    assert Enum.map(item["truncated"], & &1["field"]) == ["rawInput", "rawOutput", "content"]
    assert Enum.at(item["truncated"], 0)["originalBytes"] == byte_size(canonical_input)

    for {field, value} <- [
          {"rawOutput", output},
          {"content", content}
        ] do
      entry = Enum.find(item["truncated"], &(&1["field"] == field))
      assert entry["originalBytes"] == byte_size(StateResources.encode_json_value(value))
      assert is_binary(item[field])
      assert byte_size(item[field]) <= 65_536
    end

    assert JSON.decode!(StateResources.encode_item("tool calls", item))["truncated"] ==
             item["truncated"]

    refute Map.has_key?(item, "rawOutputGzip")
    refute Map.has_key?(item, "contentGzip")
  end

  test "keeps late tool records visible and announces terminal updates after a history reset",
       ctx do
    :ok = subscribe(ctx, "hidden-tool-call", ["tool_call."])

    start = ToolCalls.normalize_notification(%{"status" => "in_progress", "title" => "Run"})

    assert {:ok, :started} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "late-call",
               start,
               %{},
               nil
             )

    _ = receive_notice("tool_call.started")
    row = raw_row(ctx.db, ctx.session_key, "late-call")

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Tightbeam.DB.Txn.q(
                 txn,
                 "UPDATE sessions SET clearedThroughSeq=?1 WHERE sessionKey=?2",
                 [row.after_message_seq, ctx.session_key]
               )

               :ok
             end)

    terminal =
      ToolCalls.normalize_notification(%{"status" => "completed", "rawOutput" => "finished"})

    assert {:ok, :ended} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "late-call",
               terminal,
               %{},
               nil
             )

    ended = receive_notice("tool_call.ended")
    late_row = raw_row(ctx.db, ctx.session_key, "late-call")
    late_item = StateResources.tool_call(late_row)
    item_bytes = StateResources.encode_item("tool calls", late_item)

    assert ended["payload"] == late_item

    rebuilt_item =
      ctx.db
      |> StateResources.query_tool_call_for_rebuild(late_row.id)
      |> StateResources.tool_call()

    assert rebuilt_item == late_item

    collection = get(ctx, "/api/sessions/#{ctx.session_key}/tool-calls")
    assert collection.status == 200
    assert JSON.decode!(collection.resp_body)["items"] == [late_item]
    assert String.contains?(collection.resp_body, "\"items\":[" <> item_bytes <> "]")

    detail = get(ctx, "/api/sessions/#{ctx.session_key}/tool-calls/#{late_row.id}")
    assert detail.status == 200
    assert JSON.decode!(detail.resp_body)["item"] == late_item
    assert String.contains?(detail.resp_body, "\"item\":" <> item_bytes)
    assert String.contains?(Publisher.encode_wire_notice(ended), "\"payload\":" <> item_bytes)

    {:appended, later_message} =
      Projection.append(ctx.db, %{
        session_key: ctx.session_key,
        role: "user",
        content: "Continue after the reset boundary."
      })

    assert later_message.seq > late_row.after_message_seq

    later_start =
      ToolCalls.normalize_notification(%{"status" => "in_progress", "title" => "Later"})

    assert {:ok, :started} =
             ToolCalls.observe(
               ctx.db,
               ctx.session_key,
               ctx.turn_seq,
               "later-call",
               later_start,
               %{},
               nil
             )

    _ = receive_notice("tool_call.started")
    later_row = raw_row(ctx.db, ctx.session_key, "later-call")
    later_item = StateResources.tool_call(later_row)

    latest = get(ctx, "/api/sessions/#{ctx.session_key}/tool-calls?limit=1")
    assert latest.status == 200
    latest_page = JSON.decode!(latest.resp_body)
    assert latest_page["items"] == [later_item]
    assert latest_page["page"]["hasMoreBefore"] == true
    assert latest_page["page"]["hasMoreAfter"] == false

    before =
      get(
        ctx,
        "/api/sessions/#{ctx.session_key}/tool-calls?limit=1&before=" <>
          URI.encode_www_form(latest_page["page"]["oldestCursor"])
      )

    assert before.status == 200
    before_page = JSON.decode!(before.resp_body)
    assert before_page["items"] == [late_item]
    assert before_page["page"]["hasMoreBefore"] == false
    assert before_page["page"]["hasMoreAfter"] == true
    assert String.contains?(before.resp_body, "\"items\":[" <> item_bytes <> "]")

    following =
      get(
        ctx,
        "/api/sessions/#{ctx.session_key}/tool-calls?limit=1&after=" <>
          URI.encode_www_form(before_page["page"]["newestCursor"])
      )

    assert following.status == 200
    assert JSON.decode!(following.resp_body)["items"] == [later_item]
  end

  test "fresh setup applies the feature-local migration without changing the root stamp", ctx do
    {:ok, [[root_shape]]} = DB.query(ctx.db, "SELECT shape FROM schema_stamp", [])
    assert root_shape == "decision-request-concise-ask-v1"

    {:ok, [[0, "tool-call-transition-v1-011"]]} =
      DB.query(ctx.db, "SELECT id, shape FROM tool_call_transition_migration", [])

    {:ok, [[message_sql]]} =
      DB.query(
        ctx.db,
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='messages'",
        []
      )

    assert message_sql =~ "context-compacted"

    {:ok, [[1]]} =
      DB.query(
        ctx.db,
        "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='tool_calls_session_seq'",
        []
      )

    {:ok, [[1]]} =
      DB.query(
        ctx.db,
        "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='tool_calls_session_anchor'",
        []
      )

    assert {:ok, [[0, "turn-event-order-v1"]]} =
             DB.query(ctx.db, "SELECT id, shape FROM turn_event_migration", [])

    assert {:ok, [_ | _] = columns} = DB.query(ctx.db, "PRAGMA table_info(turn_events)", [])
    assert Enum.any?(columns, &match?([_, "activity" | _], &1))

    # The applied shape is checked again on the next start.
    assert :ok = TurnEvents.ensure_schema(ctx.db)
    assert :ok = TurnEvents.ensure_activity_schema(ctx.db)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='turn_events_session_order'",
               []
             )
  end

  @tag :historical_messages
  test "upgrades the named migration while preserving message rows and sequence high water",
       ctx do
    {:ok, :ok} =
      DB.transaction(ctx.db, fn txn ->
        Tightbeam.DB.Txn.q(
          txn,
          """
          UPDATE messages
          SET sender='user:tool-call-owner', deviceId='migration-device', clientMessageId='migration-client',
              replyToMessageId='reply-message', replyToClientMessageId='reply-client',
              llmVisibleMessageId='visible-migration-message',
              attachments='[{\"name\":\"preserved.txt\"}]', attentionTier=1
          WHERE id=?1
          """,
          [ctx.prompt_message_id]
        )

        :ok
      end)

    marker =
      insert_historical_message(ctx.db, ctx.session_key, "assistant", "Model retuned",
        sender: "process:tightbeam",
        message_type: "marker",
        marker_kind: "model-retune",
        marker_from: "claude-sonnet-4-6",
        marker_to: "claude-opus-5-5"
      )

    repair_message =
      insert_historical_message(
        ctx.db,
        ctx.session_key,
        "user",
        "Repair this recorded human sender before the message rebuild."
      )

    {:ok, _repair_turn_seq} =
      insert_historical_turn(ctx.db, %{
        session_key: ctx.session_key,
        message_id: repair_message.id,
        origin: "user:recorded-before-rebuild",
        prompt: "Repair this recorded human sender before the message rebuild."
      })

    message_columns_before = ~w(
      seq id sessionKey role content timestamp sender deviceId clientMessageId
      replyToMessageId replyToClientMessageId llmVisibleMessageId attachments
      attentionTier messageType markerKind markerFrom markerTo
    )

    message_rows_sql_before =
      "SELECT " <> Enum.join(message_columns_before, ", ") <> " FROM messages ORDER BY seq"

    {:ok, message_rows_before} = DB.query(ctx.db, message_rows_sql_before, [])

    sender_index = Enum.find_index(message_columns_before, &(&1 == "sender"))

    {:ok, root_stamp_before} =
      DB.query(ctx.db, "SELECT shape,stampedAt FROM schema_stamp", [])

    assert [
             ["launch-preparation-evidence-v1-0112", _root_stamped_at_before]
           ] = root_stamp_before

    {:ok, memento_stamp_before} =
      DB.query(ctx.db, "SELECT version FROM memento_judgment_index_version", [])

    assert memento_stamp_before == [[1]]

    {:ok, [[message_high_water]]} =
      DB.query(ctx.db, "SELECT seq FROM sqlite_sequence WHERE name = 'messages'", [])

    preserved_high_water = message_high_water + 100

    :ok =
      DB.execute(
        ctx.db,
        "UPDATE sqlite_sequence SET seq = #{preserved_high_water} WHERE name = 'messages'"
      )

    # The feature-local migration must leave the historical root stamp intact.
    assert :ok = ToolCalls.ensure_schema(ctx.db)

    assert {:ok, ^root_stamp_before} =
             DB.query(ctx.db, "SELECT shape,stampedAt FROM schema_stamp", [])

    :ok = Tightbeam.Schema.ensure_all(ctx.db)
    assert :ok = ToolCalls.ensure_schema(ctx.db)

    message_columns = message_columns_before ++ ["recordEventIds"]

    message_rows_sql =
      "SELECT " <> Enum.join(message_columns, ", ") <> " FROM messages ORDER BY seq"

    assert {:ok, [["decision-request-concise-ask-v1", _]]} =
             DB.query(ctx.db, "SELECT shape,stampedAt FROM schema_stamp", [])

    {:ok, [[message_high_water_after]]} =
      DB.query(ctx.db, "SELECT seq FROM sqlite_sequence WHERE name = 'messages'", [])

    assert message_high_water_after == preserved_high_water

    {:ok, message_rows_after} = DB.query(ctx.db, message_rows_sql, [])

    expected_message_rows =
      Enum.map(message_rows_before, fn row ->
        row = row ++ [nil]

        if Enum.at(row, 1) == repair_message.id do
          List.replace_at(row, sender_index, "user:recorded-before-rebuild")
        else
          row
        end
      end)

    assert message_rows_after == expected_message_rows

    assert {:ok, [["user:recorded-before-rebuild"]]} =
             DB.query(ctx.db, "SELECT sender FROM messages WHERE id=?1", [repair_message.id])

    {:ok, columns_after} = DB.query(ctx.db, "PRAGMA table_info(messages)", [])

    assert Enum.sort(Enum.map(columns_after, fn [_cid, name | _rest] -> name end)) ==
             Enum.sort(message_columns ++ ["submitter"])

    {:ok, index_names} =
      DB.query(
        ctx.db,
        "SELECT name FROM sqlite_master WHERE type='index' AND tbl_name='messages' AND name NOT LIKE 'sqlite_%' ORDER BY name",
        []
      )

    assert index_names == [
             ["messages_client_dedupe"],
             ["messages_missing_human_sender"],
             ["messages_record_event_ids"],
             ["messages_record_event_reply"],
             ["messages_session"]
           ]

    {:ok, session_index_columns} = DB.query(ctx.db, "PRAGMA index_info(messages_session)", [])

    assert Enum.map(session_index_columns, fn [_seq, _cid, name] -> name end) == [
             "sessionKey",
             "seq"
           ]

    {:ok, dedupe_index_columns} =
      DB.query(ctx.db, "PRAGMA index_info(messages_client_dedupe)", [])

    assert Enum.map(dedupe_index_columns, fn [_seq, _cid, name] -> name end) ==
             ["sessionKey", "deviceId", "clientMessageId"]

    assert {:ok, ^memento_stamp_before} =
             DB.query(ctx.db, "SELECT version FROM memento_judgment_index_version", [])

    {:ok, [[0, "tool-call-transition-v1-011"]]} =
      DB.query(ctx.db, "SELECT id, shape FROM tool_call_transition_migration", [])

    {:ok, [[message_sql]]} =
      DB.query(
        ctx.db,
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='messages'",
        []
      )

    assert message_sql =~ "context-compacted"

    migrated = StateResources.query_message(ctx.db, marker.id)
    assert migrated.marker_kind == "model-retune"
    assert :ok = foreign_key_check(ctx.db)

    {:appended, compacted} =
      Projection.append_marker(ctx.db, ctx.session_key, %{
        kind: "context-compacted",
        from: "unknown",
        to: "compacted"
      })

    assert compacted.seq > preserved_high_water

    assert StateResources.message(StateResources.query_message(ctx.db, compacted.id))["marker"][
             "kind"
           ] ==
             "context-compacted"

    :ok = DB.execute(ctx.db, "DROP INDEX tool_calls_session_anchor")

    assert_raise Tightbeam.Schema.ShapeError, fn ->
      ToolCalls.ensure_schema(ctx.db)
    end
  end

  defp raw_row(db, session_key, harness_tool_call_id) do
    {:ok, [[id]]} =
      DB.query(
        db,
        "SELECT id FROM tool_calls WHERE sessionKey=?1 AND harnessToolCallId=?2",
        [session_key, harness_tool_call_id]
      )

    ToolCalls.query_by_id(db, id)
  end

  # The predecessor fixture predates submitter; current Projection writes the
  # upgraded shape, so seed historical rows through its exact DML instead.
  defp insert_historical_message(db, session_key, role, content, opts \\ []) do
    id = "s_" <> Tightbeam.Id.uuid4()

    {:ok, _} =
      DB.query(
        db,
        """
        INSERT INTO messages
          (id, sessionKey, role, content, timestamp, sender, llmVisibleMessageId,
           attachments, messageType, markerKind, markerFrom, markerTo)
        VALUES (?1, ?2, ?3, ?4, 1, ?5, ?1, '[]', ?6, ?7, ?8, ?9)
        """,
        [
          id,
          session_key,
          role,
          content,
          Keyword.get(opts, :sender),
          Keyword.get(opts, :message_type),
          Keyword.get(opts, :marker_kind),
          Keyword.get(opts, :marker_from),
          Keyword.get(opts, :marker_to)
        ]
      )

    {:ok, [[seq]]} = DB.query(db, "SELECT seq FROM messages WHERE id=?1", [id])
    %{id: id, seq: seq, content: content}
  end

  defp subscribe(ctx, id, classes) do
    Hub.subscribe(Hub, self(), id, %{"classes" => classes, "sessionKey" => ctx.session_key})
  end

  defp receive_notice(class) do
    assert_receive {:firehose_notice, %{"class" => ^class} = notice}
    :ok = Hub.delivered(Hub, self())
    :sys.get_state(Hub)
    notice
  end

  defp get(ctx, path) do
    conn(:get, path)
    |> put_req_header("authorization", "Bearer #{ctx.token}")
    |> Router.call(Router.init(ctx.opts))
  end

  defp utf8_prefix(value, limit) do
    value
    |> binary_part(0, min(byte_size(value), limit))
    |> trim_utf8_tail()
  end

  defp foreign_key_check(db) do
    case DB.query(db, "PRAGMA foreign_key_check", []) do
      {:ok, []} -> :ok
      other -> flunk("foreign key check failed: #{inspect(other)}")
    end
  end

  defp trim_utf8_tail(value) do
    if String.valid?(value),
      do: value,
      else: trim_utf8_tail(binary_part(value, 0, byte_size(value) - 1))
  end

  # Historical DML, not a current enqueue: the latter reads newer Org tables.
  defp insert_historical_turn(db, attrs) do
    DB.transaction(db, fn txn ->
      Tightbeam.DB.Txn.q(
        txn,
        """
        INSERT INTO turns (sessionKey, messageId, origin, prompt, createdAt)
        VALUES (?1, ?2, ?3, ?4, 1)
        """,
        [attrs.session_key, attrs.message_id, attrs.origin, attrs.prompt]
      )

      [[seq]] = Tightbeam.DB.Txn.q(txn, "SELECT last_insert_rowid()")
      seq
    end)
  end
end
