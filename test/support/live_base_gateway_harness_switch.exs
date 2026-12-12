defmodule GuardHarnessSwitchDoorbell do
  use GenServer
  def init(parent), do: {:ok, parent}

  def handle_call({:ensure_lane_quiet, key}, _from, parent) do
    send(parent, {:ensure_lane_quiet, key})
    {:reply, :ok, parent}
  end

  def handle_call({:ensure_lane, key}, _from, parent) do
    send(parent, {:ensure_lane, key})
    {:reply, :ok, parent}
  end
end

defmodule GuardHarnessSwitchAdapter do
  use GenServer
  alias Tightbeam.Model

  def init(parent), do: {:ok, %{parent: parent, models: %{}, next: 1, fail?: false}}

  def handle_cast(:fail_next_prompt, state), do: {:noreply, %{state | fail?: true}}

  def handle_call({:new_candidate_session, %Model{} = model, _cwd, _mcp, _guidance}, _, state) do
    sid = "switch-fixture-#{state.next}"

    {:reply, {:ok, sid},
     %{state | models: Map.put(state.models, sid, model), next: state.next + 1}}
  end

  def handle_call({:apply_model, sid, model, :infinity}, _, state),
    do: {:reply, :ok, %{state | models: Map.replace!(state.models, sid, model)}}

  def handle_call({:current_model, sid}, _, state),
    do: {:reply, Map.fetch(state.models, sid), state}

  def handle_call({:knows_session?, sid}, _, state),
    do: {:reply, Map.has_key?(state.models, sid), state}

  def handle_call({:current_model_label, _sid}, _, state), do: {:reply, nil, state}
  def handle_call({:fast_status, _sid}, _, state), do: {:reply, {:error, :unsupported}, state}

  def handle_call({:close_session, sid, _opts}, _, state),
    do: {:reply, :ok, %{state | models: Map.delete(state.models, sid)}}

  def handle_call({:prompt, sid, payload, opts}, _, state) do
    :ok = Keyword.fetch!(opts, :trace_dispatch).(4242)
    send(state.parent, {:adapter_input, sid, payload})

    result =
      if state.fail?,
        do: {:error, %{"message" => "for testing only: prompt failed"}},
        else: {:ok, %{text: "fixture answer", stop_reason: "end_turn"}}

    {:reply, result, %{state | fail?: false}}
  end
end

defmodule GuardHarnessSwitch do
  import ExUnit.Assertions

  alias Tightbeam.{
    Assets,
    ConnRegistry,
    DB,
    EventLog,
    Gateway,
    HarnessHealth,
    Ledger,
    Model,
    ModelCatalog,
    Org,
    Projection,
    Wakes
  }

  alias Tightbeam.GatewayTurnFixture.{AdapterStub, CoordinatorStub}

  @opt_out_user "switch-fixture-user"

  def run do
    Tightbeam.GuardGatewayFixture.run!(fn %{base: base, db: db, config: config} ->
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

      prepare_harness!(base, Tightbeam.Harness.Codex, "auth.json")
      {:ok, lane_registry} = Registry.start_link(keys: :unique, name: Tightbeam.LaneRegistry)
      {:ok, tasks} = Task.Supervisor.start_link(name: Tightbeam.TurnTaskSupervisor)
      {:ok, lane} = GenServer.start_link(GuardHarnessSwitchDoorbell, self())
      # Existing synthetic adapter serves the replacement and subsequent turn without a provider.
      {:ok, adapter} = AdapterStub.start_link(self())
      {:ok, coordinator} = CoordinatorStub.start_link({adapter, self()})

      {:ok, catalog} =
        ModelCatalog.start_link(
          base_dir: base,
          db: db,
          hosts: fn -> %{} end,
          credential_status: fn _ -> flunk("unexpected credential probe") end,
          credential_kind: fn _ -> flunk("unexpected credential-kind probe") end,
          sh: fn _ -> flunk("unexpected catalog shell") end,
          claude_fetch: fn _, _ -> flunk("unexpected catalog fetch") end
        )

      try do
        # Synthetic catalog truth only; no credentials or provider are consulted.
        Tightbeam.GuardGatewayFixture.seed_catalog!(catalog, fn state ->
          now = state.now.()

          cache = %{
            entries: [
              %{
                family: "gpt-5.6-sol",
                context: nil,
                display_name: "GPT",
                name: "GPT",
                efforts: ["medium"],
                max_input_tokens: 200_000,
                capabilities: %{},
                provider: :openai
              }
            ],
            derived_at: now,
            attempted_at: now,
            reason: nil,
            refreshing: true
          }

          %{
            state
            | hosts: fn -> %{"testhost" => %{base_dir: base, ssh: nil}} end,
              entries: %{
                {"testhost", "codex"} => cache,
                {"testhost", "claude"} => %{
                  cache
                  | entries: [
                      %{hd(cache.entries) | family: "claude-sonnet-5", provider: :anthropic}
                    ]
                }
              }
          }
        end)

        exact_registry = Tightbeam.ConnRegistry

        for device <- ["d1"] do
          {:ok, _ref, nil} =
            ConnRegistry.register(exact_registry, %{
              pid: self(),
              user_id: "carla",
              device_id: device,
              is_admin: false,
              subscriptions: MapSet.new(["chat"])
            })
        end

        config = %{
          config
          | default_harness: :claude,
            default_model: Model.new("claude-fable-5"),
            port: 0
        }

        config =
          Map.merge(config, %{
            conn_registry: exact_registry,
            lane_manager: lane,
            credential_status: fn _ -> :onboarded end,
            credential_kind: fn _ -> :subscription end,
            patch_adapter: fn _, _ -> :ok end
          })

        {Tightbeam.LaneManager, lane_opts} =
          Gateway.children(config) |> Enum.find(&match?({Tightbeam.LaneManager, _}, &1))

        runner = Keyword.fetch!(lane_opts, :runner)

        {:ok, session_lane} =
          Tightbeam.SessionLane.start_link(
            session_key: "k1",
            db: db,
            task_sup: tasks,
            runner: runner,
            # prove/7 owns the claim and terminal commit explicitly.
            settlement_reservation: make_ref()
          )

        try do
          prove(base, db, lane, exact_registry, runner, config, adapter)
        after
          GenServer.stop(session_lane)
        end

        GenServer.stop(coordinator)
        prove_opt_out(base, db, config, tasks)
      after
        send(adapter, :continue_prompt)
        Supervisor.stop(tasks)
        Supervisor.stop(lane_registry)
        GenServer.stop(catalog)
        if Process.alive?(coordinator), do: GenServer.stop(coordinator)
        GenServer.stop(adapter)
        GenServer.stop(lane)
      end
    end)
  end

  defp prove(base, db, lane, exact_registry, runner, config, adapter) do
    local_host = Tightbeam.Placement.local_host_name()

    assert %{
             ok: true,
             harness: "codex",
             model: nil,
             effort: nil,
             requested: %{model: "gpt-5.6-sol", effort: "medium"},
             running_status: "not reported by codex"
           } =
             Gateway.handlers(config)["tune"].(%{
               origin: "user:carla",
               session_key: "k1",
               params: %{
                 setting: "set_harness",
                 harness: "codex",
                 model: "gpt-5.6-sol",
                 effort: "medium"
               }
             })

    assert %{harness: "codex", provider: "openai", model: model} = Org.get(db, "k1")
    assert model == Model.new("gpt-5.6-sol", effort: "medium")

    home = Tightbeam.Homes.home_path(base, local_host, :codex)

    assert JSON.decode!(File.read!(Path.join([home, ".tightbeam", "manifest"])))["harness"] ==
             "codex"

    assert :appended =
             Gateway.deliver_prompt("k1", "user:carla", "next turn",
               db: db,
               conn_registry: exact_registry,
               lane_manager: lane,
               device_id: "d1",
               client_message_id: "after-harness-switch"
             )

    assert {:ok, turn} = Ledger.claim_next(db, "k1", "test")
    task = Task.async(fn -> runner.(Map.put(turn, :session_key, "k1")) end)

    try do
      assert_receive {:adapter_key, {:codex, "shared", ^local_host}}, 1_000
      assert_receive {:new_session_mcp_servers, _mcp_servers}, 60_000
      assert_receive {:prompt_started, ^adapter}, 60_000

      send(adapter, :continue_prompt)
      assert {:ok, %{terminal_publish: publish, record_in_txn: record}} = Task.await(task)
      assert :ok = Tightbeam.GatewayTurnFixture.commit_success!(db, turn, record)
      publish.("delivered")

      assert %{harness_session_id: "harness-1", harness: "codex"} =
               Org.current_pointer(db, "k1")
    after
      Task.shutdown(task, :brutal_kill)
    end
  end

  defp prove_opt_out(base, db, config, tasks) do
    prepare_harness!(base, Tightbeam.Harness.Claude, ".credentials.json")

    assert {:ok, []} =
             DB.query(db, "INSERT INTO users (userId,isAdmin,createdAt) VALUES (?1,0,1)", [
               @opt_out_user
             ])

    {:ok, adapter} = GenServer.start_link(GuardHarnessSwitchAdapter, self())
    {:ok, coordinator} = CoordinatorStub.start_link(adapter)
    on = Map.put(config, :harness_switch_context_enabled, true)
    off = Map.put(config, :harness_switch_context_enabled, false)
    run_on = runner(on)
    run_off = runner(off)

    try do
      with_pending_handoff(db, on, tasks, "bound-retry", fn key, source, destination ->
        asset = Assets.put(db, base, @opt_out_user, "image/png", "proof.png", "image")
        first = enqueue(db, key, "first input", [attachment(asset)])
        unchanged_cutoff = Org.get(db, key).cleared_through_seq

        GenServer.cast(adapter, :fail_next_prompt)
        {first_seq, exact_payload} = run_turn(db, key, destination, first, run_off, "failed")
        assert [%{text: text}, %{type: "image", data: image}] = exact_payload
        assert text =~ "retained source history"
        assert text =~ "first input"
        assert image == Base.encode64("image")
        assert Org.get(db, key).cleared_through_seq == unchanged_cutoff
        assert Projection.get(db, source.id).content == "retained source history"

        assert %{code: "session_config_commit_failed"} =
                 swap(off, key, "claude", fn _txn -> raise "rollback after superseding" end)

        assert Org.current_pointer(db, key).harness_session_id == destination
        assert Org.get(db, key).cleared_through_seq == unchanged_cutoff
        assert {:ok, [["bound", first_seq, stored]]} = handoff(db, key)
        assert JSON.decode!(stored) |> Enum.at(1) |> Map.fetch!("data") == image

        # An authorized retry uses the already-bound bytes even if the current
        # attachment materializer would supply different bytes.
        File.write!(Assets.file_path(base, asset.asset_id), "other")
        retry(db, key, first_seq, first.id, "same-destination")
        assert {_, ^exact_payload} = run_turn(db, key, destination, first, run_off, "delivered")

        fresh = enqueue(db, key, "new input")
        assert {_, "new input"} = run_turn(db, key, destination, fresh, run_on, "delivered")
        assert_ledger(db, key, first.id, ["failed", "delivered"])
        assert_ledger(db, key, fresh.id, ["delivered"])
        assert Ledger.claim_next(db, key, "unexpected") == :none
      end)

      for shape <- [:pending, :bound] do
        with_pending_handoff(db, on, tasks, "stale-#{shape}", fn key, source, destination ->
          asset = Assets.put(db, base, @opt_out_user, "image/png", "proof.png", "image")
          message = enqueue(db, key, "queued input", [attachment(asset)])

          expected_statuses =
            case shape do
              :pending ->
                ["delivered"]

              :bound ->
                GenServer.cast(adapter, :fail_next_prompt)

                {seq, [text, %{type: "image"}]} =
                  run_turn(db, key, destination, message, run_on, "failed")

                assert text.text =~ "retained source history"
                retry(db, key, seq, message.id, "after-swap")
                File.write!(Assets.file_path(base, asset.asset_id), "other")
                ["failed", "delivered"]
            end

          before = Org.get(db, key).cleared_through_seq
          assert %{ok: true, conversation_handoff: "session_guidance"} = swap(off, key, "claude")
          after_off = Org.get(db, key).cleared_through_seq
          assert after_off > before

          assert Enum.any?(
                   Projection.list_after(db, key, nil, 50, after_off),
                   &(&1.id == message.id)
                 )

          assert Projection.get(db, source.id).content == "retained source history"
          assert {:ok, [["superseded", _, _]]} = handoff(db, key)

          # Recreate the predecessor's persisted state. Its off switch left
          # pending/bound status untouched, including after returning to Codex.
          legacy_state = Atom.to_string(shape)

          if shape == :bound do
            assert %{ok: true} = swap(off, key, "codex")
            assert Org.current_pointer(db, key).harness_session_id != destination
          end

          assert {:ok, []} =
                   DB.query(
                     db,
                     "UPDATE harness_switch_contexts SET state=?1 WHERE sessionKey=?2",
                     [
                       legacy_state,
                       key
                     ]
                   )

          current_destination = Org.current_pointer(db, key).harness_session_id

          {_, [text, %{data: actual}]} =
            run_turn(db, key, current_destination, message, run_on, "delivered")

          assert text.text =~ "queued input"
          refute text.text =~ "retained source history"
          assert actual == Base.encode64(if shape == :pending, do: "image", else: "other")

          assert_ledger(db, key, message.id, expected_statuses)
          assert Ledger.claim_next(db, key, "unexpected") == :none
        end)
      end

      for {writer, timing} <- [
            {:direct, :before_capture},
            {:direct, :after_capture},
            {:cycle, :after_capture},
            {:direct, :same_generation}
          ] do
        with_pending_handoff(db, on, tasks, "health-#{writer}-#{timing}", fn key, _, codex ->
          asset = Assets.put(db, base, @opt_out_user, "image/png", "proof.png", "image")
          message = enqueue(db, key, "REVIEW-HEALTH-MARKER", [attachment(asset)])
          GenServer.cast(adapter, :fail_next_prompt)
          {failed, source_payload} = run_turn(db, key, codex, message, run_on, "failed")
          assert [%{text: source_text}, %{data: source_image}] = source_payload
          assert source_text =~ "## Historical working context"
          assert source_image == Base.encode64("image")

          correlation = record_health_source(db, key, failed, writer)

          requeue = fn ->
            case writer do
              :direct ->
                with_pending_handoff(db, on, tasks, "peer-#{timing}", fn peer, _, peer_codex ->
                  healthy = enqueue(db, peer, "successful peer turn on source route")
                  {restored, _} = run_turn(db, peer, peer_codex, healthy, run_on, "delivered")
                  restored
                end)

              :cycle ->
                assert :ok = Wakes.redeliver_cycle_release(db, correlation, "codex", "testhost")
                assert :ok = Wakes.redeliver_cycle_release(db, correlation, "codex", "testhost")
                nil
            end
          end

          restored = if timing == :after_capture, do: nil, else: requeue.()

          if timing != :same_generation do
            assert %{ok: true, conversation_handoff: "first_turn"} = swap(on, key, "claude")

            assert {:ok, [[processed, pending]]} =
                     DB.query(
                       db,
                       """
                       SELECT processedMessageIds,pendingMessageIds FROM harness_switch_contexts
                       WHERE sessionKey=?1 AND state='pending'
                       """,
                       [key]
                     )

            assert message.id in JSON.decode!(processed) == (timing == :after_capture)
            assert message.id in JSON.decode!(pending) == (timing == :before_capture)
          end

          restored = if timing == :after_capture, do: requeue.(), else: restored

          assert {:ok, [[^restored, direct, cycle, ^correlation]]} =
                   DB.query(
                     db,
                     """
                     SELECT restorationTurnSeq,redeliveryTurnSeq,cycleReleaseTurnSeq,cycleReleaseCorrelation
                     FROM health_redelivery_attempts
                     WHERE sessionKey=?1 AND sourceMessageId=?2 AND sourceTurnSeq=?3
                     """,
                     [key, message.id, failed]
                   )

          attempt =
            case writer do
              :direct ->
                assert is_integer(direct) and is_nil(cycle)
                direct

              :cycle ->
                assert is_integer(cycle) and is_nil(direct)
                cycle
            end

          assert {:ok, [[0]]} =
                   DB.query(db, "SELECT COUNT(*) FROM turn_repair_attempts WHERE attemptSeq=?1", [
                     attempt
                   ])

          destination = Org.current_pointer(db, key).harness_session_id
          File.write!(Assets.file_path(base, asset.asset_id), "other")
          GenServer.cast(adapter, :fail_next_prompt)

          # A controlled refusal verifies dispatch independently of the success-commit report.
          {^attempt, [%{text: text}, %{type: "image", data: image}] = payload} =
            run_turn(db, key, destination, message, run_off, "failed")

          assert_dispatched(db, attempt)
          assert_ledger(db, key, message.id, ["failed", "failed"])
          assert Ledger.claim_next(db, key, "unexpected") == :none
          assert length(Regex.scan(~r/REVIEW-HEALTH-MARKER/, text)) == 1
          assert text =~ ~s(attachment 1 "proof.png")
          assert text =~ "included inline."

          if timing == :same_generation do
            assert destination == codex
            assert payload == source_payload
          else
            assert destination != codex
            refute text =~ "## Historical working context"
            assert image == Base.encode64("other")
          end

          later = enqueue(db, key, "ordinary after health redelivery")
          {_, later_payload} = run_turn(db, key, destination, later, run_on, "delivered")
          assert later_payload =~ "ordinary after health redelivery"
          refute later_payload =~ "## Historical working context"
          refute later_payload =~ "REVIEW-HEALTH-MARKER"
          assert_ledger(db, key, later.id, ["delivered"])
          assert Ledger.claim_next(db, key, "unexpected") == :none

          if timing != :same_generation do
            assert {:ok, [["superseded", nil, nil]]} =
                     DB.query(
                       db,
                       """
                       SELECT state,boundTurnSeq,boundPrompt FROM harness_switch_contexts
                       WHERE sessionKey=?1 AND destinationHarness='claude'
                       """,
                       [key]
                     )
          end
        end)
      end

      for scenario <- [:repair_first, :away_and_back, :legacy_overlap] do
        with_pending_handoff(db, on, tasks, "enabled-#{scenario}", fn key, _source, destination ->
          asset = Assets.put(db, base, @opt_out_user, "image/png", "proof.png", "image")
          message = enqueue(db, key, "UNIQUE-REPAIR-INPUT", [attachment(asset)])
          GenServer.cast(adapter, :fail_next_prompt)

          {source_seq, [%{text: first_text}, %{data: first_image}]} =
            run_turn(db, key, destination, message, run_on, "failed")

          assert first_text =~ "## Historical working context"
          assert first_image == Base.encode64("image")

          # In the legacy-overlap case an ordinary input is first in the queue.
          earlier = if scenario == :legacy_overlap, do: enqueue(db, key, "ordinary first input")
          retry(db, key, source_seq, message.id, "enabled-cross-repair")
          before = Org.get(db, key).cleared_through_seq
          assert %{ok: true, conversation_handoff: "first_turn"} = swap(on, key, "claude")

          if scenario == :away_and_back do
            assert %{ok: true, conversation_handoff: "first_turn"} = swap(on, key, "codex")
          end

          current_destination = Org.current_pointer(db, key).harness_session_id
          assert current_destination != destination
          assert Org.get(db, key).cleared_through_seq == before

          assert {:ok, [[context_id, processed, pending]]} =
                   DB.query(
                     db,
                     """
                     SELECT contextId,processedMessageIds,pendingMessageIds
                     FROM harness_switch_contexts WHERE sessionKey=?1 AND state='pending'
                     """,
                     [key]
                   )

          processed_ids = JSON.decode!(processed)
          refute message.id in processed_ids
          assert message.id in JSON.decode!(pending)

          if earlier do
            legacy_ids = JSON.encode!(processed_ids ++ [message.id])

            assert {:ok, []} =
                     DB.query(
                       db,
                       """
                       UPDATE harness_switch_contexts
                       SET processedMessageIds=?1,processedWindowCount=processedWindowCount+1
                       WHERE contextId=?2
                       """,
                       [legacy_ids, context_id]
                     )

            {_, earlier_payload} =
              run_turn(db, key, current_destination, earlier, run_off, "delivered")

            assert earlier_payload =~ "## Historical working context"
            assert earlier_payload =~ "ordinary first input"
            assert earlier_payload =~ "retained source history"
            refute earlier_payload =~ "UNIQUE-REPAIR-INPUT"

            assert {:ok, [[^legacy_ids, "bound"]]} =
                     DB.query(
                       db,
                       "SELECT processedMessageIds,state FROM harness_switch_contexts WHERE contextId=?1",
                       [context_id]
                     )

            assert_ledger(db, key, earlier.id, ["delivered"])
          end

          File.write!(Assets.file_path(base, asset.asset_id), "other")

          {repair_seq, [%{text: repair_text}, %{type: "image", data: repair_image}]} =
            run_turn(db, key, current_destination, message, run_off, "delivered")

          assert_ledger(db, key, message.id, ["failed", "delivered"])
          assert Ledger.claim_next(db, key, "unexpected") == :none
          assert length(Regex.scan(~r/UNIQUE-REPAIR-INPUT/, repair_text)) == 1
          refute repair_text =~ "## Historical working context"
          assert repair_image == Base.encode64("other")
          assert_dispatched(db, repair_seq)

          later = enqueue(db, key, "ordinary later input")
          {_, later_payload} = run_turn(db, key, current_destination, later, run_on, "delivered")
          assert later_payload =~ "ordinary later input"
          refute later_payload =~ "## Historical working context"
          refute later_payload =~ "UNIQUE-REPAIR-INPUT"
          assert_ledger(db, key, later.id, ["delivered"])
          assert Ledger.claim_next(db, key, "unexpected") == :none

          if is_nil(earlier) do
            assert {:ok, [["superseded", nil, nil]]} =
                     DB.query(
                       db,
                       """
                       SELECT state,boundTurnSeq,boundPrompt FROM harness_switch_contexts
                       WHERE contextId=?1
                       """,
                       [context_id]
                     )
          end
        end)
      end

      with_pending_handoff(db, on, tasks, "old-dispatched-failed", fn key, _source, destination ->
        # Recreate a predecessor that bypassed its pending handoff at dispatch.
        assert {:ok, []} =
                 DB.query(
                   db,
                   "UPDATE harness_switch_contexts SET state='superseded' WHERE sessionKey=?1",
                   [key]
                 )

        message = enqueue(db, key, "old attempt")
        GenServer.cast(adapter, :fail_next_prompt)
        {seq, "old attempt"} = run_turn(db, key, destination, message, run_off, "failed")
        assert_dispatched(db, seq)

        assert {:ok, []} =
                 DB.query(
                   db,
                   "UPDATE harness_switch_contexts SET state='pending' WHERE sessionKey=?1",
                   [key]
                 )

        later = enqueue(db, key, "ordinary after failed dispatch")

        assert {_, "ordinary after failed dispatch"} =
                 run_turn(db, key, destination, later, run_off, "delivered")

        assert {:ok, [["superseded", nil, nil]]} = handoff(db, key)
      end)

      with_pending_handoff(db, on, tasks, "consumed-pending", fn key, _source, destination ->
        first = enqueue(db, key, "already dispatched by the predecessor")
        assert {:ok, dispatched} = Ledger.claim_next(db, key, "predecessor")
        assert dispatched.message_id == first.id

        assert :ok =
                 Ledger.finish(db, dispatched.seq, "delivered", nil,
                   owner_lease: dispatched.owner_lease
                 )

        assert {:ok, [["pending", nil, nil]]} = handoff(db, key)
        fresh = enqueue(db, key, "later input")
        assert {_, "later input"} = run_turn(db, key, destination, fresh, run_on, "delivered")
        assert {:ok, [["superseded", nil, nil]]} = handoff(db, key)
        assert_ledger(db, key, first.id, ["delivered"])
        assert_ledger(db, key, fresh.id, ["delivered"])
      end)
    after
      GenServer.stop(coordinator)
      GenServer.stop(adapter)
    end
  end

  defp record_health_source(db, _key, failed, :direct) do
    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               Wakes.record_health_redelivery_source_in_txn(txn, failed, "unclassified")
             end)

    nil
  end

  defp record_health_source(db, key, failed, :cycle) do
    failure = %{
      correlation_id: "harness-turn:#{failed}:rate-limit-dead",
      harness: "codex",
      host: "testhost",
      failure_class: "rate-limit-dead",
      evidence_kind: "authoritative-provider",
      session_key: key,
      assignment_id: nil,
      observed_at: System.system_time(:millisecond),
      cause: "fixture source failure",
      principal: "process:fixture"
    }

    # Seed resolved cycle evidence. The production enqueue still writes the attempt.
    assert {:ok, correlation} =
             DB.transaction(db, fn txn ->
               :ok = Wakes.record_health_redelivery_source_in_txn(txn, failed, "rate-limit-dead")
               assert {:opened, incident} = HarnessHealth.observe_in_txn(txn, failure)
               correlation = "harness-health-check-cycle:#{incident.id}:fixture"

               assert 1 =
                        Wakes.mark_cycle_release_health_intents_in_txn(
                          txn,
                          incident.id,
                          "rate-limit-dead",
                          correlation
                        )

               assert {:resolved, _} =
                        HarnessHealth.resolve_in_txn(txn, %{
                          failure
                          | correlation_id: correlation,
                            cause: "fixture recovery",
                            observed_at: failure.observed_at + 1
                        })

               correlation
             end)

    correlation
  end

  defp runner(config) do
    {Tightbeam.LaneManager, opts} =
      Gateway.children(config) |> List.keyfind(Tightbeam.LaneManager, 0)

    Keyword.fetch!(opts, :runner)
  end

  defp with_pending_handoff(db, config, tasks, key, verify) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      owner_user_id: @opt_out_user,
      origin: "user:#{@opt_out_user}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("claude-sonnet-5")
    })

    source = enqueue(db, key, "retained source history")
    assert {:ok, prior} = Ledger.claim_next(db, key, "source")
    assert prior.message_id == source.id
    assert :ok = Ledger.finish(db, prior.seq, "delivered", nil, owner_lease: prior.owner_lease)

    {:ok, lane} =
      Tightbeam.SessionLane.start_link(
        session_key: key,
        db: db,
        task_sup: tasks,
        runner: fn _turn -> flunk("reserved lane must not claim") end,
        settlement_reservation: make_ref()
      )

    try do
      assert %{ok: true, conversation_handoff: "first_turn"} = swap(config, key, "codex")
      assert {:ok, [["pending", nil, nil]]} = handoff(db, key)
      assert Enum.any?(Projection.list_after(db, key, nil, 20, 0), &(&1.id == source.id))
      verify.(key, source, Org.current_pointer(db, key).harness_session_id)
    after
      GenServer.stop(lane)
    end
  end

  defp swap(config, key, harness, interlock \\ nil) do
    model = if harness == "codex", do: "gpt-5.6-sol", else: "claude-sonnet-5"

    Gateway.handlers(config)["tune"].(%{
      origin: "user:#{@opt_out_user}",
      session_key: key,
      on_swap_interlock: interlock,
      params: %{setting: "set_harness", harness: harness, model: model}
    })
  end

  defp attachment(asset) do
    %{
      "assetId" => asset.asset_id,
      "filename" => asset.filename,
      "mimeType" => asset.mime_type,
      "size" => asset.size
    }
  end

  defp enqueue(db, key, content, attachments \\ []) do
    {:appended, message} =
      Projection.append(db, %{
        session_key: key,
        role: "user",
        sender: "user:#{@opt_out_user}",
        content: content,
        attachments: attachments
      })

    assert {:ok, _} =
             Ledger.enqueue(db, %{
               session_key: key,
               message_id: message.id,
               origin: "user:#{@opt_out_user}",
               prompt: content
             })

    message
  end

  defp run_turn(db, key, sid, message, runner, status) do
    assert {:ok, turn} = Ledger.claim_next(db, key, "adapter-fixture")
    assert turn.message_id == message.id
    result = runner.(Map.put(turn, :session_key, key))
    assert_receive {:adapter_input, ^sid, payload}, 1_000

    case status do
      "failed" ->
        assert {:error, _} = result

        assert :ok =
                 Ledger.finish(db, turn.seq, status, "fixture failure",
                   owner_lease: turn.owner_lease
                 )

      "delivered" ->
        assert {:ok, %{record_in_txn: record}} = result
        assert :ok = Tightbeam.GatewayTurnFixture.commit_success!(db, turn, record)
    end

    {turn.seq, payload}
  end

  defp retry(db, key, seq, message_id, repair_key) do
    assignment = "asg_fixture_#{key}"

    assert {:ok, []} =
             DB.query(
               db,
               """
               INSERT INTO assignments
                 (id,subject,holderKey,openedByUser,openedAt,state,holderHarness,holderProvider)
               VALUES (?1,'fixture',?2,?3,1,'open','codex','openai')
               """,
               [assignment, key, @opt_out_user]
             )

    assert {:ok, []} =
             DB.query(db, "UPDATE turns SET assignmentId=?1 WHERE seq=?2", [assignment, seq])

    assert {:ok, {:appended, attempt, id}} =
             Ledger.repair_terminal(db, seq, assignment, repair_key, "process:fixture")

    assert {:ok, {:duplicate, ^attempt, ^id}} =
             Ledger.repair_terminal(db, seq, assignment, repair_key, "process:fixture")

    assert {:ok, [[^message_id]]} =
             DB.query(db, "SELECT messageId FROM turns WHERE seq=?1", [attempt])
  end

  defp handoff(db, key) do
    DB.query(
      db,
      "SELECT state,boundTurnSeq,boundPrompt FROM harness_switch_contexts WHERE sessionKey=?1",
      [key]
    )
  end

  defp assert_dispatched(db, seq) do
    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='prompt_dispatched'",
               [seq]
             )
  end

  defp assert_ledger(db, key, message_id, statuses) do
    assert DB.query(
             db,
             "SELECT status FROM turns WHERE sessionKey=?1 AND messageId=?2 ORDER BY seq",
             [key, message_id]
           ) == {:ok, Enum.map(statuses, &[&1])}
  end

  defp prepare_harness!(base, harness, credential_file) do
    %{input: %{profile: profile}} =
      Enum.find(
        harness.conformance_vectors()["ensure_adapter"],
        &(&1.case == "local_present")
      )

    package =
      Path.join(base, "adapters/node_modules/@agentclientprotocol/#{profile.adapter_package}")

    bundle = Path.join([package, "dist", profile.adapter_bundle])
    binary = Path.join(base, "adapters/node_modules/.bin/#{profile.adapter_bin}")
    File.mkdir_p!(Path.dirname(bundle))
    File.mkdir_p!(Path.dirname(binary))

    File.write!(
      Path.join(package, "package.json"),
      JSON.encode!(%{"version" => profile.adapter_version})
    )

    File.write!(bundle, profile.patched)
    File.write!(binary, "#!/bin/sh\necho forbidden >> \"$GUARD_TRIPWIRE\"\nexit 64\n")
    File.chmod!(binary, 0o755)
    home = Tightbeam.Homes.home_path(base, "testhost", harness.id())
    File.mkdir_p!(home)
    File.write!(Path.join(home, credential_file), "test-token")
    File.chmod!(Path.join(home, credential_file), 0o600)
  end
end

GuardHarnessSwitch.run()
IO.puts("guarded-gateway-harness-switch: ok")
