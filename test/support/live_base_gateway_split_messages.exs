defmodule GuardSplitDoorbell do
  use GenServer
  def init(parent), do: {:ok, parent}

  def handle_call({:ensure_lane, key}, _from, parent) do
    send(parent, {:ensure_lane, key})
    {:reply, :ok, parent}
  end
end

defmodule GuardSplitMessages do
  import ExUnit.Assertions

  alias Tightbeam.{
    ConnRegistry,
    DB,
    Devices,
    Gateway,
    HarnessHealth,
    Ledger,
    Model,
    Org,
    Projection,
    SessionLane,
    StateResources,
    Wakes
  }

  alias Tightbeam.Firehose.{Hub, Publisher}
  alias Tightbeam.GatewayTurnFixture.{AdapterStub, CoordinatorStub}
  alias Tightbeam.Wire.Router

  @health_user "transcript-fixture-user"

  def run do
    Tightbeam.GuardGatewayFixture.run!(fn %{db: db, config: config} ->
      Org.create(db, %{
        session_key: "k1",
        display_name: "Main",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

      {:ok, _hub} = Hub.start_link(name: Hub)

      :ok =
        Hub.register(Hub, self(), %{
          mode: :subscribed,
          db: db,
          user_id: "carla",
          is_admin: false
        })

      {:ok, lane} = GenServer.start_link(GuardSplitDoorbell, self())
      {:ok, adapter} = AdapterStub.start_link({:unique_sessions, self()})
      {:ok, coordinator} = CoordinatorStub.start_link({adapter, self()})
      exact_registry = Tightbeam.ConnRegistry

      {:ok, _ref, nil} =
        ConnRegistry.register(exact_registry, %{
          pid: self(),
          user_id: "carla",
          device_id: "boundaries",
          is_admin: false,
          subscriptions: MapSet.new(["chat"])
        })

      try do
        {Tightbeam.LaneManager, lane_opts} =
          Gateway.children(config) |> Enum.find(&match?({Tightbeam.LaneManager, _}, &1))

        runner = Keyword.fetch!(lane_opts, :runner)

        assert :appended =
                 Gateway.deliver_prompt("k1", "user:carla", "split assistant messages",
                   db: db,
                   conn_registry: exact_registry,
                   lane_manager: lane,
                   device_id: "boundaries",
                   client_message_id: "c_boundaries"
                 )

        :ok =
          Hub.subscribe(Hub, self(), "messages", %{
            "classes" => ["message.created"],
            "sessionKey" => "k1"
          })

        assert {:ok, turn} = Ledger.claim_next(db, "k1", "test")
        echo = Projection.get(db, turn.message_id)
        task = Task.async(fn -> runner.(Map.put(turn, :session_key, "k1")) end)

        try do
          assert_receive {:prompt_started, ^adapter}, 60_000
          send(adapter, :continue_prompt)
          assert {:ok, %{terminal_publish: publish, record_in_txn: record}} = Task.await(task)

          assert :ok =
                   Tightbeam.GatewayTurnFixture.commit_success!(db, turn, record)

          publish.("delivered")

          replies =
            db
            |> Projection.list_after("k1", echo.id, 10)
            |> Enum.filter(&(&1.sender == "tightbeam"))

          assert Enum.map(replies, & &1.content) == ["FIRST", "SECOND"]
          assert Enum.map(replies, & &1.reply_to_message_id) == [echo.id, echo.id]

          assert Enum.map(replies, & &1.reply_to_client_message_id) == [
                   "c_boundaries",
                   "c_boundaries"
                 ]

          assert Enum.map(replies, & &1.seq) == Enum.sort(Enum.map(replies, & &1.seq))

          notices = Enum.map(1..2, fn _ -> receive_notice() end)
          assert Enum.map(notices, & &1["class"]) == ["message.created", "message.created"]
          assert Enum.map(notices, & &1["refs"]["messageId"]) == Enum.map(replies, & &1.id)
          Enum.each(notices, &assert_notice_matches_rest!(&1, db))

          frames = collect_pushes(10, [])

          assert Enum.map(frames, &frame_name/1) == [
                   "message:user",
                   "turn:accepted",
                   "turn:running",
                   "typing:true",
                   "activity:true",
                   "message:assistant",
                   "message:assistant",
                   "turn:delivered",
                   "typing:false",
                   "activity:false"
                 ]

          assert frames
                 |> Enum.filter(&(&1["type"] == "message" and &1["role"] == "assistant"))
                 |> Enum.map(& &1["content"]) == ["FIRST", "SECOND"]

          # Drive a second real Gateway result through a real lane AFTER its
          # ledger row was recovered. Neither messages nor delivered frames
          # may escape the lane's losing terminal CAS.
          parent = self()
          {:ok, registry} = Registry.start_link(keys: :unique, name: Tightbeam.LaneRegistry)
          {:ok, task_sup} = Task.Supervisor.start_link()

          wrapped_runner = fn claimed ->
            result = runner.(claimed)
            send(parent, {:result_waiting, self(), claimed.seq})

            receive do
              :release_result -> result
            end
          end

          assert :appended =
                   Gateway.deliver_prompt("k1", "user:carla", "late assistant result",
                     db: db,
                     conn_registry: exact_registry,
                     lane_manager: lane,
                     client_message_id: "c_recovered_result"
                   )

          late_echo_notice = receive_notice()
          assert late_echo_notice["payload"]["role"] == "user"
          assert late_echo_notice["payload"]["clientMessageId"] == "c_recovered_result"
          assert late_echo_notice["payload"]["content"] =~ "late assistant result"
          assert_notice_matches_rest!(late_echo_notice, db)

          {:ok, session_lane} =
            Tightbeam.SessionLane.start_link(
              session_key: "k1",
              db: db,
              task_sup: task_sup,
              runner: wrapped_runner,
              terminal_publisher: fn row -> send(parent, {:late_terminal, row}) end
            )

          try do
            assert_receive {:prompt_started, ^adapter}, 60_000
            send(adapter, :continue_prompt)
            assert_receive {:result_waiting, worker, seq}, 5_000
            assert [^seq] = Ledger.recover_running(db)
            ref = :sys.get_state(session_lane).task_ref
            send(worker, :release_result)
            assert wait_until(fn -> :sys.get_state(session_lane).task_ref == nil end)
            # A duplicate late completion has no owner after that boundary.
            send(
              session_lane,
              {ref,
               {seq, {:ok, %{terminal_publish: fn _ -> send(parent, :duplicate_terminal) end}}}}
            )

            assert :sys.get_state(session_lane).task_ref == nil

            assert {:ok, [["failed_unknown"]]} =
                     Tightbeam.DB.query(db, "SELECT status FROM turns WHERE seq=?1", [seq])

            refute Enum.any?(
                     Projection.list_after(db, "k1", echo.id, 100),
                     &(&1.role == "assistant" and &1.content == "LATE ASSISTANT RESULT")
                   )

            refute_receive {:late_terminal, _}, 100
            refute_receive :duplicate_terminal, 100

            refute_receive {:push_message, _, _,
                            %{"role" => "assistant", "content" => "LATE ASSISTANT RESULT"}},
                           100

            :sys.get_state(Hub)

            # Session recovery may publish a context-reset message here; only
            # a Firehose notice carrying the late assistant result is forbidden.
            refute_receive {:firehose_notice,
                            %{
                              "class" => "message.created",
                              "payload" => %{
                                "role" => "assistant",
                                "content" => "LATE ASSISTANT RESULT"
                              }
                            }},
                           0
          after
            GenServer.stop(session_lane)
            Supervisor.stop(task_sup)
            Supervisor.stop(registry)
          end
        after
          Task.shutdown(task, :brutal_kill)
        end

        prove_health_redelivery(db, lane, adapter, runner)
      after
        # Unblock a failed controller's adapter before synchronous teardown.
        send(adapter, :continue_prompt)
        GenServer.stop(coordinator)
        GenServer.stop(adapter)
        GenServer.stop(lane)
      end
    end)
  end

  defp prove_health_redelivery(db, door, adapter, runner) do
    assert {:ok, _} = Application.ensure_all_started(:plug)
    :ok = Hub.unsubscribe(Hub, self(), "messages")
    :ok = Hub.unregister(Hub, self())
    %{user_id: @health_user} = Devices.add_user(db, @health_user, false)
    :ok = Hub.register(Hub, self(), %{mode: :subscribed, db: db, user_id: @health_user})

    {:ok, registry} = Registry.start_link(keys: :unique, name: Tightbeam.LaneRegistry)
    {:ok, tasks} = Task.Supervisor.start_link()

    try do
      for mode <- [:assignment, :direct, :cycle, :rearm, :assignment_then_health, :losing_cas] do
        prove_health_case(db, door, adapter, runner, tasks, mode)
      end

      assert_unrelated_ambiguity(db)
      assert_prior_answer_ambiguity(db, adapter, runner, tasks)
    after
      Supervisor.stop(tasks)
      Supervisor.stop(registry)
    end
  end

  defp prove_health_case(db, door, adapter, runner, tasks, mode) do
    key = "transcript-#{mode}"
    harness = if mode == :cycle, do: "codex", else: "claude"
    session = create_session(db, key, harness)

    :ok =
      Hub.subscribe(Hub, self(), key, %{"classes" => ["message.created"], "sessionKey" => key})

    prompt = "HARKLIGHT_RECEIPT_GATEWAY_FIXTURE #{mode}"

    assert :appended =
             Gateway.deliver_prompt(key, "user:#{@health_user}", prompt,
               db: db,
               conn_registry: Tightbeam.ConnRegistry,
               lane_manager: door,
               device_id: "transcript-health-device",
               client_message_id: "source-#{mode}"
             )

    assert {:ok, failed} = Ledger.claim_next(db, key, "source")
    failed = Map.put(failed, :session_key, key)
    source = failed.seq
    message_id = failed.message_id
    assert StateResources.query_message(db, message_id).turn_seq == source

    assert {:ok, post} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, source, "failed", "synthetic terminal error",
                        owner_lease: failed.owner_lease
                      )

               case mode do
                 m when m in [:assignment, :assignment_then_health] ->
                   nil

                 :cycle ->
                   HarnessHealth.observe_turn_failure_in_txn(txn, session, failed, :prompt, %{
                     "code" => -32603,
                     "data" => %{"codexErrorInfo" => "usageLimitExceeded"},
                     "message" => "usage limit reached"
                   })

                 _ ->
                   HarnessHealth.observe_turn_failure_in_txn(
                     txn,
                     session,
                     failed,
                     :prompt,
                     "unclassified test error"
                   )
               end
             end)

    if is_function(post, 0), do: post.()

    retry = authorize(db, mode, key, session, source)

    assert {:ok, turns} =
             DB.query(
               db,
               "SELECT seq,status FROM turns WHERE sessionKey=?1 AND messageId=?2 ORDER BY seq",
               [key, message_id]
             )

    assert hd(turns) == [source, "failed"]
    assert List.last(turns) == [retry, "queued"]
    assert length(turns) == Map.get(%{rearm: 3, assignment_then_health: 4}, mode, 2)

    assert %{turn_seq: ^source} = StateResources.query_message(db, message_id)
    if mode == :rearm, do: assert_indexed_health_page(db, key, message_id)
    receive_health_notice(key, message_id, "user")

    parent = self()

    runner =
      if mode == :losing_cas do
        fn claimed ->
          result = runner.(claimed)
          send(parent, {:health_result_waiting, self(), claimed.seq})

          receive do
            :finish_health_result -> result
          end
        end
      else
        runner
      end

    {:ok, child} =
      SessionLane.start_link(
        session_key: key,
        db: db,
        task_sup: tasks,
        runner: runner,
        on_terminal: fn k, seq -> send(parent, {:proof_terminal, k, seq}) end
      )

    try do
      assert_receive {:prompt_started, ^adapter}, 30_000
      assert_receive {:prompt_content, ^prompt}, 2_000
      send(adapter, :continue_prompt)

      if mode == :losing_cas do
        assert_receive {:health_result_waiting, worker, ^retry}, 10_000
        assert [^retry] = Ledger.recover_running(db)
        send(worker, :finish_health_result)
        assert wait_until(fn -> :sys.get_state(child).task_ref == nil end)

        assert {:ok, [["failed_unknown"]]} =
                 DB.query(db, "SELECT status FROM turns WHERE seq=?1", [retry])

        assert [] == health_replies(db, key, message_id)
      else
        assert_receive {:proof_terminal, ^key, ^retry}, 15_000

        # The lane notifies, then marks the turn published.
        assert wait_until(fn ->
                 match?(
                   {:ok, [["delivered", published]]} when is_integer(published),
                   DB.query(db, "SELECT status,publishedAt FROM turns WHERE seq=?1", [retry])
                 )
               end)

        assert Ledger.claim_next(db, key, "extra") == :none
        assert [reply] = health_replies(db, key, message_id)
        assert reply.content == String.upcase(prompt)
        assert_health_rest(db, session, message_id, reply.id, source)
        assert_notice_matches_rest!(receive_health_notice(key, reply.id, "assistant"), db)
      end

      assert {:ok, [[1]]} =
               DB.query(
                 db,
                 "SELECT COUNT(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='prompt_dispatched'",
                 [retry]
               )

      assert {:ok, []} =
               DB.query(
                 db,
                 "SELECT detail FROM lifecycle_events WHERE kind='turn_finalize_transaction_failed' AND subject=?1",
                 ["#{key}:#{retry}"]
               )

      refute_receive {:firehose_notice,
                      %{
                        "class" => "message.created",
                        "refs" => %{"sessionKey" => ^key},
                        "payload" => %{"role" => "assistant"}
                      }},
                     150
    after
      GenServer.stop(child)
      :ok = Hub.unsubscribe(Hub, self(), key)
    end
  end

  defp health_replies(db, key, message_id) do
    db
    |> Projection.list_after(key, message_id, 30)
    |> Enum.filter(&(&1.role == "assistant" and &1.reply_to_message_id == message_id))
  end

  defp receive_health_notice(key, message_id, role) do
    assert_receive {:firehose_notice,
                    %{
                      "class" => "message.created",
                      "refs" => %{"sessionKey" => ^key, "messageId" => ^message_id},
                      "payload" => %{"role" => ^role}
                    } = notice},
                   5_000

    notice
  end

  defp assert_health_rest(db, session, message_id, reply_id, source) do
    path = "/api/sessions/#{session.session_key}/messages"
    %{"items" => items} = health_rest_get(db, session.cli_token, path <> "?tail=false&limit=10")

    for id <- [message_id, reply_id] do
      assert [item] = Enum.filter(items, &(&1["id"] == id))
      assert item["turnSeq"] == source
      assert %{"item" => ^item} = health_rest_get(db, session.cli_token, "#{path}/#{id}")
    end

    assert Enum.count(items, &(&1["replyToMessageId"] == message_id)) == 1
  end

  defp health_rest_get(db, bearer, path) do
    response =
      Plug.Test.conn(:get, path)
      |> Plug.Conn.put_req_header("authorization", "Bearer " <> bearer)
      |> Router.call(Router.init(db: db, handlers: %{}, cli_token: "fixture-org-token"))

    assert response.status == 200, response.resp_body
    JSON.decode!(response.resp_body)
  end

  defp assert_indexed_health_page(db, key, message_id) do
    parent = self()

    page =
      DB.read_transaction!(db, fn txn ->
        txn =
          DB.Txn.observe_queries(txn, fn {:sql_query, sql, params} ->
            if String.contains?(sql, "ORDER BY m.seq ASC LIMIT ?"),
              do: send(parent, {:health_page_sql, sql, params})
          end)

        StateResources.query_messages_for_session_page(txn, key, {:after, [0]}, 1)
      end)

    assert [%{id: ^message_id}] = page.rows
    assert page.flags.candidate_count == 1
    assert_receive {:health_page_sql, sql, params}, 1_000
    assert {:ok, rows} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, params)
    plan = Enum.map(rows, &List.last/1)

    assert Enum.any?(plan, &(&1 =~ "SEARCH m USING INDEX messages_session")), inspect(plan)

    assert Enum.any?(
             plan,
             &(&1 =~ "SEARCH health USING" and &1 =~ "sessionKey=? AND sourceMessageId=?")
           ),
           inspect(plan)

    assert Enum.any?(plan, &(&1 =~ "SEARCH source USING INDEX notice_source_client_identity")),
           inspect(plan)

    assert Enum.any?(plan, &(&1 =~ "SEARCH refusal USING" and &1 =~ "correlationId=?")),
           inspect(plan)

    refute Enum.any?(
             plan,
             &Regex.match?(~r/^SCAN (m|t|direct|health|original|refusal|turns)\b/, &1)
           ),
           inspect(plan)
  end

  defp assert_unrelated_ambiguity(db) do
    session = create_session(db, "genuine-transcript-ambiguity", "claude")
    {message, first} = enqueue_peer_message(db, session, "unrelated duplicate")

    assert {:ok, turn} = Ledger.claim_next(db, session.session_key, "ambiguity-fixture")
    assert turn.seq == first

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, first, "failed", "fixture",
                        owner_lease: turn.owner_lease
                      )

               Wakes.record_health_redelivery_source_in_txn(txn, first, "unclassified")
             end)

    assert %{turn_seq: ^first} = StateResources.query_message(db, message.id)

    assert {:ok, second} =
             Ledger.enqueue(db, %{
               session_key: session.session_key,
               message_id: message.id,
               origin: "user:#{@health_user}",
               prompt: "another independent attempt"
             })

    assert second > first

    assert_raise ArgumentError, "transcript message resolves to more than one turn", fn ->
      StateResources.query_message(db, message.id)
    end

    assert {:ok, later} = Ledger.claim_next(db, session.session_key, "ambiguity-fixture")
    assert later.seq == second

    # A later failure with matching origin and the same adapter-refusal
    # evidence as a re-arm still has independently enqueued input.
    assert {:ok, _} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, second, "failed", "adapter refused",
                        owner_lease: later.owner_lease
                      )

               HarnessHealth.observe_turn_failure_in_txn(
                 txn,
                 session,
                 Map.put(later, :session_key, session.session_key),
                 :prompt,
                 %{code: "adapter_unavailable"}
               )
             end)

    assert {:ok, [[1]]} =
             DB.query(
               db,
               """
               SELECT (t.createdAt >= h.createdAt)
               FROM turns t JOIN health_redelivery_attempts h ON h.sourceTurnSeq=?1
               JOIN harness_health_observations f ON f.correlationId=?3
               WHERE t.seq=?2 AND h.redeliveryTurnSeq IS NULL AND h.cycleReleaseTurnSeq IS NULL
                 AND f.sessionKey=t.sessionKey AND f.evidenceKind='terminal-failure'
               """,
               [first, second, "harness-turn:#{second}:adapter_unavailable"]
             )

    assert_raise ArgumentError, "transcript message resolves to more than one turn", fn ->
      StateResources.query_message(db, message.id)
    end

    peer = create_session(db, "mismatched-transcript-lineage", "claude")
    {_, foreign} = enqueue_peer_message(db, peer, "foreign source")

    assert {:ok, []} =
             DB.query(
               db,
               "UPDATE health_redelivery_attempts SET sourceTurnSeq=?1 WHERE sourceTurnSeq=?2",
               [foreign, first]
             )

    assert_raise ArgumentError, "transcript message resolves to more than one turn", fn ->
      StateResources.query_message(db, message.id)
    end
  end

  defp assert_prior_answer_ambiguity(db, adapter, runner, tasks) do
    session = create_session(db, "prior-transcript-owner", "claude")
    key = session.session_key

    {message, original} =
      enqueue_peer_message(db, session, "HARKLIGHT_RECEIPT_GATEWAY_FIXTURE prior owner")

    parent = self()

    {:ok, lane} =
      SessionLane.start_link(
        session_key: key,
        db: db,
        task_sup: tasks,
        runner: runner,
        on_terminal: fn k, seq -> send(parent, {:prior_terminal, k, seq}) end
      )

    try do
      assert_receive {:prompt_started, ^adapter}, 30_000
      send(adapter, :continue_prompt)
      assert_receive {:prior_terminal, ^key, ^original}, 15_000
    after
      GenServer.stop(lane)
    end

    assert [reply] = health_replies(db, key, message.id)
    assert %{turn_seq: ^original} = StateResources.query_message(db, reply.id)

    assert {:ok, independent} =
             Ledger.enqueue(db, %{
               session_key: key,
               message_id: message.id,
               origin: "user:other",
               prompt: "independent later input"
             })

    assert independent > original

    for id <- [message.id, reply.id] do
      assert_raise ArgumentError, "transcript message resolves to more than one turn", fn ->
        StateResources.query_message(db, id)
      end
    end

    assert {:ok, turn} = Ledger.claim_next(db, key, "independent-attempt")
    assert turn.seq == independent

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, independent, "failed", "fixture",
                        owner_lease: turn.owner_lease
                      )

               Wakes.record_health_redelivery_source_in_txn(txn, independent, "unclassified")
             end)

    assert {:ok, [[^independent, nil, nil]]} =
             DB.query(
               db,
               "SELECT sourceTurnSeq,redeliveryTurnSeq,cycleReleaseTurnSeq FROM health_redelivery_attempts WHERE sessionKey=?1",
               [key]
             )

    for id <- [message.id, reply.id] do
      assert_raise ArgumentError, "transcript message resolves to more than one turn", fn ->
        StateResources.query_message(db, id)
      end
    end
  end

  defp assignment_attempt(db, id, source, key) do
    assert {:ok, {:appended, retry, attempt}} =
             Ledger.repair_terminal(db, source, id, key, "process:fixture")

    assert {:ok, {:duplicate, ^retry, ^attempt}} =
             Ledger.repair_terminal(db, source, id, key, "process:fixture")

    retry
  end

  defp fail_repair(db, key, session, attempt, preserve_for_health?) do
    assert {:ok, turn} = Ledger.claim_next(db, key, "repair-source")
    assert attempt == turn.seq

    assert {:ok, _} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, attempt, "failed", "synthetic",
                        owner_lease: turn.owner_lease
                      )

               if preserve_for_health? do
                 HarnessHealth.observe_turn_failure_in_txn(
                   txn,
                   session,
                   Map.put(turn, :session_key, key),
                   :prompt,
                   "unclassified test error"
                 )
               end
             end)
  end

  defp restore_from_peer(db, peer, text) do
    {message, seq} = enqueue_peer_message(db, peer, text)
    assert {:ok, turn} = Ledger.claim_next(db, peer.session_key, "peer")
    assert turn.seq == seq

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, seq, "delivered", nil,
                        owner_lease: turn.owner_lease
                      )

               HarnessHealth.resolve_normal_turn_in_txn(txn, peer, turn)
             end)

    assert %{turn_seq: ^seq} = StateResources.query_message(db, message.id)
    {seq, turn}
  end

  defp enqueue_peer_message(db, peer, text) do
    origin = "user:#{@health_user}"

    assert {:appended, message} =
             Projection.append(db, %{
               session_key: peer.session_key,
               role: "user",
               sender: origin,
               content: text
             })

    assert {:ok, seq} =
             Ledger.enqueue(db, %{
               session_key: peer.session_key,
               message_id: message.id,
               origin: origin,
               prompt: text
             })

    {message, seq}
  end

  defp create_session(db, key, harness) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: @health_user,
      origin: "user:#{@health_user}",
      archetype: "default",
      host: "testhost",
      harness: harness,
      provider: if(harness == "codex", do: "openai", else: "anthropic"),
      model: Model.new(if(harness == "codex", do: "gpt-5.6-sol", else: "fable"))
    })

    Org.get(db, key)
  end

  defp authorize(db, :assignment, key, _, source) do
    id = "asg_synthetic_transcript_#{key}"

    {:ok, []} =
      DB.query(
        db,
        "INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider) VALUES (?1,'fixture',?2,?3,1,'open','claude','anthropic')",
        [id, key, @health_user]
      )

    {:ok, []} = DB.query(db, "UPDATE turns SET assignmentId=?1 WHERE seq=?2", [id, source])
    assignment_attempt(db, id, source, "repair-key")
  end

  defp authorize(db, :assignment_then_health, key, session, source) do
    first = authorize(db, :assignment, key, session, source)
    assignment = "asg_synthetic_transcript_#{key}"
    fail_repair(db, key, session, first, false)
    second = assignment_attempt(db, assignment, first, "second-repair-key")
    fail_repair(db, key, session, second, true)
    authorize(db, :mixed_direct, key, session, second)
  end

  defp authorize(db, mode, key, session, source)
       when mode in [:direct, :rearm, :mixed_direct, :losing_cas] do
    peer = create_session(db, "healthy-peer-#{mode}", "claude")
    {restore, t} = restore_from_peer(db, peer, "successful source peer")

    assert {:ok, [[^restore, retry, nil]]} =
             DB.query(
               db,
               "SELECT restorationTurnSeq,redeliveryTurnSeq,cycleReleaseTurnSeq FROM health_redelivery_attempts WHERE sourceTurnSeq=?1",
               [source]
             )

    assert {:ok, 0} =
             DB.transaction(db, &Wakes.redeliver_pending_health_intents_in_txn(&1, peer, t))

    if mode == :rearm do
      assert {:ok, refused} = Ledger.claim_next(db, key, "refused-adapter")
      assert refused.seq == retry

      assert {:ok, _} =
               DB.transaction(db, fn txn ->
                 assert Ledger.finish_in_txn(txn, refused.seq, "failed", "adapter refused",
                          owner_lease: refused.owner_lease
                        )

                 HarnessHealth.observe_turn_failure_in_txn(
                   txn,
                   session,
                   Map.put(refused, :session_key, key),
                   :prompt,
                   %{code: "adapter_unavailable"}
                 )
               end)

      assert {:ok, [[^source, nil, nil]]} =
               DB.query(
                 db,
                 "SELECT sourceTurnSeq,redeliveryTurnSeq,restorationTurnSeq FROM health_redelivery_attempts WHERE sourceTurnSeq=?1",
                 [source]
               )

      assert %{turn_seq: ^source} = StateResources.query_message(db, refused.message_id)

      {r2, _} = restore_from_peer(db, peer, "successful re-arm peer")

      assert {:ok, [[^source, ^r2, later]]} =
               DB.query(
                 db,
                 "SELECT sourceTurnSeq,restorationTurnSeq,redeliveryTurnSeq FROM health_redelivery_attempts WHERE sourceTurnSeq=?1",
                 [source]
               )

      assert later > retry
      later
    else
      retry
    end
  end

  defp authorize(db, :cycle, _, _, source) do
    assert {:ok, [[incident]]} =
             DB.query(
               db,
               "SELECT incidentId FROM harness_health_observations WHERE correlationId=?1",
               ["harness-turn:#{source}:rate-limit-dead"]
             )

    assert {:ok, %{"routesComplete" => true, "routes" => [route]}} =
             DB.transaction(
               db,
               &Tightbeam.RowReactions.Snapshot.harness_health_hold(&1, incident)
             )

    cycle = "synthetic-verified-cycle"
    now = System.system_time(:millisecond)
    rkey = Tightbeam.HarnessHealth.RecoveryCheck.route_key(route)
    # Synthetic probe result; exercise the actual success/eligibility and redelivery writers.
    {:ok, []} =
      DB.query(
        db,
        """
        INSERT INTO harness_health_recovery_checks(holdId,cycleId,routeKey,routeJson,harness,host,sharedAccount,model,startedAt,finishedAt,outcome,errorExcerpt,eventId,org)
        VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?9,'succeeded',NULL,'synthetic-probe-result',?10)
        """,
        [
          incident,
          cycle,
          rkey,
          JSON.encode!(route),
          route["harness"],
          route["host"],
          route["sharedAccount"],
          route["model"],
          now,
          @health_user
        ]
      )

    assert {:ok, {:resolved, _, correlation}} =
             DB.transaction(
               db,
               &HarnessHealth.resolve_recovery_cycle_in_txn(&1, incident, cycle, now)
             )

    assert :ok = Wakes.redeliver_cycle_release(db, correlation, "codex", "testhost")
    assert :ok = Wakes.redeliver_cycle_release(db, correlation, "codex", "testhost")

    assert {:ok, [[nil, retry, ^correlation]]} =
             DB.query(
               db,
               "SELECT redeliveryTurnSeq,cycleReleaseTurnSeq,cycleReleaseCorrelation FROM health_redelivery_attempts WHERE sourceTurnSeq=?1",
               [source]
             )

    retry
  end

  defp wait_until(fun, remaining \\ 500) do
    cond do
      fun.() ->
        true

      remaining == 0 ->
        false

      true ->
        Process.sleep(10)
        wait_until(fun, remaining - 1)
    end
  end

  defp collect_pushes(0, acc), do: Enum.reverse(acc)

  defp collect_pushes(n, acc) do
    receive do
      {:push, payload} -> collect_pushes(n - 1, [payload | acc])
      {:push_message, _key, _seq, payload} -> collect_pushes(n - 1, [payload | acc])
      {:ensure_lane, _key} -> collect_pushes(n, acc)
    after
      1_000 -> flunk("timed out collecting golden frames")
    end
  end

  defp frame_name(%{"type" => "message", "role" => role}), do: "message:#{role}"

  defp frame_name(%{
         "type" => "event",
         "event" => "prompt_turn_state",
         "payload" => %{"state" => state}
       }),
       do: "turn:#{state}"

  defp frame_name(%{"type" => "typing", "active" => active}), do: "typing:#{active}"

  defp frame_name(%{
         "type" => "event",
         "event" => "activity",
         "payload" => %{"isActive" => active}
       }),
       do: "activity:#{active}"

  defp frame_name(%{"type" => "ack"}), do: "ack"

  defp receive_notice do
    assert_receive {:firehose_notice, notice}, 60_000
    Hub.delivered(Hub, self())
    notice
  end

  defp assert_notice_matches_rest!(notice, db) do
    item =
      db
      |> StateResources.query_message(notice["payload"]["id"])
      |> StateResources.message()

    assert notice["payload"] == item
    item_bytes = StateResources.encode_item("transcript messages", item)
    wire_notice = Publisher.encode_wire_notice(notice)
    assert String.contains?(wire_notice, "\"payload\":" <> item_bytes)
  end
end

GuardSplitMessages.run()
IO.puts("guarded-gateway-split-messages: ok")
