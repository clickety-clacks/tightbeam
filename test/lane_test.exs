defmodule Tightbeam.LaneTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{
    DB,
    EventLog,
    Gateway,
    HarnessHealth,
    HarnessProcess,
    LaneManager,
    Ledger,
    Org,
    Placement,
    Projection,
    Schema,
    SessionLane
  }

  defmodule PauseClaimOnceDB do
    use GenServer

    def start_link({db, test}), do: GenServer.start_link(__MODULE__, {db, test})
    def init(state), do: {:ok, state}

    def handle_call(
          {:transaction_then, _prepare, _after_commit, [rollback_receipt: true]} = request,
          _from,
          {db, test}
        )
        when is_pid(test) do
      # The candidate read has committed. Let a separate caller change the
      # queue on the real writer before forwarding the claim transaction.
      send(test, {:claim_paused, self()})

      receive do
        :continue_claim -> {:reply, GenServer.call(db, request, :infinity), {db, nil}}
      after
        5_000 -> raise "test did not release the claim transaction"
      end
    end

    def handle_call(request, _from, {db, _test} = state),
      do: {:reply, GenServer.call(db, request, :infinity), state}
  end

  defmodule BusyClaimOnceDB do
    use GenServer
    def start_link({db, parent}), do: GenServer.start_link(__MODULE__, {db, parent})
    def init({db, parent}), do: {:ok, %{db: db, parent: parent, busy: true}}

    def handle_call(
          {:transaction_then, _prepare, _after, [rollback_receipt: true]},
          _from,
          %{busy: true} = state
        ) do
      send(state.parent, :claim_contended)

      {:reply, {:error, %DB.NotStarted{reason: %DB.Error{message: "database is locked"}}},
       %{state | busy: false}}
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, :infinity), state}
  end

  defmodule PublicationReadRefusalDB do
    use GenServer

    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, %{db: db, refuse: nil, notify: nil}}

    # Refuse the publication reread of one turn only, and tell the caller each
    # time it is refused.
    def handle_call({:refuse, seq}, {caller, _tag}, state),
      do: {:reply, :ok, %{state | refuse: seq, notify: caller}}

    def handle_call(
          {:query, "SELECT publishedAt FROM turns WHERE seq=?1", [seq]},
          _from,
          %{refuse: seq} = state
        ) do
      send(state.notify, {:publication_reread_refused, seq})
      {:reply, {:error, %DB.Overloaded{}}, state}
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, :infinity), state}
  end

  defmodule UnconfirmedLaneClaimDB do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    def init(opts) do
      {:ok,
       %{
         db: Keyword.fetch!(opts, :db),
         mode: Keyword.fetch!(opts, :mode),
         phase: Keyword.get(opts, :phase, :claim)
       }}
    end

    def handle_call(:phase, _from, state), do: {:reply, state.phase, state}

    # Commit the first claim, then fail its transaction before the lane hears
    # that it committed: the lane must reconcile a claim it never ran. In
    # `:lose_recovery_reply` mode the recovery that follows commits, and its
    # caller is answered with an error instead of the result. Starting in
    # phase `:recovery` loses the first recovery's reply with no claim.
    #
    # A transaction sent without options arrives as a three-element request.
    # The recovery is one, so both shapes are intercepted.
    def handle_call({:transaction_then, prepare, after_commit}, from, state),
      do: handle_call({:transaction_then, prepare, after_commit, []}, from, state)

    def handle_call(
          {:transaction_then, prepare, after_commit, opts},
          _from,
          %{phase: phase} = state
        )
        when phase in [:claim, :recovery] do
      proxy = self()

      recovered? = fn txn ->
        DB.Txn.q(txn, "SELECT count(*) FROM turns WHERE status='failed_unknown'") != [[0]]
      end

      injected = fn txn ->
        recovered_before? = phase == :recovery and recovered?.(txn)
        result = prepare.(txn)

        case phase do
          :claim ->
            if DB.Txn.q(txn, "SELECT count(*) FROM turn_lifecycle_events WHERE kind='claimed'") !=
                 [[0]] do
              DB.Txn.q(txn, "COMMIT")
              send(proxy, {:injected, :claim})
              raise "deterministic unconfirmed claim outcome"
            end

          # Only the transaction that itself ends the turn is the recovery; a
          # later one that merely finds the turn ended keeps its reply.
          :recovery ->
            if not recovered_before? and recovered?.(txn),
              do: send(proxy, {:injected, :recovery})
        end

        result
      end

      reply =
        GenServer.call(state.db, {:transaction_then, injected, after_commit, opts}, :infinity)

      receive do
        {:injected, :claim} ->
          next = if state.mode == :lose_recovery_reply, do: :recovery, else: :done
          {:reply, reply, %{state | phase: next}}

        {:injected, :recovery} ->
          {:reply, {:error, %RuntimeError{message: "reply lost after commit"}},
           %{state | phase: :reply_lost}}
      after
        0 -> {:reply, reply, state}
      end
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, :infinity), state}
  end

  defmodule ManagerDiagnostics do
    def log(%{msg: {:string, message}, meta: %{mfa: {LaneManager, _, _}}}, %{
          config: %{test: test}
        }) do
      send(test, {:manager_diagnostic, IO.chardata_to_string(message)})
    end

    def log(_event, _config), do: :ok
  end

  defmodule FailedStatusReadDB do
    use GenServer

    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, db}

    def handle_call({:query, "SELECT status FROM turns WHERE seq=?1", [_seq]}, _from, db) do
      {:reply, {:error, %DB.Error{message: "database disk image is malformed"}}, db}
    end

    def handle_call(request, _from, db),
      do: {:reply, GenServer.call(db, request, :infinity), db}
  end

  # Refuses its first `fail` repairs, then repairs; reports each call, its
  # options and its time.
  defmodule FlakyRepairLane do
    use GenServer, restart: :temporary

    def start_link({test, fail, hold}), do: GenServer.start_link(__MODULE__, {test, fail, hold})
    def start_link({test, fail}), do: start_link({test, fail, nil})
    def start_link(test), do: start_link({test, 1, nil})

    def init({test, fail, hold}) do
      {:ok, _} = Registry.register(Tightbeam.LaneRegistry, "k1", nil)
      {:ok, %{test: test, fail: fail, hold: hold, held: nil, calls: 0}}
    end

    def handle_call({:repair, _detect, opts}, from, state) do
      calls = state.calls + 1
      send(state.test, {:repair_call, calls, System.monotonic_time(:millisecond)})
      send(state.test, {:repair_opts, calls, opts})
      reply = if calls <= state.fail, do: {:error, :transient_repair_refusal}, else: {:ok, []}

      # The `hold`th call stays in flight until the test releases it.
      if calls == state.hold do
        send(state.test, {:repair_held, calls, opts})
        {:noreply, %{state | calls: calls, held: {from, reply}}}
      else
        {:reply, reply, %{state | calls: calls}}
      end
    end

    def handle_info(:release, %{held: {from, reply}} = state) do
      GenServer.reply(from, reply)
      {:noreply, %{state | held: nil}}
    end
  end

  # Fails (by default refuses, before it begins) the first per-row recovery
  # transaction that follows a running-turn recovery read; reports it.
  defmodule RecoveryRefusalDB do
    use GenServer
    def start_link({db, test}), do: start_link({db, test, %DB.Overloaded{}})
    def start_link({db, test, error}), do: GenServer.start_link(__MODULE__, {db, test, error})

    def init({db, test, error}),
      do: {:ok, %{db: db, test: test, error: error, armed: nil, used: false}}

    # Arms on the recovery's running-rows read and refuses that same caller's
    # next transaction, which is the per-turn recovery. The transaction comes
    # without options when follow-up data rows are off.
    def handle_call({:query, sql, _params} = request, {caller, _}, state) do
      reply = GenServer.call(state.db, request, :infinity)

      armed =
        if state.armed == nil and not state.used and match?({:ok, [_ | _]}, reply) and
             String.starts_with?(
               sql,
               "SELECT seq, sessionKey FROM turns WHERE status = 'running'"
             ),
           do: caller,
           else: state.armed

      {:reply, reply, %{state | armed: armed}}
    end

    def handle_call({:transaction_then, prepare, after_commit}, from, state),
      do: handle_call({:transaction_then, prepare, after_commit, []}, from, state)

    # :rollback runs the recovery and then rolls it back inside the transaction.
    def handle_call(
          {:transaction_then, prepare, after_commit, opts},
          {caller, _},
          %{armed: caller} = state
        )
        when is_list(opts) and is_pid(caller) do
      send(state.test, :recovery_refused)
      state = %{state | armed: nil, used: true}

      case state.error do
        :rollback ->
          rolled_back = fn txn ->
            _ = prepare.(txn)
            raise "forced recovery rollback"
          end

          {:reply, forward(state.db, rolled_back, after_commit, opts), state}

        error ->
          {:reply, {:error, error}, state}
      end
    end

    def handle_call({:transaction_then, prepare, after_commit, opts}, _from, state),
      do: {:reply, forward(state.db, prepare, after_commit, opts), state}

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, :infinity), state}

    defp forward(db, prepare, after_commit, []),
      do: GenServer.call(db, {:transaction_then, prepare, after_commit}, :infinity)

    defp forward(db, prepare, after_commit, opts),
      do: GenServer.call(db, {:transaction_then, prepare, after_commit, opts}, :infinity)
  end

  defmodule FailingRepairLane do
    use GenServer, restart: :temporary

    def start_link(test), do: GenServer.start_link(__MODULE__, test)

    def init(test) do
      {:ok, _} = Registry.register(Tightbeam.LaneRegistry, "k1", nil)
      {:ok, test}
    end

    def handle_call({:repair, true, _opts}, _from, test) do
      send(test, :scheduled_lane_repair)
      GenServer.call(:missing_repair_dependency, {:repair, "private-repair-argument"}, :infinity)
    end
  end

  setup do
    db = :"db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})
    :ok = Schema.ensure_all(db)

    :ok =
      DB.execute(db, """
      INSERT INTO sessions
        (sessionKey,displayName,ownerUserId,origin,spawnedBy,archetype,
         harness,provider,model,thinkingLevel,host,createdAt,updatedAt)
      VALUES
        ('k1','K1','t','user:t','k1','default','claude','anthropic',
         'claude-sonnet-5','medium','testhost',1,1),
        ('k2','K2','t','user:t','k1','default','claude','anthropic',
         'claude-sonnet-5','medium','testhost',2,2);
      """)

    reg = start_supervised!({Registry, keys: :unique, name: Tightbeam.LaneRegistry})

    task_sup =
      start_supervised!({Task.Supervisor, name: :"tsup_#{System.unique_integer([:positive])}"})

    lane_sup =
      start_supervised!(
        {DynamicSupervisor,
         strategy: :one_for_one, name: :"lsup_#{System.unique_integer([:positive])}"}
      )

    %{db: db, reg: reg, task_sup: task_sup, lane_sup: lane_sup}
  end

  test "unreadable holds stay visible and stale resume cannot consume a successor", ctx do
    first = enqueue!(ctx.db, "k1", "held")
    second = enqueue!(ctx.db, "k1", "successor")

    {:ok, _} =
      DB.query(ctx.db, "UPDATE turns SET error='claim-refused/v1:{unreadable' WHERE seq=?1", [
        first
      ])

    parent = self()

    lane =
      start_supervised!(
        {SessionLane,
         session_key: "k1",
         db: ctx.db,
         task_sup: ctx.task_sup,
         runner: fn turn ->
           send(parent, {:unreadable_runner, turn.seq})
           {:ok, %{text: "done"}}
         end}
      )

    assert %{readable: false, seq: ^first, reason: reason} =
             GenServer.call(lane, :diagnostic_snapshot).claimFailure

    assert reason =~ "unreadable"
    for _ <- 1..10, do: SessionLane.nudge("k1")
    assert {:error, _} = SessionLane.retry_claim("k1", nil, first)
    assert Process.alive?(lane)
    refute_received {:unreadable_runner, _}

    assert {:ok, true} =
             DB.transaction(
               ctx.db,
               &Ledger.cancel_queued_in_txn(&1, first, "fixture cancellation")
             )

    assert {:error, _} = SessionLane.retry_claim("k1", nil, first)
    refute_received {:unreadable_runner, _}
    SessionLane.nudge("k1")
    assert_receive {:unreadable_runner, ^second}, 1_000
  end

  test "reconciled absent claim effects remain held across lane recreation", ctx do
    first = enqueue!(ctx.db, "k1", "uncertain rollback")
    parent = self()

    proxy =
      start_supervised!(
        {Tightbeam.ClaimRefusalDB, db: ctx.db, session_key: "k1", mode: :uncertain_queued}
      )

    opts = [
      session_key: "k1",
      db: proxy,
      task_sup: ctx.task_sup,
      runner: fn turn ->
        send(parent, {:reconciled_runner, turn.seq})
        {:ok, %{text: "done"}}
      end
    ]

    lane = start_supervised!({SessionLane, opts})

    assert %{seq: ^first, readable: true} =
             hold = GenServer.call(lane, :diagnostic_snapshot).claimFailure

    refute_received {:reconciled_runner, _}
    :ok = stop_supervised(SessionLane)
    replacement = start_supervised!({SessionLane, opts})
    assert GenServer.call(replacement, :diagnostic_snapshot).claimFailure == hold
    :ok = GenServer.call(proxy, {:mode, :clear})
    assert {:ok, ^first} = SessionLane.retry_claim("k1", nil, first)
    assert_receive {:reconciled_runner, ^first}, 1_000
    refute_receive {:reconciled_runner, _}
  end

  test "a committed uncertain claim enters normal owned-turn reconciliation without dispatch",
       ctx do
    seq = enqueue!(ctx.db, "k1", "uncertain commit")
    parent = self()

    proxy =
      start_supervised!(
        {Tightbeam.ClaimRefusalDB, db: ctx.db, session_key: "k1", mode: :uncertain_committed}
      )

    lane =
      start_supervised!(
        {SessionLane,
         session_key: "k1",
         db: proxy,
         task_sup: ctx.task_sup,
         runner: fn _ ->
           send(parent, :unexpected_uncertain_dispatch)
           {:ok, %{text: "wrong"}}
         end}
      )

    _ = GenServer.call(lane, :diagnostic_snapshot)

    assert {:ok, [["failed_unknown", reason]]} =
             DB.query(ctx.db, "SELECT status,error FROM turns WHERE seq=?1", [seq])

    assert reason =~ "unconfirmed commit"
    refute_received :unexpected_uncertain_dispatch
    assert Process.alive?(lane)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='claimed'",
               [seq]
             )
  end

  test "a committed uncertain claim hands its recovered terminal to the lane manager", ctx do
    seq = enqueue!(ctx.db, "k1", "uncertain commit handoff")
    manager = :"lane_manager_#{System.unique_integer([:positive])}"
    Process.register(self(), manager)

    proxy =
      start_supervised!(
        {Tightbeam.ClaimRefusalDB, db: ctx.db, session_key: "k1", mode: :uncertain_committed}
      )

    lane =
      start_supervised!(
        {SessionLane,
         session_key: "k1",
         db: proxy,
         task_sup: ctx.task_sup,
         lane_manager: manager,
         runner: fn _ -> flunk("an uncertain claim must not dispatch") end}
      )

    _ = GenServer.call(lane, :diagnostic_snapshot)

    assert {:ok, [["failed_unknown"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    # The manager's {:publish_terminals, _} path is the one the drain and
    # unclaimable tests drive to all four effects.
    assert_receive {:"$gen_cast", {:publish_terminals, [^seq]}}
  end

  test "a transient claim refusal leaves no hold and the next nudge proceeds", ctx do
    seq = enqueue!(ctx.db, "k1", "after contention")
    parent = self()
    proxy = start_supervised!({BusyClaimOnceDB, {ctx.db, parent}})

    lane =
      start_supervised!(
        {SessionLane,
         session_key: "k1",
         db: proxy,
         task_sup: ctx.task_sup,
         runner: fn turn ->
           send(parent, {:claimed_after_contention, turn.seq})
           {:ok, %{text: "done"}}
         end}
      )

    assert_receive :claim_contended
    assert is_nil(GenServer.call(lane, :diagnostic_snapshot).claimFailure)

    assert {:ok, [["queued", nil]]} =
             DB.query(ctx.db, "SELECT status,error FROM turns WHERE seq=?1", [seq])

    refute_received {:claimed_after_contention, _}
    SessionLane.nudge("k1")
    assert_receive {:claimed_after_contention, ^seq}, 1_000
    assert Process.alive?(lane)
  end

  test "a head queued after the candidate read is different from an empty queue", %{db: db} do
    assert :none = Ledger.claim_next(db, "k1", "test")

    proxy = start_supervised!({PauseClaimOnceDB, {db, self()}})
    claim = Task.async(fn -> Ledger.claim_next(proxy, "k1", "test") end)

    assert_receive {:claim_paused, ^proxy}, 1_000
    seq = enqueue!(db, "k1", "new head")
    send(proxy, :continue_claim)

    assert :claim_head_changed = Task.await(claim)
    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(db, "k1", "test")
  end

  test "the lane drains the original successors when the expected head is canceled", ctx do
    head = enqueue!(ctx.db, "k1", "head to cancel")
    first = enqueue!(ctx.db, "k1", "first successor")
    second = enqueue!(ctx.db, "k1", "second successor")
    parent = self()
    proxy = start_supervised!({PauseClaimOnceDB, {ctx.db, parent}})

    start_supervised!(
      {SessionLane,
       session_key: "k1",
       db: proxy,
       task_sup: ctx.task_sup,
       runner: fn turn ->
         send(parent, {:ran_turn, turn.seq})
         {:ok, %{text: "done"}}
       end,
       on_terminal: fn _session, seq -> send(parent, {:ended_turn, seq}) end}
    )

    assert_receive {:claim_paused, ^proxy}, 1_000

    assert {:ok, true} =
             DB.transaction(
               ctx.db,
               &Ledger.cancel_queued_in_txn(&1, head, "fixture cancellation")
             )

    send(proxy, :continue_claim)

    # The isolated lane gets its initial nudge and the normal runner results.
    # There is no lane manager, second nudge or new turn to restart the drain.
    assert_receive {:ran_turn, seq}, 1_000
    assert seq == first
    assert_receive {:ended_turn, ^first}, 1_000
    assert_receive {:ran_turn, seq}, 1_000
    assert seq == second
    assert_receive {:ended_turn, ^second}, 1_000
    refute_received {:ran_turn, _}
    assert :none = Ledger.claim_next(ctx.db, "k1", "test")
  end

  test "an unavailable lane supervisor refuses ensure without taking down the manager", ctx do
    manager =
      start_supervised!(
        {LaneManager,
         name: :claim_missing_supervisor_manager,
         db: ctx.db,
         lane_sup: :claim_missing_supervisor,
         task_sup: ctx.task_sup,
         runner: fn _ -> flunk("must not dispatch without a lane") end}
      )

    assert {:error, :lane_supervisor_unavailable} = LaneManager.ensure_lane(manager, "k1")
    assert {:error, :lane_supervisor_unavailable} = LaneManager.ensure_lane_quiet(manager, "k1")
    assert {:error, :reservation_lost} = LaneManager.ensure_settlement_lane(manager, "k1")
    assert Process.alive?(manager)
    assert :ok = LaneManager.reconcile(manager)
  end

  test "durable changes wait for the terminal result and precede the next prompt", ctx do
    parent = self()
    first = enqueue!(ctx.db, "k1", "first")

    runner = fn turn ->
      send(parent, {:running_change_test, turn.prompt, self()})

      receive do
        :finish -> {:ok, %{text: turn.prompt}}
      end
    end

    before_turn = fn key ->
      for {id, _request} <- Tightbeam.RuntimeChanges.pending(ctx.db, key) do
        {:ok, [[status]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [first])
        send(parent, {:applied_change_test, status})
        Tightbeam.RuntimeChanges.finish(ctx.db, id, %{ok: true})
      end

      :ok
    end

    start_supervised!(
      {SessionLane,
       session_key: "k1",
       db: ctx.db,
       task_sup: ctx.task_sup,
       runner: runner,
       before_turn: before_turn}
    )

    assert_receive {:running_change_test, "first", worker}, 1_000

    accepted =
      SessionLane.change_at_boundary(
        "k1",
        fn -> flunk("must not replace a running runtime") end,
        fn -> Tightbeam.RuntimeChanges.enqueue(ctx.db, "k1", %{harness: "codex"}) end
      )

    assert %{ok: true, applies: "after_turn", change_id: id} = accepted
    assert [{^id, %{"harness" => "codex"}}] = Tightbeam.RuntimeChanges.pending(ctx.db, "k1")
    refute_received {:applied_change_test, _}

    enqueue!(ctx.db, "k1", "second")
    send(worker, :finish)
    assert_receive {:applied_change_test, "delivered"}, 1_000
    assert_receive {:running_change_test, "second", next_worker}, 1_000
    assert Tightbeam.RuntimeChanges.pending(ctx.db, "k1") == []
    send(next_worker, :finish)
  end

  test "a change that fails inside the lane leaves the lane and its running turn alive", ctx do
    parent = self()
    seq = enqueue!(ctx.db, "k1", "first")

    runner = fn turn ->
      send(parent, {:failing_change_turn, turn.prompt, self()})

      receive do
        :finish -> {:ok, %{text: turn.prompt}}
      end
    end

    lane =
      start_supervised!(
        {SessionLane, session_key: "k1", db: ctx.db, task_sup: ctx.task_sup, runner: runner}
      )

    assert_receive {:failing_change_turn, "first", worker}, 1_000

    # A configuration callback whose own call exits, as an adapter call that
    # times out does, reaches the caller that supplied it.
    assert {:deliberate_change_exit, _} =
             catch_exit(
               SessionLane.change_at_boundary(
                 "k1",
                 fn -> flunk("must not apply while the turn is running") end,
                 fn -> exit({:deliberate_change_exit, :timeout}) end
               )
             )

    assert Process.alive?(lane)
    assert [{^lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")

    send(worker, :finish)

    assert eventually(fn ->
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq]) ==
               {:ok, [["delivered"]]}
           end)
  end

  test "a rolled-back runtime swap leaves its accepted change pending", %{db: db} do
    %{change_id: id} = Tightbeam.RuntimeChanges.enqueue(db, "k1", %{harness: "codex"})

    assert {:error, _} =
             DB.transaction(db, fn txn ->
               Tightbeam.RuntimeChanges.finish_in_txn(txn, id, %{ok: true})
               raise "swap did not commit"
             end)

    assert [{^id, _}] = Tightbeam.RuntimeChanges.pending(db, "k1")
    assert "k1" in Tightbeam.RuntimeChanges.pending_sessions(db)
  end

  test "boot discovers accepted changes even without another queued prompt", ctx do
    parent = self()
    %{change_id: id} = Tightbeam.RuntimeChanges.enqueue(ctx.db, "k1", %{harness: "codex"})

    start_supervised!(
      {LaneManager,
       name: :runtime_change_boot_manager,
       db: ctx.db,
       lane_sup: ctx.lane_sup,
       task_sup: ctx.task_sup,
       runner: fn _ -> flunk("a handoff must not replay a prompt") end,
       before_turn: fn key ->
         for {request_id, _} <- Tightbeam.RuntimeChanges.pending(ctx.db, key) do
           Tightbeam.RuntimeChanges.finish(ctx.db, request_id, %{ok: true})
           send(parent, {:recovered_change, request_id})
         end

         :ok
       end}
    )

    assert_receive {:recovered_change, ^id}, 1_000
    assert Tightbeam.RuntimeChanges.pending_sessions(ctx.db) == []
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT count(*) FROM turns WHERE sessionKey='k1'")
  end

  # Start a manager whose lane claims through the injecting proxy, with an
  # unrelated owed terminal for another session written after its startup
  # pass. Returns the reconciled turn, the unrelated one and the proxy.
  defp reconcile_unconfirmed_claim(ctx, mode) do
    proxy = start_supervised!({UnconfirmedLaneClaimDB, db: ctx.db, mode: mode})
    start_supervised!({LaneManager, Keyword.put(ctx.manager_opts, :db, proxy)})

    :ok =
      DB.execute(ctx.db, """
      INSERT INTO turns (sessionKey,messageId,origin,prompt,createdAt,status,endedAt)
      VALUES ('k2','m_unrelated_owed','user:t','unrelated owed turn',1,'delivered',2)
      """)

    {:ok, [[other]]} =
      DB.query(ctx.db, "SELECT seq FROM turns WHERE messageId='m_unrelated_owed'")

    seq = enqueue!(ctx.db, "k1", "uncertain claim")
    :ok = LaneManager.ensure_lane(LaneManager, "k1")
    {seq, other, proxy}
  end

  defp published_at(db, seq) do
    {:ok, [[published_at]]} = DB.query(db, "SELECT publishedAt FROM turns WHERE seq=?1", [seq])
    published_at
  end

  defp enqueue!(db, sk, prompt) do
    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: sk,
        message_id: "m_#{System.unique_integer([:positive])}",
        origin: "user:t",
        prompt: prompt
      })

    seq
  end

  # runner that records execution order into an Agent and echoes uppercased
  defp recording_runner(agent) do
    fn turn ->
      Agent.update(agent, &[turn.prompt | &1])
      {:ok, %{text: String.upcase(turn.prompt)}}
    end
  end

  test "idle recovery workers do no database work on a short interval", ctx do
    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         name: :idle_lane_manager,
         runner: fn _ -> {:ok, %{text: "done"}} end}
      )

    sweeper =
      start_supervised!(
        {Tightbeam.Productions.BubbleSweeper, db: ctx.db, name: :idle_bubble_sweeper}
      )

    assert eventually(fn -> :sys.get_state(manager).park_recovery == nil end)
    :sys.get_state(sweeper)
    db_pid = GenServer.whereis(ctx.db)
    :sys.get_state(:sys.get_state(ctx.db).retry)
    :erlang.trace(db_pid, true, [:receive])
    refute_receive {:trace, ^db_pid, :receive, {:"$gen_call", _, _}}, 5_200
    :erlang.trace(db_pid, false, [:receive])
  end

  test "normal-turn success releases the shared rate-limit fence without restarting lanes", ctx do
    key = {:claude, "shared", "testhost"}
    at = System.system_time(:millisecond)

    assert {:opened, incident} =
             HarnessHealth.observe(ctx.db, %{
               correlation_id: "rate-fence-open",
               harness: "claude",
               host: "testhost",
               failure_class: "rate-limit-dead",
               evidence_kind: "authoritative-provider",
               session_key: "k1",
               assignment_id: nil,
               observed_at: at,
               cause: "provider rate limit",
               principal: "process:tightbeam"
             })

    assert HarnessProcess.parked?(ctx.db, key)
    parent = self()

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         name: :rate_recovery_lane_manager,
         runner: fn turn ->
           send(parent, {:recovered_rate_turn, turn.seq})
           {:ok, %{text: "done"}}
         end}
      )

    assert eventually(fn -> :sys.get_state(manager).park_recovery == nil end)
    seq = enqueue!(ctx.db, "k1", "held by quota")
    assert :ok = LaneManager.ensure_lane(manager, "k1")
    [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")
    :sys.get_state(lane)
    assert {:ok, [["queued"]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert :ok = LaneManager.reconcile(manager)
    assert eventually(fn -> :sys.get_state(manager).park_recovery == nil end)
    assert HarnessProcess.parked?(ctx.db, key)
    refute_receive {:recovered_rate_turn, _}, 100

    resolution = %{
      correlation_id: "concurrent-normal-turn-success",
      harness: "claude",
      host: "testhost",
      failure_class: "rate-limit-dead",
      session_key: "k2",
      assignment_id: nil,
      observed_at: at + 1,
      cause: "normal turn delivered",
      principal: "process:tightbeam"
    }

    assert {:resolved, resolved} = HarnessHealth.resolve(ctx.db, resolution)
    assert resolved.id == incident.id
    refute HarnessProcess.parked?(ctx.db, key)
    assert {:duplicate, _} = HarnessHealth.resolve(ctx.db, resolution)
    send(manager, :tick)
    assert_receive {:recovered_rate_turn, ^seq}, 5_000
    assert Process.alive?(manager)
    assert [{^lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")
    assert HarnessHealth.get(ctx.db, incident.id).state == "resolved"
  end

  test "lanes report turn changes and the slow check repairs a lost doorbell", ctx do
    parent = self()

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         name: :event_lane_manager,
         runner: fn turn ->
           send(parent, {:event_turn, turn.seq, self()})
           receive do: (:finish -> {:ok, %{text: "done"}})
         end}
      )

    assert :sys.get_state(manager).interval >= 180_000
    :ok = LaneManager.ensure_lane(manager, "k1")
    assert eventually(fn -> map_size(:sys.get_state(manager).lanes) == 1 end)
    seq = enqueue!(ctx.db, "k1", "event")
    SessionLane.nudge("k1")
    assert_receive {:event_turn, ^seq, task}, 2_000

    assert eventually(fn ->
             Enum.any?(:sys.get_state(manager).lanes, fn {_, {_, _, current}} ->
               current == seq
             end)
           end)

    before = Tightbeam.SchedulerMisses.count()
    send(manager, :tick)
    :sys.get_state(manager)
    assert Tightbeam.SchedulerMisses.count() == before
    send(task, :finish)

    assert eventually(fn ->
             Enum.all?(:sys.get_state(manager).lanes, fn {_, {_, _, current}} ->
               current == nil
             end)
           end)

    missed = enqueue!(ctx.db, "k1", "missed")
    before = Tightbeam.SchedulerMisses.count()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(manager, :tick)
        assert_receive {:event_turn, ^missed, task}, 2_000
        send(task, :finish)
        assert eventually(fn -> map_size(:sys.get_state(manager).reaping) == 0 end)
      end)

    assert log =~ "loop=lane record=k1"
    assert Tightbeam.SchedulerMisses.count() >= before + 1

    assert {:ok, _lane, _token} = LaneManager.ensure_settlement_lane(manager, "k2")
    enqueue!(ctx.db, "k2", "reserved")
    before = Tightbeam.SchedulerMisses.count()
    send(manager, :tick)
    :sys.get_state(manager)
    assert eventually(fn -> map_size(:sys.get_state(manager).reaping) == 0 end)
    assert Tightbeam.SchedulerMisses.count() == before
  end

  test "the scheduled pass leaves an unpublished terminal to startup and explicit reconcile",
       ctx do
    parent = self()

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         name: :publication_grace_manager,
         runner: fn _ -> {:ok, %{text: "done"}} end,
         terminal_publisher: fn row -> send(parent, {:published_terminal, row.seq}) end}
      )

    :sys.get_state(manager)
    seq = enqueue!(ctx.db, "k1", "terminal")
    {:ok, turn} = Ledger.claim_next(ctx.db, "k1", "testhost")
    # A terminal committed outside any lane or handoff, long ago.
    :ok = Ledger.finish(ctx.db, seq, "delivered", nil, owner_lease: turn.owner_lease)

    DB.query(ctx.db, "UPDATE turns SET endedAt=?1 WHERE seq=?2", [
      System.system_time(:millisecond) - 11_000,
      seq
    ])

    before = Tightbeam.SchedulerMisses.count()
    send(manager, :tick)
    :sys.get_state(manager)
    refute_receive {:published_terminal, ^seq}, 200
    assert published_at(ctx.db, seq) == nil
    assert Tightbeam.SchedulerMisses.count() == before

    :ok = LaneManager.reconcile(manager)
    assert_receive {:published_terminal, ^seq}
    assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)
    assert Tightbeam.SchedulerMisses.count() == before
  end

  test "admission, reservation and repair keep the supervisor's start refusal in diagnostics",
       ctx do
    capture_manager_diagnostics()

    lane_sup =
      start_supervised!(
        Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one, max_children: 0},
          id: :full_lane_supervisor
        )
      )

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: lane_sup,
         task_sup: ctx.task_sup,
         name: :start_refusal_manager,
         runner: fn _ -> flunk("a refused lane cannot run") end}
      )

    assert :ok = LaneManager.ensure_lane(manager, "k1")

    assert_receive {:manager_diagnostic, "could not start session lane: error max_children"},
                   5_000

    assert :ok = LaneManager.ensure_lane_quiet(manager, "k1")

    assert_receive {:manager_diagnostic, "could not start session lane: error max_children"},
                   5_000

    GenServer.cast(manager, {:ensure_lane, "k1"})

    assert_receive {:manager_diagnostic, "could not start session lane: error max_children"},
                   5_000

    assert {:error, :reservation_lost} = LaneManager.ensure_settlement_lane(manager, "k1")

    assert_receive {:manager_diagnostic, "could not start session lane: error max_children"},
                   5_000

    seq = enqueue!(ctx.db, "k1", "retain the queued turn")
    assert :ok = LaneManager.reconcile(manager)

    assert_receive {:manager_diagnostic, "could not start session lane: error max_children"},
                   5_000

    assert {:ok, [["queued"]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])
  end

  test "a failed park recovery logs the database cause without taking down the manager", ctx do
    capture_manager_diagnostics()
    :ok = DB.execute(ctx.db, "DROP TABLE harness_processes")

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         name: :park_recovery_failure_manager,
         runner: fn _ -> flunk("no turn is queued") end}
      )

    assert_receive {:manager_diagnostic, "failed park recovery task exited: exit " <> detail},
                   5_000

    assert detail =~ "MatchError"
    assert detail =~ "no such table: harness_processes"
    assert %{park_recovery: nil} = :sys.get_state(manager, 5_000)
  end

  test "a failed status read still attempts repair and its exit omits call arguments", ctx do
    capture_manager_diagnostics()
    db = start_supervised!({FailedStatusReadDB, ctx.db})

    manager =
      start_supervised!(
        {LaneManager,
         db: db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         name: :status_read_failure_manager,
         runner: fn _ -> flunk("no queued turn should run") end}
      )

    lane = start_supervised!({FailingRepairLane, self()})
    seq = enqueue!(ctx.db, "k1", "running turn")
    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(ctx.db, "k1", "turn-owner")
    GenServer.cast(manager, {:lane_state, lane, "k1", seq})
    send(manager, :tick)

    assert_receive {:manager_diagnostic,
                    "could not read the running turn status: error Tightbeam.DB.Error: database disk image is malformed"},
                   5_000

    assert_receive :scheduled_lane_repair, 5_000
    assert_receive {:manager_diagnostic, "lane repair task exited: exit " <> detail}, 5_000
    assert detail =~ "noproc"
    refute detail =~ "private-repair-argument"
    assert Process.alive?(manager)
  end

  test "a failed lane repair is retried for its session with backoff, without another pass",
       ctx do
    capture_manager_diagnostics()

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         interval: 3_600_000,
         name: :flaky_repair_manager,
         runner: fn _ -> {:ok, %{text: "done"}} end}
      )

    _lane = start_supervised!({FlakyRepairLane, self()})
    _seq = enqueue!(ctx.db, "k1", "owed work")

    # One scheduled pass finds the session and its repair is refused.
    send(manager, :tick)
    assert_receive {:repair_call, 1, first}, 5_000
    assert_receive {:manager_diagnostic, "lane repair task failed: error " <> _}, 5_000

    # The manager retries that session on its own, after its backoff.
    assert_receive {:repair_call, 2, second}, 5_000
    assert second - first >= 900
    assert eventually(fn -> Map.get(:sys.get_state(manager), :repair_retries, %{}) == %{} end)
    refute_receive {:repair_call, 3, _}, 1_500
  end

  test "a repair whose lane start is refused is retried until the turn runs", ctx do
    parent = self()
    sup = :"late_lane_sup_#{System.unique_integer([:positive])}"

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: sup,
         task_sup: ctx.task_sup,
         interval: 3_600_000,
         name: :late_supervisor_manager,
         runner: fn turn ->
           send(parent, {:ran, turn.seq})
           {:ok, %{text: "done"}}
         end}
      )

    seq = enqueue!(ctx.db, "k1", "owed while the supervisor is down")

    # A pass repairs the session while the lane supervisor is unavailable.
    ExUnit.CaptureLog.capture_log(fn ->
      send(manager, :tick)
      assert %{"k1" => %{attempt: 1}} = :sys.get_state(manager).repair_retries
    end)

    refute_received {:ran, _}
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: sup}, id: :late_lane_sup)

    # The retry starts the lane; the turn runs with no further nudge or pass.
    assert_receive {:ran, ^seq}, 5_000
    assert eventually(fn -> :sys.get_state(manager).repair_retries == %{} end)
  end

  test "a repair recovery refused before it commits is retried and recovers the turn", ctx do
    parent = self()
    capture_manager_diagnostics()
    seq = enqueue!(ctx.db, "k1", "abandoned")
    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(ctx.db, "k1", "dead-owner")
    proxy = start_supervised!({RecoveryRefusalDB, {ctx.db, parent}})

    manager =
      start_supervised!(
        {LaneManager,
         db: proxy,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         interval: 3_600_000,
         terminal_publisher: fn row -> send(parent, {:frame, row.seq, row.status}) end,
         name: :refused_recovery_manager,
         runner: fn _ -> {:ok, %{}} end}
      )

    # The startup repair's recovery is refused before it begins: still running.
    assert_receive :recovery_refused, 5_000
    assert_receive {:manager_diagnostic, "lane repair task failed: error " <> _}, 5_000

    assert {:ok, [["running"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    # The manager's retry recovers that exact turn, with no other nudge or pass.
    assert_receive {:frame, ^seq, "failed_unknown"}, 5_000

    assert {:ok, [["failed_unknown"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert eventually(fn -> :sys.get_state(manager).repair_retries == %{} end)
  end

  test "a failed startup repair is retried with its startup intent", ctx do
    capture_manager_diagnostics()
    _lane = start_supervised!({FlakyRepairLane, {self(), 1}})
    _seq = enqueue!(ctx.db, "k1", "owed at startup")

    start_supervised!(
      {LaneManager,
       db: ctx.db,
       lane_sup: ctx.lane_sup,
       task_sup: ctx.task_sup,
       interval: 3_600_000,
       name: :startup_intent_manager,
       runner: fn _ -> {:ok, %{text: "done"}} end}
    )

    assert_receive {:repair_opts, 1, first}, 5_000
    assert first[:retry_interrupted] == true
    assert_receive {:repair_opts, 2, retried}, 5_000
    assert retried[:retry_interrupted] == true
  end

  test "one pending repair retry per session survives an intervening pass and a stale timer",
       ctx do
    capture_manager_diagnostics()

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         interval: 3_600_000,
         name: :coalesced_repair_manager,
         runner: fn _ -> {:ok, %{text: "done"}} end}
      )

    _lane = start_supervised!({FlakyRepairLane, {self(), 2}})
    _seq = enqueue!(ctx.db, "k1", "owed work")

    send(manager, :tick)
    assert_receive {:repair_call, 1, first}, 5_000

    assert eventually(fn ->
             match?(
               %{"k1" => %{token: t}} when is_reference(t),
               :sys.get_state(manager).repair_retries
             )
           end)

    %{"k1" => %{token: pending}} = :sys.get_state(manager).repair_retries

    # An intervening pass repairs and fails again inside the backoff: the one
    # pending retry keeps its timer.
    :ok = LaneManager.reconcile(manager)
    assert_receive {:repair_call, 2, _}, 5_000
    assert eventually(fn -> map_size(:sys.get_state(manager).reaping) == 0 end)
    assert %{"k1" => %{token: ^pending}} = :sys.get_state(manager).repair_retries

    # A timer that is not the current one does nothing.
    send(manager, {:retry_repair, "k1", make_ref()})
    :sys.get_state(manager)
    refute_received {:repair_call, 3, _}

    # The pending retry fires once, after its backoff, and repairs.
    assert_receive {:repair_call, 3, third}, 5_000
    assert third - first >= 900
    assert eventually(fn -> :sys.get_state(manager).repair_retries == %{} end)
    refute_receive {:repair_call, 4, _}, 1_500
  end

  test "a repair recovery that rolls back is retried and recovers the turn", ctx do
    parent = self()
    capture_manager_diagnostics()
    seq = enqueue!(ctx.db, "k1", "abandoned")
    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(ctx.db, "k1", "dead-owner")

    proxy =
      start_supervised!({RecoveryRefusalDB, {ctx.db, parent, :rollback}})

    start_supervised!(
      {LaneManager,
       db: proxy,
       lane_sup: ctx.lane_sup,
       task_sup: ctx.task_sup,
       interval: 3_600_000,
       terminal_publisher: fn row -> send(parent, {:frame, row.seq, row.status}) end,
       name: :rolled_back_recovery_manager,
       runner: fn _ -> {:ok, %{}} end}
    )

    # The recovery's UPDATE ran and was rolled back: reported, not repaired.
    assert_receive :recovery_refused, 5_000
    assert_receive {:manager_diagnostic, "lane repair task failed: error " <> _}, 5_000
    assert {:ok, [["running"]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert_receive {:frame, ^seq, "failed_unknown"}, 5_000
  end

  test "an ordinary repair promoted to a pending startup retry settles it once", ctx do
    capture_manager_diagnostics()
    lane = start_supervised!({FlakyRepairLane, {self(), 1, 2}})
    _seq = enqueue!(ctx.db, "k1", "owed at startup")

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         interval: 3_600_000,
         name: :startup_obligation_manager,
         runner: fn _ -> {:ok, %{text: "done"}} end}
      )

    # The startup repair fails, leaving a pending startup retry.
    assert_receive {:repair_opts, 1, first}, 5_000
    assert first[:retry_interrupted] == true

    assert eventually(fn ->
             match?(
               %{"k1" => %{mode: :startup, token: t}} when is_reference(t),
               :sys.get_state(manager).repair_retries
             )
           end)

    %{"k1" => %{token: token}} = :sys.get_state(manager).repair_retries

    # An ordinary reconcile repairs next: it carries the startup intent.
    :ok = LaneManager.reconcile(manager)
    assert_receive {:repair_held, 2, held}, 5_000
    assert held[:retry_interrupted] == true

    # The current retry's timer arrives while that repair is in flight.
    send(manager, {:retry_repair, "k1", token})
    :sys.get_state(manager)

    # The promoted repair succeeds and settles the obligation; nothing repeats.
    send(lane, :release)
    assert eventually(fn -> :sys.get_state(manager).repair_retries == %{} end)
    refute_receive {:repair_call, 3, _}, 1_500
  end

  defp capture_manager_diagnostics do
    id = :lane_manager_failure_diagnostics
    :ok = :logger.add_handler(id, ManagerDiagnostics, %{level: :error, config: %{test: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)
  end

  test "a committed enqueue handoff starts a recipient lane without reconciliation", ctx do
    parent = self()

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         name: :handoff_lane_manager,
         runner: fn turn ->
           send(parent, {:handoff_turn, turn.seq})
           {:ok, %{text: "done"}}
         end}
      )

    :sys.get_state(manager)
    seq = enqueue!(ctx.db, "k1", "handed off")
    GenServer.cast(manager, {:ensure_lane, "k1"})
    assert_receive {:handoff_turn, ^seq}, 2_000
  end

  test "a lane crash is repaired by its monitor without waiting for a scan", ctx do
    parent = self()

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         name: :monitored_lane_manager,
         runner: fn _ ->
           send(parent, :restarted_turn)
           {:ok, %{text: "done"}}
         end}
      )

    {:ok, _} =
      DynamicSupervisor.start_child(
        ctx.lane_sup,
        Supervisor.child_spec(
          {SessionLane,
           session_key: "k1",
           db: ctx.db,
           task_sup: ctx.task_sup,
           lane_manager: manager,
           runner: fn _ ->
             send(parent, :restarted_turn)
             {:ok, %{text: "done"}}
           end},
          restart: :temporary
        )
      )

    assert eventually(fn -> map_size(:sys.get_state(manager).lanes) == 1 end)
    [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")
    :sys.suspend(lane)
    enqueue!(ctx.db, "k1", "after crash")
    Process.exit(lane, :kill)
    assert_receive :restarted_turn, 2_000
  end

  test "restarted lanes report to the replacement manager by name", ctx do
    opts = [
      db: ctx.db,
      lane_sup: ctx.lane_sup,
      task_sup: ctx.task_sup,
      name: :replacement_lane_manager,
      runner: fn _ -> {:ok, %{text: "done"}} end
    ]

    {:ok, manager} = LaneManager.start_link(opts)
    LaneManager.ensure_lane(manager, "k1")
    assert eventually(fn -> map_size(:sys.get_state(manager).lanes) == 1 end)
    GenServer.stop(manager)
    {:ok, replacement} = LaneManager.start_link(opts)
    on_exit(fn -> if Process.alive?(replacement), do: GenServer.stop(replacement) end)
    [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")
    Process.exit(lane, :kill)

    assert eventually(fn ->
             Enum.any?(:sys.get_state(replacement).lanes, fn {pid, _} ->
               pid != lane and Process.alive?(pid)
             end)
           end)
  end

  test "settlement rechecks and gateway draining do not count lane misses", ctx do
    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         name: :quiet_lane_manager,
         runner: fn _ -> {:ok, %{text: "done"}} end}
      )

    LaneManager.ensure_lane(manager, "k1")
    [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")
    :sys.replace_state(lane, &%{&1 | settlement_rechecking: true})
    seq = enqueue!(ctx.db, "k1", "wait")

    check = fn ->
      ExUnit.CaptureLog.capture_log(fn ->
        send(manager, :tick)
        :sys.get_state(manager)
        assert eventually(fn -> map_size(:sys.get_state(manager).reaping) == 0 end)
      end)
    end

    refute check.() =~ "loop=lane record=k1"
    LaneManager.ensure_lane_quiet(manager, "k2")
    [{inactive_lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k2")
    :sys.get_state(inactive_lane)
    enqueue!(ctx.db, "k2", "inactive")
    DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey='k2'")
    refute check.() =~ "loop=lane record=k2"
    :persistent_term.put({Tightbeam.Application, :draining}, true)
    on_exit(fn -> :persistent_term.erase({Tightbeam.Application, :draining}) end)
    :sys.replace_state(lane, &%{&1 | settlement_rechecking: false})
    refute check.() =~ "loop=lane record=k1"
    assert {:ok, [["queued"]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])
  end

  test "a blocked turn boundary does not block admission for another session", ctx do
    parent = self()
    seq = enqueue!(ctx.db, "k1", "complete")

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         runner: fn _ -> {:ok, %{text: "done"}} end,
         on_terminal: fn key, terminal_seq ->
           if key == "k1" and terminal_seq == seq do
             send(parent, {:boundary, self()})

             receive do
               :release_boundary -> :ok
             end
           end
         end,
         interval: 60_000,
         name: :blocked_boundary_manager}
      )

    assert_receive {:boundary, lane}, 5_000
    # Keep work pending so reconciliation must visit this lane.
    enqueue!(ctx.db, "k1", "waiting")
    assert :ok = LaneManager.reconcile(manager)
    assert :ok = LaneManager.reconcile(manager)
    {elapsed, result} = :timer.tc(fn -> LaneManager.ensure_lane(manager, "k2") end)
    assert result == :ok
    assert elapsed < 250_000
    assert [{other_lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k2")
    assert Process.alive?(other_lane)

    assert Enum.count(:sys.get_state(manager).reaping, fn {_, {key, _mode}} -> key == "k1" end) ==
             1

    send(lane, :release_boundary)

    assert eventually(fn ->
             match?(
               {:ok, [["delivered"]]},
               DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])
             )
           end)
  end

  test "lane drains queued turns in seq order, one at a time, marking terminals", ctx do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    enqueue!(ctx.db, "k1", "first")
    enqueue!(ctx.db, "k1", "second")

    {:ok, mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: recording_runner(agent),
        interval: 60_000,
        name: :"mgr_#{System.unique_integer([:positive])}"
      )

    :ok = LaneManager.reconcile(mgr)
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)
    assert Agent.get(agent, &Enum.reverse(&1)) == ["first", "second"]
  end

  test "restarting only the runtime manager preserves live work and repairs an abandoned turn",
       ctx do
    parent = self()

    runtime =
      start_supervised!(
        Tightbeam.Application.runtime_child([
          {LaneManager,
           db: ctx.db,
           lane_sup: ctx.lane_sup,
           task_sup: ctx.task_sup,
           terminal_publisher: fn row -> send(parent, {:terminal, row.seq, row.status}) end,
           runner: fn turn ->
             send(parent, {:running, turn.seq, self()})

             receive do
               :complete ->
                 {:ok,
                  %{
                    terminal_publish: fn status ->
                      send(parent, {:terminal, turn.seq, status})
                    end
                  }}
             end
           end}
        ])
      )

    live = enqueue!(ctx.db, "k1", "live work")
    :ok = LaneManager.ensure_lane("k1")
    assert_receive {:running, ^live, task}, 30_000
    [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")

    abandoned = enqueue!(ctx.db, "k2", "abandoned work")
    assert {:ok, %{seq: ^abandoned}} = Ledger.claim_next(ctx.db, "k2", "lost-lane")

    manager = Process.whereis(LaneManager)
    Process.exit(manager, :kill)

    assert_receive {:terminal, ^abandoned, "failed_unknown"}, 30_000
    replacement = Process.whereis(LaneManager)
    assert is_pid(replacement) and replacement != manager
    assert [{LaneManager, ^replacement, :worker, _}] = Supervisor.which_children(runtime)

    assert {:ok, [["running"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [live])

    assert Registry.lookup(Tightbeam.LaneRegistry, "k1") == [{lane, nil}]
    assert Process.alive?(task)

    send(task, :complete)

    assert_receive {:terminal, ^live, "delivered"}, 30_000
  end

  test "manager restart reconciles recovered tasks and fences late results and repeated recovery",
       ctx do
    parent = self()
    first = enqueue!(ctx.db, "k1", "blocked")
    second = enqueue!(ctx.db, "k1", "successor")

    runner = fn turn ->
      send(parent, {:running, turn.seq, self()})

      receive do
        :complete ->
          {:ok,
           %{
             terminal_publish: fn status -> send(parent, {:runner_terminal, turn.seq, status}) end
           }}
      end
    end

    opts = [
      db: ctx.db,
      lane_sup: ctx.lane_sup,
      task_sup: ctx.task_sup,
      runner: runner,
      interval: 60_000,
      terminal_publisher: fn row -> send(parent, {:recovery_terminal, row.seq, row.status}) end,
      name: :"mgr_#{System.unique_integer([:positive])}"
    ]

    {:ok, manager} = LaneManager.start_link(opts)
    assert_receive {:running, ^first, obsolete}
    [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")
    %{task_ref: old_ref} = :sys.get_state(lane)
    obsolete_monitor = Process.monitor(obsolete)
    GenServer.stop(manager)

    # Stage a recovery that already committed before the lane was notified.
    assert [^first] = Ledger.recover_running(ctx.db)
    {:ok, restarted} = LaneManager.start_link(opts)
    assert_receive {:DOWN, ^obsolete_monitor, :process, ^obsolete, :killed}
    assert_receive {:running, ^second, successor}
    assert_receive {:recovery_terminal, ^first, "failed_unknown"}
    assert Registry.lookup(Tightbeam.LaneRegistry, "k1") == [{lane, nil}]
    %{task_ref: successor_ref} = :sys.get_state(lane)

    # Deliver both possible obsolete task signals after the new claim, plus
    # duplicate recovery, in a known mailbox order. None may touch its owner.
    SessionLane.release_recovered("k1", first)

    send(
      lane,
      {old_ref, {first, {:ok, %{terminal_publish: fn _ -> send(parent, :stale_publish) end}}}}
    )

    send(lane, {:DOWN, old_ref, :process, obsolete, :killed})

    assert %{task_ref: ^successor_ref, current_seq: ^second, task_pid: ^successor} =
             :sys.get_state(lane)

    assert Process.alive?(successor)
    refute_receive :stale_publish
    refute_receive {:runner_terminal, ^first, _}

    assert {:ok, [["failed_unknown"], ["running"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq IN (?1, ?2) ORDER BY seq", [
               first,
               second
             ])

    send(successor, :complete)
    assert_receive {:runner_terminal, ^second, "delivered"}
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)
    :ok = LaneManager.reconcile(restarted)
    refute_receive {:recovery_terminal, ^first, _}
    refute_receive {:runner_terminal, ^second, _}

    GenServer.stop(restarted)
    {:ok, again} = LaneManager.start_link(opts)
    assert Ledger.recover_running(ctx.db) == []
    assert :ok = LaneManager.reconcile(again)
    refute_receive {:recovery_terminal, _, _}
  end

  test "recovery interrupted after its ledger commit still releases the old task", ctx do
    parent = self()
    first = enqueue!(ctx.db, "k1", "blocked")
    second = enqueue!(ctx.db, "k1", "queued")

    runner = fn turn ->
      send(parent, {:running, turn.seq, self()})

      receive do
        :complete -> {:ok, %{}}
      end
    end

    {:ok, lane} =
      DynamicSupervisor.start_child(
        ctx.lane_sup,
        {SessionLane, session_key: "k1", db: ctx.db, task_sup: ctx.task_sup, runner: runner}
      )

    assert_receive {:running, ^first, obsolete}
    monitor = Process.monitor(obsolete)
    assert [^first] = Ledger.recover_running(ctx.db)
    # Simulate an interruption before the lane was notified.
    {:ok, manager} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: :"mgr_#{System.unique_integer([:positive])}"
      )

    assert_receive {:DOWN, ^monitor, :process, ^obsolete, :killed}
    assert_receive {:running, ^second, successor}
    assert %{task_pid: ^successor, current_seq: ^second} = :sys.get_state(lane)
    :ok = LaneManager.reconcile(manager)
    assert Process.alive?(successor)
    send(successor, :complete)
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)
  end

  test "late recovery cannot kill unrelated current work or lose queued work", ctx do
    parent = self()
    first = enqueue!(ctx.db, "k1", "active")
    next = enqueue!(ctx.db, "k1", "queued")
    other = enqueue!(ctx.db, "k2", "other")

    runner = fn turn ->
      send(parent, {:running, turn.seq, self()})

      receive do
        :complete -> {:ok, %{}}
      end
    end

    {:ok, _manager} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: :"mgr_#{System.unique_integer([:positive])}"
      )

    assert_receive {:running, ^first, active}
    assert_receive {:running, ^other, unrelated}
    SessionLane.release_recovered("k1", other)
    SessionLane.release_recovered("k2", first)
    assert %{task_pid: ^active} = :sys.get_state(SessionLane.via("k1"))
    assert %{task_pid: ^unrelated} = :sys.get_state(SessionLane.via("k2"))
    assert {:ok, %{seq: ^first}} = SessionLane.cancel_current("k1")
    assert_receive {:running, ^next, successor}
    assert Process.alive?(unrelated)
    send(successor, :complete)
    send(unrelated, :complete)
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)

    assert {:ok, [["canceled"], ["delivered"], ["delivered"]]} =
             DB.query(ctx.db, "SELECT status FROM turns ORDER BY seq")
  end

  test "a real lane terminal settles the current rung and publishes the next rung", ctx do
    parent = self()
    at = System.system_time(:millisecond)

    assert {:opened, opened} =
             HarnessHealth.observe_other(ctx.db, %{
               harness: "claude",
               host: "testhost",
               source_session_key: "k2",
               principal: {:session, "k2"},
               description: "lane route settlement",
               evidence_mode: "exact_error",
               observed_state: "provider route failed",
               exact_observed_error: "lane route reset",
               exact_probe: "provider health probe",
               recovery_condition: "a normal provider turn completes",
               not_known_class_reason: "not one of the named classes",
               observed_at: at,
               accepted_at: at,
               valid_until: at + 5_000,
               world_status: "UNKNOWN",
               redaction_confirmed: true,
               idempotency_key: "lane-route-settlement"
             })

    assert {:ok, [[first_wake, route_turn]]} =
             DB.query(
               ctx.db,
               "SELECT noticeWakeId,turnSeq FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=0",
               [opened.id]
             )

    assert is_binary(first_wake)
    assert is_integer(route_turn)

    runner = fn _turn ->
      {:error,
       %{
         reason: "route delivery failed",
         terminal_publish: fn terminal -> send(parent, {:route_terminal, terminal}) end,
         record_in_txn: fn _txn -> nil end
       }}
    end

    {:ok, mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: :"mgr_#{System.unique_integer([:positive])}"
      )

    :ok = LaneManager.reconcile(mgr)
    assert_receive {:route_terminal, "failed"}
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)

    assert {:ok, [["non_delivered", "failed"]]} =
             DB.query(
               ctx.db,
               "SELECT state,closedReason FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=0",
               [opened.id]
             )

    assert {:ok, [["skipped", "inactive"]]} =
             DB.query(
               ctx.db,
               "SELECT state,closedReason FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=1",
               [opened.id]
             )

    assert {:ok, [["skipped", "cycle", nil, nil]]} =
             DB.query(
               ctx.db,
               "SELECT state,closedReason,noticeWakeId,turnSeq FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=2",
               [opened.id]
             )

    assert {:ok, [["alerted", "no_active_main", nil, nil]]} =
             DB.query(
               ctx.db,
               "SELECT state,closedReason,noticeWakeId,turnSeq FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=3",
               [opened.id]
             )

    assert route_turn > 0
  end

  test "public route cancellation settles the real turn and advances to the owner terminus",
       ctx do
    parent = self()
    at = System.system_time(:millisecond)

    assert {:opened, opened} =
             HarnessHealth.observe_other(ctx.db, %{
               harness: "claude",
               host: "testhost",
               source_session_key: "k2",
               principal: {:session, "k2"},
               description: "lane route cancellation",
               evidence_mode: "exact_error",
               observed_state: "provider route failed",
               exact_observed_error: "lane cancel reset",
               exact_probe: "provider health probe",
               recovery_condition: "a normal provider turn completes",
               not_known_class_reason: "not one of the named classes",
               observed_at: at,
               accepted_at: at,
               valid_until: at + 5_000,
               world_status: "UNKNOWN",
               redaction_confirmed: true,
               idempotency_key: "lane-route-cancel"
             })

    assert {:ok, [[route_turn]]} =
             DB.query(
               ctx.db,
               "SELECT turnSeq FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=0",
               [opened.id]
             )

    runner = fn turn ->
      send(parent, {:cancel_started, turn.seq})
      receive do: (:never -> :ok)
    end

    {:ok, mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        on_terminal: fn session_key, seq -> send(parent, {:cancel_terminal, session_key, seq}) end,
        name: :"mgr_#{System.unique_integer([:positive])}"
      )

    :ok = LaneManager.reconcile(mgr)
    assert_receive {:cancel_started, ^route_turn}
    assert {:ok, %{seq: ^route_turn}} = SessionLane.cancel_current("k1")
    assert_receive {:cancel_terminal, "k1", ^route_turn}
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)

    assert {:ok, [["non_delivered", "canceled"]]} =
             DB.query(
               ctx.db,
               "SELECT state,closedReason FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=0",
               [opened.id]
             )

    assert {:ok, [["alerted", "no_active_main"]]} =
             DB.query(
               ctx.db,
               "SELECT state,closedReason FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=3",
               [opened.id]
             )
  end

  test "public route crash recovery settles the running turn once and advances", ctx do
    at = System.system_time(:millisecond)

    assert {:opened, opened} =
             HarnessHealth.observe_other(ctx.db, %{
               harness: "claude",
               host: "testhost",
               source_session_key: "k2",
               principal: {:session, "k2"},
               description: "lane route crash recovery",
               evidence_mode: "exact_error",
               observed_state: "provider route failed",
               exact_observed_error: "lane crash reset",
               exact_probe: "provider health probe",
               recovery_condition: "a normal provider turn completes",
               not_known_class_reason: "not one of the named classes",
               observed_at: at,
               accepted_at: at,
               valid_until: at + 5_000,
               world_status: "UNKNOWN",
               redaction_confirmed: true,
               idempotency_key: "lane-route-crash-recovery"
             })

    assert {:ok, [[route_turn]]} =
             DB.query(
               ctx.db,
               "SELECT turnSeq FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=0",
               [opened.id]
             )

    assert {:ok, %{seq: ^route_turn}} = Ledger.claim_next(ctx.db, "k1", "crash-recovery")
    assert [^route_turn] = Ledger.recover_running(ctx.db)
    assert Ledger.recover_running(ctx.db) == []

    assert {:ok, [["non_delivered", "failed_unknown"]]} =
             DB.query(
               ctx.db,
               "SELECT state,closedReason FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=0",
               [opened.id]
             )

    assert {:ok, [["alerted", "no_active_main"]]} =
             DB.query(
               ctx.db,
               "SELECT state,closedReason FROM harness_health_other_routes WHERE incidentId=?1 AND ordinal=3",
               [opened.id]
             )
  end

  test "a delivered runner mutation commits with the terminal CAS and publishes afterward", ctx do
    parent = self()
    seq = enqueue!(ctx.db, "k1", "recover")

    runner = fn _turn ->
      {:ok,
       %{
         terminal_publish: fn terminal -> send(parent, {:wire_terminal, terminal}) end,
         record_in_txn: fn txn ->
           EventLog.lifecycle_in_txn(txn, "lane_success_record", "k1", "seq=#{seq}")
           fn -> send(parent, :post_commit) end
         end
       }}
    end

    {:ok, _mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: :"mgr_#{System.unique_integer([:positive])}"
      )

    assert_receive :post_commit
    assert_receive {:wire_terminal, "delivered"}

    assert {:ok, [["delivered"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "lane_success_record" and event.subject == "k1"
           end)
  end

  test "a coded refusal crosses the lane as stable JSON instead of inspected Elixir", ctx do
    enqueue!(ctx.db, "k1", "refuse")

    refusal = %{
      code: "DIV-CURSOR-API-KEY-ONLY",
      message: "Cursor requires a banked API key"
    }

    {:ok, _mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: fn _turn -> {:error, refusal} end,
        interval: 60_000,
        name: :coded_refusal_lane_manager
      )

    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)
    assert {:ok, [["failed", encoded]]} = DB.query(ctx.db, "SELECT status,error FROM turns")

    assert JSON.decode!(encoded) == %{
             "code" => "DIV-CURSOR-API-KEY-ONLY",
             "message" => "Cursor requires a banked API key"
           }

    refute encoded =~ "%{"
  end

  test "reconciler starts a lane for committed work with NO doorbell (liveness)", ctx do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    # commit work, then start the manager — no nudge was ever sent
    enqueue!(ctx.db, "k1", "orphaned-commit")

    {:ok, _mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: recording_runner(agent),
        interval: 60_000,
        name: :"mgr_#{System.unique_integer([:positive])}"
      )

    # init runs one reconcile pass; the committed turn must be picked up
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)
    assert Agent.get(agent, & &1) == ["orphaned-commit"]
  end

  test "a crashing runner marks the turn failed and the lane drains on", ctx do
    {:ok, agent} = Agent.start_link(fn -> [] end)

    runner = fn turn ->
      if turn.prompt == "boom", do: raise("kaboom")
      Agent.update(agent, &[turn.prompt | &1])
      {:ok, %{text: turn.prompt}}
    end

    enqueue!(ctx.db, "k1", "boom")
    enqueue!(ctx.db, "k1", "survivor")

    {:ok, mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: :"mgr_#{System.unique_integer([:positive])}"
      )

    :ok = LaneManager.reconcile(mgr)
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)
    # survivor ran; boom is terminal-failed, never retried
    assert Agent.get(agent, & &1) == ["survivor"]

    {:ok, [[n]]} =
      {:ok, DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE status='failed'") |> elem(1)}

    assert n == 1
  end

  test "a placement refusal reaches the turn publisher by name, not as task_crash", ctx do
    parent = self()
    seq = enqueue!(ctx.db, "k2", "[assignment: asg_placement]\n\nvanished host")

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE sessions SET spawnedBy=NULL WHERE sessionKey='k2'")

    assert {:ok, []} =
             DB.query(
               ctx.db,
               """
               INSERT INTO assignments (id,subject,holderKey,openedBySession,openedAt,state)
               VALUES ('asg_placement','review','k2','k1',1,'open')
               """
             )

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE turns SET assignmentId='asg_placement' WHERE seq=?1", [seq])

    expected =
      "host worker1 is not configured for codex; run tightbeam assimilate <ssh-dest> " <>
        "--name worker1 --as-user <adminUserId>"

    {:ok, _mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: fn _turn ->
          raise Placement.Refusal,
            code: "unknown_host",
            host: "worker1",
            harness: "codex",
            message: expected
        end,
        interval: 60_000,
        terminal_publisher: fn payload -> send(parent, {:turn_payload, payload}) end,
        on_terminal: fn _session, terminal_seq ->
          send(
            parent,
            {:recognized, Tightbeam.Productions.Bubble.recognize_terminal(ctx.db, terminal_seq)}
          )
        end,
        name: :placement_refusal_lane_manager
      )

    :ok = LaneManager.ensure_lane(:placement_refusal_lane_manager, "k2")

    assert_receive {:turn_payload,
                    %{
                      status: "failed",
                      error: error,
                      session_key: "k2"
                    }}

    assert error == expected

    {:ok, [[status, stored_error]]} =
      DB.query(ctx.db, "SELECT status, error FROM turns WHERE seq=?1", [seq])

    assert status == "failed"
    assert stored_error == expected
    assert_receive {:recognized, :ok}

    assert {:ok, [["k1", content]]} =
             DB.query(
               ctx.db,
               "SELECT sessionKey,content FROM messages WHERE clientMessageId=?1",
               [
                 "wake-undelivered:#{seq}"
               ]
             )

    assert content =~ "Reason: " <> expected
    assert Ledger.pending_count(ctx.db, "k1") == 0
  end

  defp await_turn_ended!(hub, seq) do
    receive do
      {:firehose_notice, notice} ->
        Tightbeam.Firehose.Hub.delivered(hub, self())

        case notice do
          %{"class" => "turn.ended", "refs" => %{"turnSeq" => ^seq}} -> notice
          _other -> await_turn_ended!(hub, seq)
        end
    after
      1_000 -> flunk("turn #{seq} did not reach the change stream as ended")
    end
  end

  defp eventually(fun, tries \\ 60) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(25)
        eventually(fun, tries - 1)
    end
  end

  test "cancel_current CAS-cancels the running turn, kills the task, drains on", ctx do
    test_pid = self()

    runner = fn turn ->
      send(test_pid, {:started, turn.prompt})

      if turn.prompt == "hang" do
        receive do: (:never -> :ok)
      else
        {:ok, %{}}
      end
    end

    mgr_name = :"mgr_#{System.unique_integer([:positive])}"

    {:ok, _mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: mgr_name,
        on_terminal: fn session_key, seq -> send(test_pid, {:terminal, session_key, seq}) end
      )

    {:ok, seq1} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m_hang",
        origin: "user:u",
        prompt: "hang"
      })

    {:ok, _} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m_next",
        origin: "user:u",
        prompt: "next"
      })

    :ok = LaneManager.ensure_lane(mgr_name, "k1")
    assert_receive {:started, "hang"}

    assert {:ok, %{seq: ^seq1, message_id: "m_hang"}} = SessionLane.cancel_current("k1")
    assert_receive {:terminal, "k1", ^seq1}

    # canceled is terminal and the lane drains to the next queued turn
    # IMMEDIATELY (a second cancel in that window legitimately targets it).
    assert_receive {:started, "next"}
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)
    assert SessionLane.cancel_current("k1") == :not_running
    {:ok, [[status]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq = ?1", [seq1])
    assert status == "canceled"
  end

  test "assignment opener stop records actor and reason, then drains in the same session", ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt)
        VALUES('asg_stop_turn','stop turn','k1','t',1)
        """
      )

    Org.append_pointer(ctx.db, "k1", "acp-session-preserved", "created")
    parent = self()

    runner = fn turn ->
      send(parent, {:started, turn.seq, turn.session_key, turn.prompt, self()})

      if turn.prompt == "current" do
        receive do
          :graceful_cancel -> {:error, :canceled}
        end
      else
        {:ok, %{}}
      end
    end

    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m_current_assignment_turn",
        origin: "user:t",
        prompt: "current",
        assignment_id: "asg_stop_turn"
      })

    {:ok, _} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m_assignment_replacement",
        origin: "user:t",
        prompt: "replacement",
        assignment_id: "asg_stop_turn"
      })

    manager = :"mgr_#{System.unique_integer([:positive])}"

    {:ok, _mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: manager
      )

    :ok = LaneManager.ensure_lane(manager, "k1")
    assert_receive {:started, ^seq, "k1", "current", task_pid}

    assert {:ok, %{seq: ^seq, message_id: "m_current_assignment_turn"}} =
             SessionLane.stop_assignment_turn(
               "k1",
               "asg_stop_turn",
               {:user, "t"},
               "replacement is waiting"
             )

    assert Process.alive?(task_pid)
    send(task_pid, :graceful_cancel)
    assert_receive {:started, _replacement_seq, "k1", "replacement", _replacement_pid}
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)

    assert Org.current_pointer(ctx.db, "k1").harness_session_id == "acp-session-preserved"

    assert {:ok, [["canceled"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert [
             %{
               subject: subject,
               detail: detail
             }
           ] =
             Enum.filter(EventLog.lifecycle_events(ctx.db), fn event ->
               event.kind == "assignment_turn_stopped"
             end)

    assert subject == Integer.to_string(seq)

    assert JSON.decode!(detail) == %{
             "assignmentId" => "asg_stop_turn",
             "actor" => "user:t",
             "reason" => "replacement is waiting"
           }

    assert {:ok, [["assignment-opener-stop", "user:t"]]} =
             DB.query(
               ctx.db,
               "SELECT cause,principal FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='terminal_committed'",
               [seq]
             )
  end

  test "assignment stop refuses a non-opener, closed assignment, changed turn attribution, and an idle lane",
       ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        "INSERT INTO users(userId,createdAt) VALUES ('t',1) ON CONFLICT(userId) DO NOTHING"
      )

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt)
        VALUES('asg_stop_race','stop race','k1','t',1)
        """
      )

    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt)
        VALUES('asg_stop_closed','closed stop race','k1','k2',2)
        """
      )

    parent = self()

    runner = fn turn ->
      send(parent, {:started, turn.seq, self()})

      receive do
        :finish -> {:ok, %{}}
      end
    end

    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m_stop_race",
        origin: "user:t",
        prompt: "hold",
        assignment_id: "asg_stop_race"
      })

    manager = :"mgr_#{System.unique_integer([:positive])}"

    {:ok, _mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: manager
      )

    :ok = LaneManager.ensure_lane(manager, "k1")
    assert_receive {:started, ^seq, task_pid}

    assert {:error, :not_assignment_opener} =
             SessionLane.stop_assignment_turn(
               "k1",
               "asg_stop_race",
               {:user, "other"},
               "not your assignment"
             )

    assert {:ok, [["running"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert %{state: "closed", outcome: "revoked"} =
             Tightbeam.Assignments.__handle__(ctx.db, "revoke-assignment", %{
               verb: "revoke-assignment",
               principal: {:session, "k2"},
               origin: "agent:k2",
               params: %{
                 assignment_id: "asg_stop_closed",
                 reason: "fixture closed assignment"
               }
             })

    assert {:error, :assignment_not_open} =
             SessionLane.stop_assignment_turn(
               "k1",
               "asg_stop_closed",
               {:session, "k2"},
               "assignment was closed"
             )

    {:ok, _} =
      DB.query(ctx.db, "UPDATE turns SET assignmentId=NULL WHERE seq=?1", [seq])

    assert {:error, :turn_not_attributed_to_assignment} =
             SessionLane.stop_assignment_turn(
               "k1",
               "asg_stop_race",
               {:user, "t"},
               "try after reassignment"
             )

    assert {:ok, [["running"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert Enum.all?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind != "assignment_turn_stopped"
           end)

    send(task_pid, :finish)
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)

    assert {:error, :not_running} =
             SessionLane.stop_assignment_turn(
               "k1",
               "asg_stop_race",
               {:user, "t"},
               "turn already finished"
             )
  end

  test "reconcile republishes recovered terminals through the same on_terminal closure", ctx do
    parent = self()
    scheduler = :"wake_scheduler_#{System.unique_integer([:positive])}"
    Process.register(self(), scheduler)
    seq = enqueue!(ctx.db, "k1", "interrupted")
    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(ctx.db, "k1", "dead-owner")

    {:ok, _mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        wake_scheduler: scheduler,
        runner: fn _ -> {:ok, %{}} end,
        interval: 60_000,
        terminal_publisher: fn row -> send(parent, {:recovered_frame, row.seq, row.status}) end,
        on_terminal: fn session_key, terminal_seq ->
          send(parent, {:recovered_terminal, session_key, terminal_seq})
        end,
        name: :"mgr_#{System.unique_integer([:positive])}"
      )

    # The lane repair recovers the abandoned turn; the manager's repair result
    # publishes it, with no scheduled pass involved.
    assert_receive {:recovered_frame, ^seq, "failed_unknown"}
    assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
    assert_receive {:recovered_terminal, "k1", ^seq}
    assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)
    {:ok, [[status]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])
    assert status == "failed_unknown"
  end

  test "a lane repair whose recovery reply is lost after its commit is still published", ctx do
    parent = self()
    scheduler = :"wake_scheduler_#{System.unique_integer([:positive])}"
    Process.register(self(), scheduler)
    seq = enqueue!(ctx.db, "k1", "interrupted")
    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(ctx.db, "k1", "dead-owner")

    proxy =
      start_supervised!(
        {UnconfirmedLaneClaimDB, db: ctx.db, mode: :lose_recovery_reply, phase: :recovery}
      )

    start_supervised!(
      {LaneManager,
       db: proxy,
       lane_sup: ctx.lane_sup,
       task_sup: ctx.task_sup,
       wake_scheduler: scheduler,
       runner: fn _ -> {:ok, %{}} end,
       interval: 60_000,
       terminal_publisher: fn row -> send(parent, {:recovered_frame, row.seq, row.status}) end,
       on_terminal: fn session_key, terminal_seq ->
         send(parent, {:recovered_terminal, session_key, terminal_seq})
       end,
       name: :"mgr_#{System.unique_integer([:positive])}"}
    )

    # The repair's recovery committed, but the lane heard an error and its
    # result names no turn, so the repair-result handler publishes nothing.
    # The handoff rode the commit.
    assert_receive {:recovered_frame, ^seq, "failed_unknown"}, 5_000
    assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
    assert_receive {:recovered_terminal, "k1", ^seq}
    assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)
    assert GenServer.call(proxy, :phase) == :reply_lost
    refute_receive {:recovered_terminal, "k1", ^seq}, 200
  end

  test "a lane that dies after its terminal notification, before the published mark, has the whole notification repeated",
       ctx do
    parent = self()
    scheduler = :"wake_scheduler_#{System.unique_integer([:positive])}"
    Process.register(self(), scheduler)
    seq = enqueue!(ctx.db, "k1", "crash before mark")

    lane =
      start_supervised!(
        Supervisor.child_spec(
          {SessionLane,
           session_key: "k1",
           db: ctx.db,
           task_sup: ctx.task_sup,
           wake_scheduler: scheduler,
           runner: fn _ -> {:ok, %{text: "done"}} end,
           terminal_publisher: fn row -> send(parent, {:lane_frame, row.status}) end,
           on_terminal: fn session_key, terminal_seq ->
             send(
               parent,
               {:lane_notified, session_key, terminal_seq, published_at(ctx.db, terminal_seq)}
             )

             # Exit only once the test is monitoring, so the reason is ours.
             receive do
               :crash -> exit(:crash_before_mark)
             end
           end},
          restart: :temporary
        )
      )

    SessionLane.nudge("k1")

    assert_receive {:lane_frame, "delivered"}, 5_000
    assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
    # The lane's own hook runs before its mark.
    assert_receive {:lane_notified, "k1", ^seq, nil}
    ref = Process.monitor(lane)
    send(lane, :crash)
    assert_receive {:DOWN, ^ref, :process, ^lane, :crash_before_mark}

    assert {:ok, [["delivered", nil]]} =
             DB.query(ctx.db, "SELECT status,publishedAt FROM turns WHERE seq=?1", [seq])

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         wake_scheduler: scheduler,
         runner: fn _ -> {:ok, %{}} end,
         interval: 60_000,
         terminal_publisher: fn row -> send(parent, {:republished_frame, row.seq, row.status}) end,
         on_terminal: fn session_key, terminal_seq ->
           send(
             parent,
             {:republished_terminal, session_key, terminal_seq,
              published_at(ctx.db, terminal_seq)}
           )
         end,
         name: :"mgr_#{System.unique_integer([:positive])}"}
      )

    :ok = LaneManager.reconcile(manager)

    assert_receive {:republished_frame, ^seq, "delivered"}
    assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
    # The repeated hook also runs before the manager's mark.
    assert_receive {:republished_terminal, "k1", ^seq, nil}

    assert eventually(fn ->
             match?(
               {:ok, [[published_at]]} when is_integer(published_at),
               DB.query(ctx.db, "SELECT publishedAt FROM turns WHERE seq=?1", [seq])
             )
           end)

    :ok = LaneManager.reconcile(manager)
    refute_receive {:republished_terminal, "k1", ^seq, _}, 200
  end

  test "a lane that exits abnormally has its session's unpublished terminals republished without a reconcile",
       ctx do
    parent = self()
    scheduler = :"wake_scheduler_#{System.unique_integer([:positive])}"
    Process.register(self(), scheduler)
    calls = :atomics.new(1, [])
    seq = enqueue!(ctx.db, "k1", "crash before mark")
    manager = :"mgr_#{System.unique_integer([:positive])}"

    start_supervised!(
      {LaneManager,
       db: ctx.db,
       lane_sup: ctx.lane_sup,
       task_sup: ctx.task_sup,
       wake_scheduler: scheduler,
       runner: fn _ -> {:ok, %{text: "done"}} end,
       interval: 60_000,
       terminal_publisher: fn row ->
         send(parent, {:frame, Map.get(row, :seq), row.status})
       end,
       on_terminal: fn session_key, terminal_seq ->
         if :atomics.add_get(calls, 1, 1) == 1 do
           send(parent, {:lane_notified, self(), session_key, terminal_seq})

           receive do
             :crash -> exit(:crash_before_mark)
           end
         else
           send(parent, {:republished_terminal, session_key, terminal_seq})
         end
       end,
       name: manager}
    )

    assert_receive {:lane_notified, lane, "k1", ^seq}, 5_000
    assert_received {:frame, nil, "delivered"}
    assert_received {:"$gen_cast", {:recipient_ready, "k1"}}
    ref = Process.monitor(lane)
    # Another session's unpublished terminal belongs to that session's own path.
    :ok =
      DB.execute(ctx.db, """
      INSERT INTO turns (sessionKey,messageId,origin,prompt,createdAt,status,endedAt)
      VALUES ('k2','m_other_unpublished','user:t','other session',1,'delivered',2)
      """)

    {:ok, [[other]]} =
      DB.query(ctx.db, "SELECT seq FROM turns WHERE messageId='m_other_unpublished'")

    send(lane, :crash)
    assert_receive {:DOWN, ^ref, :process, ^lane, :crash_before_mark}
    assert_receive {:frame, ^seq, "delivered"}
    assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
    assert_receive {:republished_terminal, "k1", ^seq}

    assert eventually(fn ->
             match?(
               {:ok, [[published_at]]} when is_integer(published_at),
               DB.query(ctx.db, "SELECT publishedAt FROM turns WHERE seq=?1", [seq])
             )
           end)

    # The manager answers only after its DOWN pass, so a row that pass would
    # have republished for another session has been sent by now.
    _ = :sys.get_state(manager)
    refute_received {:frame, ^other, _}
    refute_received {:republished_terminal, "k2", _}

    assert {:ok, [[nil]]} =
             DB.query(ctx.db, "SELECT publishedAt FROM turns WHERE seq=?1", [other])
  end

  describe "terminals no lane publishes" do
    setup ctx do
      parent = self()
      scheduler = :"wake_scheduler_#{System.unique_integer([:positive])}"
      Process.register(self(), scheduler)

      opts = [
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        wake_scheduler: scheduler,
        runner: fn _ -> flunk("drained or unclaimable turns must not run") end,
        interval: 60_000,
        terminal_publisher: fn row -> send(parent, {:frame, row.seq, row.status}) end,
        on_terminal: fn session_key, seq -> send(parent, {:notified, session_key, seq}) end,
        name: LaneManager
      ]

      %{manager_opts: opts}
    end

    test "a retirement drain is published at its commit, with the recipient doorbell", ctx do
      start_supervised!({LaneManager, ctx.manager_opts})
      :ok = LaneManager.reconcile(LaneManager)
      first = enqueue!(ctx.db, "k1", "queued one")
      second = enqueue!(ctx.db, "k1", "queued two")

      assert {:ok, [^first, ^second]} =
               DB.transaction(
                 ctx.db,
                 &Ledger.drain_queued_for_retire_in_txn(&1, "k1", "session retired")
               )

      for seq <- [first, second] do
        assert_receive {:frame, ^seq, "canceled"}
        assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
        assert_receive {:notified, "k1", ^seq}
      end

      assert eventually(fn -> is_integer(published_at(ctx.db, second)) end)
      assert is_integer(published_at(ctx.db, first))
    end

    test "unclaimable turns are published at the commit that fails them", ctx do
      start_supervised!({LaneManager, ctx.manager_opts})
      :ok = LaneManager.reconcile(LaneManager)
      seq = enqueue!(ctx.db, "k1", "orphaned")
      {:ok, _} = DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey='k1'")

      assert [^seq] = Ledger.fail_unclaimable(ctx.db, "k1", :session_retired)
      assert_receive {:frame, ^seq, "failed"}
      assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
      assert_receive {:notified, "k1", ^seq}
      assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)
    end

    test "a claim left unconfirmed has its recovered turn published by the manager", ctx do
      {seq, other, _proxy} = reconcile_unconfirmed_claim(ctx, :normal)

      # The recovery handed only its own turn to the manager, which sent the
      # whole terminal notification and marked it.
      assert_receive {:frame, ^seq, "failed_unknown"}, 5_000
      assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
      assert_receive {:notified, "k1", ^seq}
      assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)

      assert {:ok, [[error]]} = DB.query(ctx.db, "SELECT error FROM turns WHERE seq=?1", [seq])
      assert error =~ "claim response unconfirmed"

      # A repeated handoff publishes nothing again, and the unrelated owed
      # turn is still left to its own path.
      GenServer.cast(LaneManager, {:publish_terminals, [seq]})
      _ = :sys.get_state(LaneManager)
      refute_received {:notified, "k1", ^seq}
      refute_received {:frame, ^seq, _}
      refute_received {:frame, ^other, _}
      refute_received {:notified, "k2", _}
      assert published_at(ctx.db, other) == nil
    end

    test "a claim recovery whose reply is lost after its commit is still published", ctx do
      {seq, other, proxy} = reconcile_unconfirmed_claim(ctx, :lose_recovery_reply)

      # The recovery committed, but the lane heard an error and recovered
      # nothing. The handoff rode the commit, so the manager publishes the
      # turn while the lane lives.
      assert_receive {:frame, ^seq, "failed_unknown"}, 5_000
      assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
      assert_receive {:notified, "k1", ^seq}
      assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)
      assert GenServer.call(proxy, :phase) == :reply_lost

      manager = :sys.get_state(LaneManager)

      assert Enum.any?(manager.lanes, fn {pid, {_ref, key, _seq}} ->
               key == "k1" and Process.alive?(pid)
             end)

      refute_received {:notified, "k1", ^seq}
      refute_received {:frame, ^other, _}
      assert published_at(ctx.db, other) == nil
    end

    test "a queued turn canceled by suppression is published at its commit", ctx do
      start_supervised!({LaneManager, ctx.manager_opts})
      :ok = LaneManager.reconcile(LaneManager)
      seq = enqueue!(ctx.db, "k1", "superseded")

      assert {:ok, true} =
               DB.transaction(
                 ctx.db,
                 &Ledger.cancel_queued_in_txn(&1, seq, "sender_requested_replacement")
               )

      assert_receive {:frame, ^seq, "canceled"}
      assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
      assert_receive {:notified, "k1", ^seq}
      assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)
    end

    test "a drain committed while the manager is down is published by its startup pass", ctx do
      seq = enqueue!(ctx.db, "k1", "drained while down")

      assert {:ok, [^seq]} =
               DB.transaction(
                 ctx.db,
                 &Ledger.drain_queued_for_retire_in_txn(&1, "k1", "session retired")
               )

      assert published_at(ctx.db, seq) == nil
      start_supervised!({LaneManager, ctx.manager_opts})
      assert_receive {:frame, ^seq, "canceled"}
      assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
      assert_receive {:notified, "k1", ^seq}
      assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)
    end
  end

  test "a terminal that completes normally is notified once and is not republished", ctx do
    parent = self()
    scheduler = :"wake_scheduler_#{System.unique_integer([:positive])}"
    Process.register(self(), scheduler)
    seq = enqueue!(ctx.db, "k1", "normal finish")

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         wake_scheduler: scheduler,
         runner: fn _ -> {:ok, %{text: "done"}} end,
         interval: 60_000,
         terminal_publisher: fn row -> send(parent, {:frame, row.status}) end,
         on_terminal: fn session_key, terminal_seq ->
           send(parent, {:notified, session_key, terminal_seq})
         end,
         name: :"mgr_#{System.unique_integer([:positive])}"}
      )

    assert_receive {:frame, "delivered"}, 5_000
    # The managed lane rings the configured scheduler, once.
    assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
    assert_receive {:notified, "k1", ^seq}

    assert eventually(fn ->
             match?(
               {:ok, [[published_at]]} when is_integer(published_at),
               DB.query(ctx.db, "SELECT publishedAt FROM turns WHERE seq=?1", [seq])
             )
           end)

    :ok = LaneManager.reconcile(manager)
    refute_receive {:notified, "k1", ^seq}, 200
    refute_received {:frame, _}
    refute_received {:"$gen_cast", {:recipient_ready, _}}
  end

  test "reconcile leaves a terminal to the live lane paused in its frame publisher", ctx do
    parent = self()
    seq = enqueue!(ctx.db, "k1", "paused frame")

    manager =
      start_supervised!({LaneManager,
       db: ctx.db,
       lane_sup: ctx.lane_sup,
       task_sup: ctx.task_sup,
       runner: fn _ -> {:ok, %{text: "done"}} end,
       interval: 60_000,
       terminal_publisher: fn row ->
         send(parent, {:frame, self(), row.status})

         # The lane pauses after its commit, before any notification.
         if match?([{lane, _}] when lane == self(), Registry.lookup(Tightbeam.LaneRegistry, "k1")) do
           receive do
             :release_frame -> :ok
           end
         end
       end,
       on_terminal: fn session_key, terminal_seq ->
         send(parent, {:notified, self(), session_key, terminal_seq})
       end,
       name: :"mgr_#{System.unique_integer([:positive])}"})

    assert_receive {:frame, lane, "delivered"}, 5_000
    assert [{^lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")
    assert published_at(ctx.db, seq) == nil

    # The terminal is committed and unpublished while the lane holds it.
    :ok = LaneManager.reconcile(manager)
    :ok = LaneManager.reconcile(manager)
    refute_received {:frame, ^manager, _}
    refute_received {:notified, _, _, _}

    send(lane, :release_frame)
    assert_receive {:notified, ^lane, "k1", ^seq}, 5_000
    assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)

    :ok = LaneManager.reconcile(manager)
    refute_receive {:notified, _, "k1", ^seq}, 200
    refute_received {:frame, _, _}
  end

  test "a restarted manager leaves a terminal to the live lane inside its hook", ctx do
    parent = self()
    seq = enqueue!(ctx.db, "k1", "paused hook")

    opts = [
      db: ctx.db,
      lane_sup: ctx.lane_sup,
      task_sup: ctx.task_sup,
      runner: fn _ -> {:ok, %{text: "done"}} end,
      interval: 60_000,
      terminal_publisher: fn row -> send(parent, {:frame, self(), row.status}) end,
      on_terminal: fn session_key, terminal_seq ->
        send(parent, {:notified, self(), session_key, terminal_seq})

        if match?([{lane, _}] when lane == self(), Registry.lookup(Tightbeam.LaneRegistry, "k1")) do
          receive do
            :release_hook -> :ok
          end
        end
      end
    ]

    first =
      start_supervised!(
        Supervisor.child_spec(
          {LaneManager, opts ++ [name: :"mgr_#{System.unique_integer([:positive])}"]},
          id: :first_manager
        )
      )

    assert_receive {:frame, lane, "delivered"}, 5_000
    assert_receive {:notified, ^lane, "k1", ^seq}
    assert published_at(ctx.db, seq) == nil

    # Only the manager restarts; its startup pass reads the unpublished row.
    :ok = stop_supervised(:first_manager)
    refute Process.alive?(first)
    assert Process.alive?(lane)

    second =
      start_supervised!(
        Supervisor.child_spec(
          {LaneManager, opts ++ [name: :"mgr_#{System.unique_integer([:positive])}"]},
          id: :second_manager
        )
      )

    :ok = LaneManager.reconcile(second)
    refute_received {:frame, ^second, _}
    refute_received {:notified, ^second, _, _}

    send(lane, :release_hook)
    assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)
    :ok = LaneManager.reconcile(second)
    refute_receive {:notified, _, "k1", ^seq}, 200
    refute_received {:frame, _, _}
  end

  test "an assignment stop whose caller is gone is published once while its runner stays blocked",
       ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt)
        VALUES('asg_stop_orphan','stop orphan','k1','t',1)
        """
      )

    parent = self()

    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m_stop_orphan",
        origin: "user:t",
        prompt: "blocked",
        assignment_id: "asg_stop_orphan"
      })

    manager =
      start_supervised!(
        {LaneManager,
         db: ctx.db,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         runner: fn turn ->
           send(parent, {:started, turn.seq, self()})

           receive do
             :never -> {:ok, %{}}
           end
         end,
         interval: 60_000,
         terminal_publisher: fn row -> send(parent, {:frame, self(), row.seq, row.status}) end,
         on_terminal: fn session_key, terminal_seq ->
           send(parent, {:notified, self(), session_key, terminal_seq})
         end,
         name: :"mgr_#{System.unique_integer([:positive])}"}
      )

    :ok = LaneManager.ensure_lane(manager, "k1")
    assert_receive {:started, ^seq, runner}, 5_000
    [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")

    # The gateway caller would send the frame and mark the turn; it exits
    # after the lane's own notification and before either.
    {caller, caller_ref} =
      spawn_monitor(fn ->
        send(
          parent,
          {:stopped,
           SessionLane.stop_assignment_turn("k1", "asg_stop_orphan", {:user, "t"}, "caller exits")}
        )
      end)

    assert_receive {:stopped, {:ok, %{seq: ^seq}}}, 5_000
    assert_receive {:notified, ^lane, "k1", ^seq}
    assert_receive {:DOWN, ^caller_ref, :process, ^caller, :normal}
    assert Process.alive?(runner)
    assert published_at(ctx.db, seq) == nil

    :ok = LaneManager.reconcile(manager)
    assert_receive {:frame, ^manager, ^seq, "canceled"}
    assert_receive {:notified, ^manager, "k1", ^seq}
    assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)

    :ok = LaneManager.reconcile(manager)
    refute_receive {:notified, _, "k1", ^seq}, 200
    assert Process.alive?(runner)
  end

  test "an assignment stop whose hook is refused after its commit is still published once",
       ctx do
    {:ok, _} =
      DB.query(
        ctx.db,
        """
        INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt)
        VALUES('asg_stop_refused','stop refused','k1','t',1)
        """
      )

    parent = self()
    {:ok, refuse_hook} = Agent.start_link(fn -> true end)

    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m_stop_refused",
        origin: "user:t",
        prompt: "blocked",
        assignment_id: "asg_stop_refused"
      })

    manager =
      start_supervised!({LaneManager,
       db: ctx.db,
       lane_sup: ctx.lane_sup,
       task_sup: ctx.task_sup,
       runner: fn turn ->
         send(parent, {:started, turn.seq, self()})

         receive do
           :never -> {:ok, %{}}
         end
       end,
       interval: 60_000,
       terminal_publisher: fn row -> send(parent, {:frame, self(), row.seq, row.status}) end,
       on_terminal: fn session_key, terminal_seq ->
         send(parent, {:notified, self(), session_key, terminal_seq})

         # The production hook's database work is refused once, after the
         # cancel has committed.
         if Agent.get_and_update(refuse_hook, &{&1, false}), do: raise(DB.Overloaded)
       end,
       name: :"mgr_#{System.unique_integer([:positive])}"})

    :ok = LaneManager.ensure_lane(manager, "k1")
    assert_receive {:started, ^seq, runner}, 5_000
    [{lane, _}] = Registry.lookup(Tightbeam.LaneRegistry, "k1")

    assert {:error, %DB.Overloaded{}} =
             SessionLane.stop_assignment_turn(
               "k1",
               "asg_stop_refused",
               {:user, "t"},
               "hook refused"
             )

    assert_receive {:notified, ^lane, "k1", ^seq}

    assert {:ok, [["canceled"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    # The lane survived the refusal and no longer holds the turn.
    assert Process.alive?(lane)
    assert Registry.lookup(Tightbeam.LaneRegistry, {:publishing, seq}) == []

    # The caller was told the stop was refused, so it publishes nothing. The
    # lane hands the turn to its manager, which publishes it with no
    # reconcile and no scheduled pass.
    assert_receive {:frame, ^manager, ^seq, "canceled"}, 5_000
    assert_receive {:notified, ^manager, "k1", ^seq}
    assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)

    :ok = LaneManager.reconcile(manager)
    refute_receive {:notified, _, "k1", ^seq}, 200
    assert Process.alive?(runner)
  end

  test "a refused publication pass after a lane's abnormal exit is retried without a reconcile",
       ctx do
    parent = self()
    scheduler = :"wake_scheduler_#{System.unique_integer([:positive])}"
    Process.register(self(), scheduler)
    calls = :atomics.new(1, [])
    proxy = start_supervised!({PublicationReadRefusalDB, ctx.db})
    seq = enqueue!(ctx.db, "k1", "crash before mark")

    start_supervised!(
      {LaneManager,
       db: proxy,
       lane_sup: ctx.lane_sup,
       task_sup: ctx.task_sup,
       wake_scheduler: scheduler,
       runner: fn _ -> {:ok, %{text: "done"}} end,
       interval: 60_000,
       terminal_publisher: fn row -> send(parent, {:frame, Map.get(row, :seq), row.status}) end,
       on_terminal: fn session_key, terminal_seq ->
         if :atomics.add_get(calls, 1, 1) == 1 do
           send(parent, {:lane_notified, self(), session_key, terminal_seq})

           receive do
             :crash -> exit(:crash_before_mark)
           end
         else
           send(parent, {:republished_terminal, session_key, terminal_seq})
         end
       end,
       name: :"mgr_#{System.unique_integer([:positive])}"}
    )

    assert_receive {:lane_notified, lane, "k1", ^seq}, 5_000
    ref = Process.monitor(lane)
    :ok = GenServer.call(proxy, {:refuse, seq})
    send(lane, :crash)
    assert_receive {:DOWN, ^ref, :process, ^lane, :crash_before_mark}

    # The exit's pass reaches the reread and is refused, and no scheduled pass
    # sweeps behind it.
    assert_receive {:publication_reread_refused, ^seq}, 5_000
    refute_received {:republished_terminal, "k1", ^seq}
    assert published_at(ctx.db, seq) == nil

    # Once the database answers, the retried pass publishes it.
    :ok = GenServer.call(proxy, {:refuse, nil})
    assert_receive {:frame, ^seq, "delivered"}, 5_000
    assert_receive {:republished_terminal, "k1", ^seq}
    assert eventually(fn -> is_integer(published_at(ctx.db, seq)) end)
  end

  test "a refused publication reread defers the pass and leaves the terminal owed", ctx do
    parent = self()
    proxy = start_supervised!({PublicationReadRefusalDB, ctx.db})

    manager =
      start_supervised!(
        {LaneManager,
         db: proxy,
         lane_sup: ctx.lane_sup,
         task_sup: ctx.task_sup,
         runner: fn _ -> {:ok, %{text: "done"}} end,
         interval: 60_000,
         terminal_publisher: fn row -> send(parent, {:frame, row.seq, row.status}) end,
         on_terminal: fn session_key, terminal_seq ->
           send(parent, {:notified, session_key, terminal_seq})
         end,
         name: :"mgr_#{System.unique_integer([:positive])}"}
      )

    # Two owed terminals, read in seq order. Only the first one's reread is
    # refused; the second's would succeed.
    [first, second] =
      for key <- ["k1", "k2"] do
        seq = enqueue!(ctx.db, key, "owed terminal")
        {:ok, turn} = Ledger.claim_next(ctx.db, key, "testhost")
        :ok = Ledger.finish(ctx.db, seq, "delivered", nil, owner_lease: turn.owner_lease)
        seq
      end

    assert first < second
    :ok = GenServer.call(proxy, {:refuse, first})

    # The refusal defers the whole pass: neither turn is published.
    :ok = LaneManager.reconcile(manager)
    :ok = LaneManager.reconcile(manager)
    refute_receive {:frame, _, _}, 200
    refute_received {:notified, _, _}
    assert published_at(ctx.db, first) == nil
    assert published_at(ctx.db, second) == nil
    assert Process.alive?(manager)

    :ok = GenServer.call(proxy, {:refuse, nil})
    :ok = LaneManager.reconcile(manager)
    assert_receive {:frame, ^first, "delivered"}
    assert_receive {:notified, "k1", ^first}
    assert_receive {:frame, ^second, "delivered"}
    assert_receive {:notified, "k2", ^second}
    assert eventually(fn -> is_integer(published_at(ctx.db, first)) end)
    assert eventually(fn -> is_integer(published_at(ctx.db, second)) end)

    :ok = LaneManager.reconcile(manager)
    refute_receive {:notified, _, _}, 200
  end

  # The backstop, driven by the reconciler exactly as a real orphan is: the scan
  # feeds a session whose queued work no claim can reach, the lane names the
  # cause instead of nudging forever, and the named terminal rides the SAME
  # at-least-once publication every other terminal rides. Nothing here should
  # fire once `enqueue_in_txn/2`'s guard is in place — this proves the rows
  # ALREADY in a database written before it are resolved rather than swept.
  test "the reconciler resolves a queued turn nobody can claim instead of nudging it forever",
       ctx do
    parent = self()

    :ok =
      DB.execute(ctx.db, """
        INSERT INTO turns (sessionKey, messageId, origin, prompt, createdAt)
        VALUES ('agent:main:clawline:carla:main', 'm_orphan', 'process:tightbeam',
                'an orphan prompt', 1)
      """)

    {:ok, [[seq]]} = DB.query(ctx.db, "SELECT seq FROM turns WHERE messageId = 'm_orphan'")

    {:ok, mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: fn _ -> {:ok, %{}} end,
        interval: 60_000,
        terminal_publisher: fn row ->
          send(parent, {:published, row.seq, row.status, row.error})
        end,
        on_terminal: fn _key, _seq -> :ok end,
        name: :"mgr_#{System.unique_integer([:positive])}"
      )

    :ok = LaneManager.reconcile(mgr)
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)
    :ok = LaneManager.reconcile(mgr)

    assert_receive {:published, ^seq, "failed", error}
    assert error =~ "no session row"
    assert Ledger.non_terminal_older_than(ctx.db, -1) == []
  end

  test "provider error with a foreign-held assignment cannot strand the lane", ctx do
    parent = self()

    :ok =
      DB.execute(ctx.db, """
      INSERT INTO assignments
        (id,subject,holderKey,openedBySession,openedAt,state,holderHarness,holderProvider)
      VALUES ('asg_foreign','foreign assignment','k2','k2',1,'open','claude','anthropic')
      """)

    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: "k1",
        message_id: "m_foreign_provider",
        origin: "user:t",
        prompt: "provider error",
        assignment_id: "asg_foreign"
      })

    session = Tightbeam.Org.get(ctx.db, "k1")

    runner = fn turn ->
      if turn.seq == seq do
        {:error,
         %{
           reason: %{"data" => %{"codexErrorInfo" => "usageLimitExceeded"}},
           terminal_publish: fn terminal -> send(parent, {:provider_terminal, terminal}) end,
           record_in_txn: fn txn ->
             HarnessHealth.observe_turn_failure_in_txn(
               txn,
               session,
               %{seq: seq, session_key: "k1", origin: "user:t"},
               "provider",
               %{"data" => %{"codexErrorInfo" => "usageLimitExceeded"}}
             )

             raise "simulated finalize bookkeeping crash"
           end
         }}
      else
        send(parent, :provider_survivor_ran)
        {:ok, %{text: "survivor"}}
      end
    end

    enqueue!(ctx.db, "k1", "survivor")

    {:ok, mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: :lane_finalize_recurrence_mgr
      )

    :ok = LaneManager.reconcile(mgr)
    assert_receive :provider_survivor_ran
    assert_receive {:provider_terminal, "failed"}
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)

    finalize_events =
      EventLog.lifecycle_events(ctx.db)
      |> Enum.filter(&(&1.subject == "k1:#{seq}"))
      |> Enum.map(& &1.kind)

    assert "turn_finalize_transaction_failed" in finalize_events
    refute "turn_finalize_fallback_failed" in finalize_events

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='terminal_committed' AND outcome='failed'",
               [seq]
             )

    assert {:ok, [["failed", error]]} =
             DB.query(ctx.db, "SELECT status,error FROM turns WHERE seq=?1", [seq])

    assert error =~ "usageLimitExceeded"

    assert {:ok, []} =
             DB.query(
               ctx.db,
               "SELECT assignmentId FROM harness_health_observations WHERE correlationId=?1",
               ["harness-turn:#{seq}:rate-limit-dead"]
             )
  end

  test "an unknown terminal retries its required partial reply inside the winning CAS", ctx do
    parent = self()
    {:ok, attempts} = Agent.start_link(fn -> 0 end)
    seq = enqueue!(ctx.db, "k1", "partial cancelled reply")

    runner = fn _turn ->
      {:error,
       %{
         reason: {:interrupted_outcome_unknown, :antigravity_prompt_cancelled},
         terminal: "failed_unknown",
         record_required: true,
         terminal_publish: fn terminal -> send(parent, {:partial_terminal, terminal}) end,
         record_in_txn: fn txn ->
           attempt = Agent.get_and_update(attempts, fn count -> {count + 1, count + 1} end)

           {:appended, _} =
             Projection.append_in_txn(txn, %{
               session_key: "k1",
               role: "assistant",
               sender: "tightbeam",
               content: "Useful partial reply."
             })

           if attempt == 1, do: raise("first partial reply transaction fails")
           fn -> send(parent, :partial_committed) end
         end
       }}
    end

    {:ok, _mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: :lane_required_partial_reply_mgr
      )

    assert_receive :partial_committed
    assert_receive {:partial_terminal, "failed_unknown"}
    assert Agent.get(attempts, & &1) == 2

    assert {:ok, [["failed_unknown"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert Enum.count(
             Projection.list_after(ctx.db, "k1", nil, 50),
             &(&1.content == "Useful partial reply.")
           ) == 1

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='terminal_committed'",
               [seq]
             )
  end

  test "finalize preparation failures remain eligible for abandoned-owner recovery", ctx do
    parent = self()
    {:ok, runs} = Agent.start_link(fn -> [] end)
    first = enqueue!(ctx.db, "k1", "normal finalize failure")
    second = enqueue!(ctx.db, "k1", "crash finalize failure")
    later = enqueue!(ctx.db, "k1", "later eligible")

    runner = fn turn ->
      Agent.update(runs, &[turn.seq | &1])

      case turn.prompt do
        "normal finalize failure" ->
          send(parent, {:finalize_ready, turn.seq, self()})
          receive do: (:release_finalize -> {:ok, %{text: "normal"}})

        "crash finalize failure" ->
          send(parent, {:finalize_ready, turn.seq, self()})
          receive do: (:release_finalize -> raise "simulated task crash")

        "later eligible" ->
          send(parent, {:later_ready, turn.seq, self()})

          receive do
            :release_later ->
              send(parent, {:later_ran, turn.seq})
              {:ok, %{text: "later"}}
          end
      end
    end

    {:ok, mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        terminal_publisher: fn row ->
          send(parent, {:recovery_published, Map.get(row, :seq), row.status, row.error})
        end,
        name: :lane_finalize_preparation_recovery_mgr
      )

    assert_receive {:finalize_ready, ^first, first_pid}
    first_trigger = "block_finalize_#{first}"

    :ok =
      DB.execute(ctx.db, """
      CREATE TRIGGER #{first_trigger}
      BEFORE UPDATE OF status ON turns
      WHEN OLD.seq = #{first} AND OLD.status = 'running' AND NEW.status != 'running'
      BEGIN
        SELECT RAISE(ABORT, 'simulated finalize preparation failure');
      END;
      """)

    send(first_pid, :release_finalize)

    assert eventually(fn ->
             finalize_events =
               EventLog.lifecycle_events(ctx.db)
               |> Enum.filter(&(&1.subject == "k1:#{first}"))
               |> Enum.map(& &1.kind)
               |> Enum.sort()

             finalize_events == [
               "turn_finalize_fallback_failed",
               "turn_finalize_transaction_failed"
             ]
           end)

    assert {:ok, [["running", first_owner]]} =
             DB.query(ctx.db, "SELECT status,owner FROM turns WHERE seq=?1", [first])

    :ok = DB.execute(ctx.db, "DROP TRIGGER #{first_trigger}")
    :ok = LaneManager.reconcile(mgr)
    assert_receive {:finalize_ready, ^second, second_pid}

    second_trigger = "block_finalize_#{second}"

    :ok =
      DB.execute(ctx.db, """
      CREATE TRIGGER #{second_trigger}
      BEFORE UPDATE OF status ON turns
      WHEN OLD.seq = #{second} AND OLD.status = 'running' AND NEW.status != 'running'
      BEGIN
        SELECT RAISE(ABORT, 'simulated finalize preparation failure');
      END;
      """)

    :ok = LaneManager.reconcile(mgr)
    assert_receive {:recovery_published, ^first, "failed_unknown", first_error}
    assert first_error == "interrupted: outcome unknown"

    send(second_pid, :release_finalize)

    assert eventually(fn ->
             finalize_events =
               EventLog.lifecycle_events(ctx.db)
               |> Enum.filter(&(&1.subject == "k1:#{second}"))
               |> Enum.map(& &1.kind)
               |> Enum.sort()

             finalize_events == [
               "turn_finalize_fallback_failed",
               "turn_finalize_transaction_failed"
             ]
           end)

    assert {:ok, [["running", second_owner]]} =
             DB.query(ctx.db, "SELECT status,owner FROM turns WHERE seq=?1", [second])

    :ok = DB.execute(ctx.db, "DROP TRIGGER #{second_trigger}")
    :ok = LaneManager.reconcile(mgr)
    assert_receive {:later_ready, ^later, later_pid}
    :ok = LaneManager.reconcile(mgr)
    assert_receive {:recovery_published, ^second, "failed_unknown", second_error}
    assert second_error == "interrupted: outcome unknown"

    send(later_pid, :release_later)
    assert_receive {:later_ran, ^later}
    :ok = LaneManager.reconcile(mgr)
    assert_receive {:recovery_published, nil, "delivered", nil}
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)

    assert {:ok, [["failed_unknown", ^first_owner]]} =
             DB.query(ctx.db, "SELECT status,owner FROM turns WHERE seq=?1", [first])

    assert {:ok, [["failed_unknown", ^second_owner]]} =
             DB.query(ctx.db, "SELECT status,owner FROM turns WHERE seq=?1", [second])

    assert Agent.get(runs, &Enum.sort/1) == Enum.sort([first, second, later])
  end

  test "operator clear uses the real Gateway terminal publication and acknowledges once", ctx do
    parent = self()

    seq = enqueue!(ctx.db, "k1", "gateway clear")
    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(ctx.db, "k1", "dead-owner")
    scheduler = :"wake_scheduler_#{System.unique_integer([:positive])}"
    Process.register(self(), scheduler)

    {:ok, lane_pid} =
      SessionLane.start_link(
        session_key: "k1",
        db: ctx.db,
        task_sup: ctx.task_sup,
        wake_scheduler: scheduler,
        runner: fn _ -> flunk("cleared turns must not invoke the provider runner") end,
        terminal_publisher: Gateway.terminal_publisher_for_test(ctx.db),
        on_terminal: fn session_key, terminal_seq ->
          send(parent, {:clear_terminal, session_key, terminal_seq})
        end
      )

    on_exit(fn -> if Process.alive?(lane_pid), do: GenServer.stop(lane_pid) end)

    hub = start_supervised!({Tightbeam.Firehose.Hub, name: Tightbeam.Firehose.Hub})

    :ok =
      Tightbeam.Firehose.Hub.register(hub, self(), %{
        mode: :all,
        db: ctx.db,
        user_id: "lane-observer",
        is_admin: true
      })

    assert {:ok, %{seq: ^seq, replayed: false, error: error}} =
             SessionLane.clear_stranded(
               "k1",
               seq,
               "provider outcome unknown",
               "gateway-clear",
               "user:t"
             )

    assert error == "operator cleared stranded turn: provider outcome unknown"

    # The terminal state reaches the change stream and the stored turn.
    assert %{"payload" => %{"status" => "failed_unknown", "error" => ^error}} =
             await_turn_ended!(hub, seq)

    assert_receive {:"$gen_cast", {:recipient_ready, "k1"}}
    assert_receive {:clear_terminal, "k1", ^seq}

    assert {:ok, [[published_at]]} =
             DB.query(ctx.db, "SELECT publishedAt FROM turns WHERE seq=?1", [seq])

    assert is_integer(published_at)

    assert Enum.any?(
             Projection.list_after(ctx.db, "k1", nil, 100),
             &(&1.content =~ "side effects are UNKNOWN")
           )

    assert {:ok, %{seq: ^seq, replayed: true}} =
             SessionLane.clear_stranded(
               "k1",
               seq,
               "provider outcome unknown",
               "gateway-clear",
               "user:t"
             )

    refute_receive {:clear_terminal, "k1", ^seq}, 100
  end

  test "periodic reconciliation replaces an abandoned generation and fences late finalize", ctx do
    parent = self()
    {:ok, agent} = Agent.start_link(fn -> [] end)

    {:ok, _mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: recording_runner(agent),
        interval: 20,
        terminal_publisher: fn row ->
          send(parent, {:periodic_terminal, row.status, row.message_id})
        end,
        name: :"lane_periodic_replacement_#{System.unique_integer([:positive])}"
      )

    first = enqueue!(ctx.db, "k1", "abandoned periodic")

    {:ok, [[first_message_id]]} =
      DB.query(ctx.db, "SELECT messageId FROM turns WHERE seq=?1", [first])

    assert {:ok, %{seq: ^first}} = Ledger.claim_next(ctx.db, "k1", "dead-generation")
    second = enqueue!(ctx.db, "k1", "replacement periodic")

    {:ok, [[second_message_id]]} =
      DB.query(ctx.db, "SELECT messageId FROM turns WHERE seq=?1", [second])

    assert eventually(fn -> Agent.get(agent, &Enum.reverse(&1)) == ["replacement periodic"] end)
    assert_receive {:periodic_terminal, "delivered", ^second_message_id}, 5_000
    assert_receive {:periodic_terminal, "failed_unknown", ^first_message_id}, 5_000

    assert {:ok, [["failed_unknown", "dead-generation"]]} =
             DB.query(ctx.db, "SELECT status,owner FROM turns WHERE seq=?1", [first])

    assert {:ok, [["delivered", replacement_owner]]} =
             DB.query(ctx.db, "SELECT status,owner FROM turns WHERE seq=?1", [second])

    assert replacement_owner =~ "lane:"
    refute replacement_owner == "dead-generation"
    assert :already_terminal = Ledger.finish(ctx.db, first, "delivered")
    refute_receive {:periodic_terminal, "failed_unknown", ^first_message_id}, 100
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)
  end

  test "reconciliation reaps an abandoned owner and makes the next turn eligible", ctx do
    first = enqueue!(ctx.db, "k1", "abandoned")
    assert {:ok, %{seq: ^first}} = Ledger.claim_next(ctx.db, "k1", "dead-owner")
    second = enqueue!(ctx.db, "k1", "replacement")
    {:ok, agent} = Agent.start_link(fn -> [] end)

    {:ok, mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: recording_runner(agent),
        interval: 60_000,
        name: :lane_reaper_mgr
      )

    :ok = LaneManager.reconcile(mgr)
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)
    assert Agent.get(agent, &Enum.reverse(&1)) == ["replacement"]

    assert {:ok, [["failed_unknown"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [first])

    assert {:ok, [["delivered"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [second])
  end

  test "committed clear replay precedes active successor refusal", ctx do
    first = enqueue!(ctx.db, "k1", "already cleared")
    assert {:ok, %{seq: ^first}} = Ledger.claim_next(ctx.db, "k1", "dead-owner")

    assert {:ok, %{seq: ^first, replayed: false}} =
             Ledger.clear_stranded(
               ctx.db,
               "k1",
               first,
               "provider outcome lost",
               "clear-replay",
               "user:t"
             )

    parent = self()
    second = enqueue!(ctx.db, "k1", "active successor")

    runner = fn _turn ->
      send(parent, {:successor_active, self()})

      receive do
        :release_successor -> {:ok, %{text: "successor"}}
      end
    end

    {:ok, mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: :lane_clear_replay_mgr
      )

    :ok = LaneManager.reconcile(mgr)
    assert_receive {:successor_active, successor_pid}

    assert {:ok, %{seq: ^first, replayed: true}} =
             SessionLane.clear_stranded(
               "k1",
               first,
               "provider outcome lost",
               "clear-replay",
               "user:t"
             )

    assert {:error, %{code: "idempotency_key_conflict"}} =
             SessionLane.clear_stranded("k1", first, "different reason", "clear-replay", "user:t")

    assert {:error, %{code: "turn_active"}} =
             SessionLane.clear_stranded(
               "k1",
               first,
               "provider outcome lost",
               "clear-new",
               "user:t"
             )

    assert {:ok, [["running"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [second])

    send(successor_pid, :release_successor)
    assert eventually(fn -> Ledger.pending_sessions(ctx.db) == [] end)

    assert {:ok, [["delivered"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [second])
  end

  test "operator clear refuses an active owner", ctx do
    parent = self()
    seq = enqueue!(ctx.db, "k1", "active")

    runner = fn _turn ->
      send(parent, {:active_turn_started, self()})

      receive do
        :release_active -> {:ok, %{text: "released"}}
      end
    end

    {:ok, mgr} =
      LaneManager.start_link(
        db: ctx.db,
        lane_sup: ctx.lane_sup,
        task_sup: ctx.task_sup,
        runner: runner,
        interval: 60_000,
        name: :lane_active_refusal_mgr
      )

    :ok = LaneManager.reconcile(mgr)
    assert_receive {:active_turn_started, task_pid}

    assert {:error, %{code: "turn_active"}} =
             SessionLane.clear_stranded("k1", seq, "operator check", "active-clear", "user:t")

    assert {:ok, [["running"]]} = DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [seq])

    send(task_pid, :release_active)
  end
end
