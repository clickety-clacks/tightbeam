defmodule Tightbeam.LedgerTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, Ledger}

  defmodule UnconfirmedClaimDB do
    use GenServer
    def start_link(db), do: GenServer.start_link(__MODULE__, db)
    def init(db), do: {:ok, %{db: db, inject: true}}

    def handle_call(
          {:transaction_then, prepare, after_commit, opts},
          _from,
          %{inject: true} = state
        ) do
      injected = fn txn ->
        prepare.(txn)
        # Deliberately close this synthetic transaction before its owner can
        # certify rollback. The claim is durable, but no runner was called.
        Tightbeam.DB.Txn.q(txn, "COMMIT")
        raise "deterministic unconfirmed claim outcome"
      end

      reply =
        GenServer.call(state.db, {:transaction_then, injected, after_commit, opts}, :infinity)

      {:reply, reply, %{state | inject: false}}
    end

    def handle_call(request, _from, state),
      do: {:reply, GenServer.call(state.db, request, :infinity), state}
  end

  setup do
    name = :"db_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: name})
    :ok = ensure_all_schemas(name)
    create_test_sessions(name)
    %{db: name}
  end

  defp create_test_sessions(db) do
    :ok =
      DB.execute(db, """
      INSERT INTO sessions
        (sessionKey, displayName, ownerUserId, origin, archetype, identityName,
         harness, provider, model, thinkingLevel, modelContext, createdAt, updatedAt)
      VALUES
        ('k1', 'K1', 'carla', 'user:carla', 'default', 'default',
         'claude', 'anthropic', 'claude-sonnet-5', 'medium', NULL, 1, 1),
        ('k2', 'K2', 'carla', 'user:carla', 'default', 'default',
         'claude', 'anthropic', 'claude-sonnet-5', 'medium', NULL, 1, 1);
      """)
  end

  defp enqueue!(db, sk, prompt, opts \\ []) do
    {:ok, seq} =
      Ledger.enqueue(db, %{
        session_key: sk,
        message_id: Keyword.get(opts, :message_id, "s_#{System.unique_integer([:positive])}"),
        origin: "user:test",
        prompt: prompt,
        wake_id: Keyword.get(opts, :wake_id)
      })

    seq
  end

  test "an uncertain committed claim is reconciled, never parked or claimed twice", %{db: db} do
    seq = enqueue!(db, "k1", "uncertain claim")
    proxy = start_supervised!({UnconfirmedClaimDB, db})

    assert {:claim_reconcile, ^seq} = Ledger.claim_next(proxy, "k1", "lane")

    assert {:ok, [["running", diagnostic]]} =
             DB.query(db, "SELECT status,error FROM turns WHERE seq=?1", [seq])

    assert diagnostic =~ "deterministic unconfirmed claim outcome"
    assert is_nil(Ledger.claim_hold(db, "k1"))
    assert :busy = Ledger.claim_next(db, "k1", "lane")

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='claimed'",
               [seq]
             )
  end

  test "successful but inconclusive outcome readback holds its head without changing claim evidence",
       %{db: db} do
    seq = enqueue!(db, "k1", "inconclusive readback")

    proxy =
      start_supervised!(
        {Tightbeam.ClaimRefusalDB, db: db, session_key: "k1", mode: :inconclusive_readback}
      )

    assert {:claim_refused, %{seq: ^seq, requiresReconciliation: true}} =
             Ledger.claim_next(proxy, "k1", "lane")

    assert {:ok, [["queued", nil, nil]]} =
             DB.query(db, "SELECT status,owner,startedAt FROM turns WHERE seq=?1", [seq])

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='claimed'",
               [seq]
             )

    assert {:claim_refused, %{seq: ^seq, requiresReconciliation: true}} =
             Ledger.claim_next(db, "k1", "replacement")
  end

  test "a failed uncertainty fence refuses subsequent attempts until the writer proves no effects",
       %{db: db} do
    seq = enqueue!(db, "k1", "failed uncertainty fence")

    proxy =
      start_supervised!(
        {Tightbeam.ClaimRefusalDB, db: db, session_key: "k1", mode: :failed_fence}
      )

    assert_raise DB.Error, ~r/claim reconciliation writer fence failed/, fn ->
      Ledger.claim_next(proxy, "k1", "lane")
    end

    assert {:error, %DB.Error{message: "benign fixture unusable writer fence"}} =
             Ledger.claim_next(proxy, "k1", "replacement-lane")

    assert {:ok, [["queued", nil]]} =
             DB.query(db, "SELECT status,error FROM turns WHERE seq=?1", [seq])

    assert {:ok, [[0]]} =
             DB.query(
               db,
               "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='claimed'",
               [seq]
             )

    :ok = GenServer.call(proxy, {:mode, :clear})
    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(proxy, "k1", "replacement-lane")
  end

  test "a generic shared callback ArgumentError is not classified as a local hold", %{db: db} do
    seq = enqueue!(db, "k1", "shared callback failure")

    proxy =
      start_supervised!({Tightbeam.ClaimRefusalDB, db: db, session_key: "k1", mode: :shared})

    assert {:error, error} = Ledger.claim_next(proxy, "k1", "lane")
    assert %ArgumentError{} = Tightbeam.ErrorDiagnostic.classified(error)
    assert is_nil(Ledger.claim_hold(db, "k1"))

    assert {:ok, [["queued", nil]]} =
             DB.query(db, "SELECT status,error FROM turns WHERE seq=?1", [seq])
  end

  for mode <- [:captured_start, :captured_wrong_assignment, :captured_wrong_seq] do
    test "captured start bridge requires selected claim attribution: #{mode}", %{db: db} do
      :ok =
        DB.execute(db, """
        INSERT INTO assignments
          (id,subject,holderKey,openedBySession,openedAt,state,holderHarness,holderProvider)
        VALUES ('asg_capture','capture','k1','k1',1,'open','claude','anthropic')
        """)

      {:ok, seq} =
        Ledger.enqueue(db, %{
          session_key: "k1",
          message_id: "capture",
          origin: "process:fixture",
          prompt: "capture",
          assignment_id: "asg_capture"
        })

      proxy =
        start_supervised!(
          {Tightbeam.ClaimRefusalDB, db: db, session_key: "k1", mode: unquote(mode)}
        )

      if unquote(mode) == :captured_start do
        assert {:claim_refused, %{seq: ^seq}} = Ledger.claim_next(proxy, "k1", "lane")
        assert %{seq: ^seq} = Ledger.claim_hold(db, "k1")
      else
        assert {:error, error} = Ledger.claim_next(proxy, "k1", "lane")

        assert %Tightbeam.RowReactions.CapturedAssignmentStartInvalid{} =
                 Tightbeam.ErrorDiagnostic.classified(error)

        assert is_nil(Ledger.claim_hold(db, "k1"))
      end

      assert {:ok, [["queued"]]} = DB.query(db, "SELECT status FROM turns WHERE seq=?1", [seq])
    end
  end

  test "projections work before provider account storage is installed", %{db: db} do
    alias Tightbeam.StateResources

    assert {:ok, []} =
             DB.query(db, "SELECT 1 FROM sqlite_schema WHERE name='provider_accounts'")

    {:appended, message} =
      Tightbeam.Projection.append(db, %{
        session_key: "k1",
        role: "user",
        content: "legacy transcript",
        sender: "user:fixture"
      })

    seq = enqueue!(db, "k1", "legacy turn", message_id: message.id)
    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(db, "k1", "lane")

    refute Map.has_key?(StateResources.session(StateResources.query_session(db, "k1")), "accountId")
    refute Map.has_key?(StateResources.turn(StateResources.query_turn_by_seq(db, seq)), "accountId")
    refute Map.has_key?(StateResources.message(StateResources.query_message(db, message.id)), "accountId")
  end

  test "claim pins the selected account and a null selection keeps the next turn queued", %{
    db: db
  } do
    alias Tightbeam.ProviderAccounts

    :ok = ProviderAccounts.ensure_schema(db)
    :ok = ProviderAccounts.ensure_pointer_schema(db)

    assert {:ok, []} =
             DB.query(db, "UPDATE sessions SET host = 'fixture-host' WHERE sessionKey = 'k1'")

    {:ok, first} =
      ProviderAccounts.onboarding_target(
        db,
        "fixture-host",
        "anthropic",
        "claude",
        "new",
        "First"
      )

    {:ok, second} =
      ProviderAccounts.onboarding_target(
        db,
        "fixture-host",
        "anthropic",
        "claude",
        "new",
        "Second"
      )

    first_id = first["id"]
    second_id = second["id"]
    identity = %{"identityReason" => "not_exposed_by_provider"}
    assert {:ok, :ok} = ProviderAccounts.mark_signed_in(db, first_id, identity)
    assert {:ok, :ok} = ProviderAccounts.mark_signed_in(db, second_id, identity)
    assert {:ok, {:ok, 1}} = ProviderAccounts.use_account(db, first_id, 0)

    {:appended, message} =
      Tightbeam.Projection.append(db, %{
        session_key: "k1",
        role: "user",
        content: "pin the account",
        sender: "user:fixture"
      })

    seq = enqueue!(db, "k1", "pin the account", message_id: message.id)

    assert {:ok, %{seq: ^seq, account_id: ^first_id, account_slot: ^first_id} = turn} =
             Ledger.claim_next(db, "k1", "lane", true)

    assert {:ok, {:ok, 2}} = ProviderAccounts.use_account(db, second_id, 1)

    assert {:ok, [[^first_id]]} =
             DB.query(db, "SELECT accountId FROM turns WHERE seq = ?1", [seq])

    row = Tightbeam.StateResources.query_turn_by_seq(db, seq)
    projected = Tightbeam.StateResources.turn(row)
    assert %{"accountId" => ^first_id, "accountLabel" => "First"} = projected
    assert Tightbeam.StateResources.item_shape_complete?("turns", projected)

    assert {:ok, event} =
             Tightbeam.TurnEvents.append_assistant_segment(
               db,
               "k1",
               seq,
               "fixture-reply",
               %{"type" => "text", "text" => "reply"}
             )

    projected_event =
      db
      |> Tightbeam.StateResources.query_turn_event(event.id)
      |> Tightbeam.StateResources.turn_event()

    assert %{"accountId" => ^first_id, "accountLabel" => "First"} = projected_event
    assert Tightbeam.StateResources.item_shape_complete?("turn events", projected_event)

    session =
      db |> Tightbeam.StateResources.query_session("k1") |> Tightbeam.StateResources.session()

    assert %{"accountId" => ^first_id, "accountLabel" => "First"} = session
    assert Tightbeam.StateResources.item_shape_complete?("sessions", session)

    transcript =
      db
      |> Tightbeam.StateResources.query_message(message.id)
      |> Tightbeam.StateResources.message()

    assert %{"accountId" => ^first_id, "accountLabel" => "First"} = transcript
    assert Tightbeam.StateResources.item_shape_complete?("transcript messages", transcript)
    Tightbeam.Org.append_pointer(db, "k1", "fixture-conversation", "created")

    assert :ok =
             ProviderAccounts.record_pointer_account(db, "k1", "fixture-conversation", first_id)

    assert ProviderAccounts.pointer_account(db, "k1") == first_id

    assert {:error, :account_pointer_changed} =
             ProviderAccounts.record_pointer_account(db, "k1", "wrong-conversation", second_id)

    assert {:error, :account_pointer_changed} =
             ProviderAccounts.record_pointer_account(db, "k1", "fixture-conversation", second_id)

    assert :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: turn.owner_lease)

    assert {:ok, :ok} = ProviderAccounts.set_enabled(db, second_id, false)
    queued = enqueue!(db, "k1", "hold this")
    assert :held = Ledger.claim_next(db, "k1", "lane", true)

    assert {:ok, [[^first_id]]} =
             DB.query(db, "SELECT accountId FROM turns WHERE seq = ?1", [seq])

    assert {:ok, {:ok, 3}} =
             DB.transaction(db, fn txn ->
               ProviderAccounts.choose_serving_in_txn(
                 txn,
                 "claude",
                 "fixture-host",
                 nil,
                 2,
                 "none_signed_in"
               )
             end)

    assert :held = Ledger.claim_next(db, "k1", "lane", true)

    assert {:ok, [["queued", nil]]} =
             DB.query(db, "SELECT status, accountId FROM turns WHERE seq = ?1", [queued])

    assert {:ok, %{seq: ^queued} = legacy} = Ledger.claim_next(db, "k1", "lane")
    refute Map.has_key?(legacy, :account_id)
  end

  # wi_0b608f33: a lane asks for the next turn every time a turn ends, in the
  # database writer. Finding it, or finding there is none, must go through the
  # pending-turns index, not walk every turn the session ever had: on a large
  # org a busy session has tens of thousands of finished turns.
  test "claiming the next turn reads only pending turns, not the session's history",
       %{db: db} do
    for _ <- 1..3 do
      seq = enqueue!(db, "k1", "history")
      {:ok, turn} = Ledger.claim_next(db, "k1", "lane")
      :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: turn.owner_lease)
    end

    {:ok, :ok} =
      DB.transaction(db, fn txn ->
        for n <- 1..200 do
          Tightbeam.EventLog.append_event_in_txn(
            txn,
            "verb",
            "unrelated-audit",
            "process:fixture",
            "k1",
            %{n: n},
            {:process, "fixture"},
            n
          )

          Tightbeam.EventLog.append_event_in_txn(
            txn,
            "verb",
            "resume-claim-committed",
            "process:fixture",
            "k1",
            JSON.encode!(%{turnSeq: -n, ownerLease: "fixture"}),
            {:process, "fixture"},
            n
          )
        end

        :ok
      end)

    enqueue!(db, "k1", "next")

    assert {{:ok, turn}, claimed} =
             traced_queries(db, fn -> Ledger.claim_next(db, "k1", "lane") end)

    assert {:busy, busy} = traced_queries(db, fn -> Ledger.claim_next(db, "k1", "lane") end)
    :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert {:none, empty} = traced_queries(db, fn -> Ledger.claim_next(db, "k1", "lane") end)

    turn_lookups =
      Enum.filter(claimed ++ busy ++ empty, fn {sql, _params} ->
        sql =~
          ~r/FROM turns(\s+AS t|\s+INDEXED BY turns_pending)?\s+WHERE\s+(t\.)?sessionKey\s*=\s*\?1/
      end)

    assert turn_lookups != []

    receipt_lookups =
      Enum.filter(claimed, fn {sql, _} ->
        sql =~ "FROM events" and sql =~ "resume-claim-committed"
      end)

    assert receipt_lookups != [], "must capture the actual ordinary-claim receipt absence query"

    for {sql, params} <- receipt_lookups do
      {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, params)
      details = Enum.map_join(plan, "\n", &List.last/1)
      assert details =~ "SEARCH events USING INDEX events_resume_claim_turn", details
      assert details =~ "sessionKey=? AND <expr>=?", details
      refute details =~ "USING INDEX events_session", details
    end

    for {sql, params} <- turn_lookups do
      {:ok, plan} = DB.query(db, "EXPLAIN QUERY PLAN " <> sql, params)
      details = Enum.map_join(plan, "\n", &List.last/1)

      refute details =~ "turns_session",
             "walks the session's turn history:\n#{sql}\n#{details}"
    end
  end

  for legacy <- [false, true] do
    test "resume writer stores a JSON receipt readable by the exact lookup, legacy=#{legacy}", %{
      db: db
    } do
      seq = enqueue!(db, "k1", "receipt encoding")

      if unquote(legacy) do
        {:ok, _} =
          DB.query(db, "UPDATE turn_lifecycle_epoch SET firstTurnSeq=?1 WHERE singleton=1", [
            seq + 1
          ])
      end

      proxy =
        start_supervised!({Tightbeam.ClaimRefusalDB, db: db, session_key: "k1", mode: :local})

      assert {:claim_refused, %{seq: ^seq}} = Ledger.claim_next(proxy, "k1", "lane")
      :ok = GenServer.call(proxy, {:mode, :clear})

      assert {:ok, %{seq: ^seq, owner_lease: lease}} =
               Ledger.claim_next(proxy, "k1", "lane", %{
                 seq: seq,
                 assignment_id: nil,
                 principal: {:process, "fixture"}
               })

      assert {:ok, [[payload]]} =
               DB.query(
                 db,
                 "SELECT payload FROM events WHERE sessionKey='k1' AND verb='resume-claim-committed'"
               )

      assert %{"v" => 1, "turnSeq" => ^seq, "ownerLease" => ^lease} = JSON.decode!(payload)

      assert {:ok, [["running", nil, "process:fixture"]]} =
               Ledger.claim_resume_receipt(db, "k1", seq)

      if unquote(legacy),
        do:
          assert(
            {:ok, [[0]]} =
              DB.query(db, "SELECT count(*) FROM turn_lifecycle_events WHERE turnSeq=?1", [seq])
          )
    end
  end

  test "a queued head with a recovery receipt remains inconclusive on public replay", %{db: db} do
    seq = enqueue!(db, "k1", "held receipt")

    {:ok, _} =
      DB.transaction(db, fn txn ->
        Tightbeam.EventLog.append_event_in_txn(
          txn,
          "verb",
          "resume-claim-committed",
          "process:fixture",
          "k1",
          JSON.encode!(%{v: 1, turnSeq: seq, ownerLease: "synthetic-receipt"}),
          {:process, "fixture"},
          1
        )
      end)

    assert {:claim_refused, %{seq: ^seq, requiresReconciliation: true}} =
             Ledger.claim_next(db, "k1", "lane")

    original = Ledger.claim_hold(db, "k1")
    handler = Tightbeam.Gateway.handlers(%{db: db})["resume-claim"]
    call = %{params: %{session_key: "k1", turn_seq: seq}, principal: {:process, "fixture"}}

    assert %{ok: false, disposition: "reconciliation_required", turnStatus: "queued"} =
             handler.(call)

    assert Ledger.claim_hold(db, "k1") == original

    assert {:ok, [["queued", nil, nil]]} =
             DB.query(db, "SELECT status,owner,startedAt FROM turns WHERE seq=?1", [seq])
  end

  # Every statement the database owner runs while `fun` runs.
  defp traced_queries(db, fun) do
    owner = GenServer.whereis(db)
    :erlang.trace(owner, true, [:call, {:tracer, self()}])
    :erlang.trace_pattern({DB, :run_query, 3}, true, [:global])

    result =
      try do
        fun.()
      after
        :erlang.trace_pattern({DB, :run_query, 3}, false, [:global])
        :erlang.trace(owner, false, [:call])
      end

    {result, traced_statements([])}
  end

  defp traced_statements(acc) do
    receive do
      {:trace, _pid, :call, {DB, :run_query, [_conn, sql, params]}} ->
        traced_statements([{sql, params} | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end

  test "ordinary terminals without prewrite evidence commit once", %{db: db} do
    for terminal <- ~w(delivered canceled failed failed_unknown),
        evidence_opts <- [[], [prewrite_evidence: nil]] do
      seq = enqueue!(db, "k1", "ordinary #{terminal}")
      assert {:ok, turn} = Ledger.claim_next(db, "k1", "owner")
      opts = [owner_lease: turn.owner_lease] ++ evidence_opts

      assert :ok = Ledger.finish(db, seq, terminal, nil, opts)
      assert :already_terminal = Ledger.finish(db, seq, terminal, nil, opts)

      assert {:ok, [[^terminal]]} = DB.query(db, "SELECT status FROM turns WHERE seq=?1", [seq])

      assert {:ok, [[1]]} =
               DB.query(
                 db,
                 "SELECT COUNT(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='terminal_committed'",
                 [seq]
               )
    end

    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM wake_retry_attempts")
  end

  test "non-nil invalid prewrite evidence refuses before changing the terminal", %{db: db} do
    seq = enqueue!(db, "k1", "invalid prewrite evidence")
    assert {:ok, turn} = Ledger.claim_next(db, "k1", "owner")

    for evidence <- [false, %{}, %{"disposition" => "not_dispatched"}] do
      assert {:error, %DB.Error{message: message}} =
               DB.transaction(db, fn txn ->
                 Ledger.finish_in_txn(txn, seq, "failed", "not dispatched",
                   owner_lease: turn.owner_lease,
                   prewrite_evidence: evidence
                 )
               end)

      assert message =~ "notice_prewrite_restoration_refused"

      assert {:ok, [["running", nil]]} =
               DB.query(db, "SELECT status,endedAt FROM turns WHERE seq=?1", [seq])

      assert {:ok, [["claimed"]]} =
               DB.query(db, "SELECT kind FROM turn_lifecycle_events WHERE turnSeq=?1", [seq])
    end
  end

  test "a foreign claim lease rolls back terminal state and lifecycle evidence", %{db: db} do
    seq = enqueue!(db, "k1", "lease-fenced terminal")
    assert {:ok, turn} = Ledger.claim_next(db, "k1", "owner")

    assert {:error, %Tightbeam.TurnLifecycle.WriteError{code: :stale_owner_lease}} =
             DB.transaction(db, fn txn ->
               Ledger.finish_in_txn(txn, seq, "delivered", nil, owner_lease: "foreign-owner")
             end)

    assert {:ok, [["running", nil]]} =
             DB.query(db, "SELECT status,endedAt FROM turns WHERE seq=?1", [seq])

    assert {:ok, [["claimed"]]} =
             DB.query(db, "SELECT kind FROM turn_lifecycle_events WHERE turnSeq=?1", [seq])

    assert :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: turn.owner_lease)

    assert {:ok, [[1]]} =
             DB.query(
               db,
               "SELECT COUNT(*) FROM turn_lifecycle_events WHERE turnSeq=?1 AND kind='terminal_committed'",
               [seq]
             )
  end

  test "dispatch evidence rejects a different adapter generation without recording it", %{db: db} do
    seq = enqueue!(db, "k1", "generation-fenced dispatch")
    assert {:ok, turn} = Ledger.claim_next(db, "k1", "owner")
    assert {:ok, _} = DB.query(db, "UPDATE turns SET adapterGen=2 WHERE seq=?1", [seq])

    event = %{
      event_key: "prompt:dispatched",
      producer_event_id: "request:7",
      kind: "prompt_dispatched",
      stage: "prompt",
      outcome: "dispatched",
      cause: "acp:port-write",
      principal: "process:tightbeam",
      owner_lease: turn.owner_lease,
      adapter_gen: 1,
      acp_request_id: 7,
      detail: %{v: 1}
    }

    assert {:error, {:turn_lifecycle_write_rejected, :generation_mismatch}} =
             Tightbeam.TurnLifecycle.append(db, seq, event)

    assert {:ok, [["claimed"]]} =
             DB.query(db, "SELECT kind FROM turn_lifecycle_events WHERE turnSeq=?1", [seq])

    assert :ok = Tightbeam.TurnLifecycle.append(db, seq, %{event | adapter_gen: 2})
  end

  test "Firehose terminal publication follows winning commit and excludes rollback and replay", %{
    db: db
  } do
    alias Tightbeam.Firehose.Hub
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('carla',0,1)")
    seq = enqueue!(db, "k1", "terminal publication")
    assert {:ok, claimed} = Ledger.claim_next(db, "k1", "lane")
    :ok = DB.execute(db, "UPDATE sessions SET mechanicalStatus='running' WHERE sessionKey='k1'")
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: false})

    assert {:error, %RuntimeError{message: "rollback terminal"}} =
             DB.transaction(db, fn txn ->
               assert Ledger.finish_in_txn(txn, seq, "delivered", nil,
                        owner_lease: claimed.owner_lease
                      )

               raise "rollback terminal"
             end)

    refute_receive {:firehose_notice, _}
    assert {:ok, [["running"]]} = DB.query(db, "SELECT status FROM turns WHERE seq=?1", [seq])

    assert {:ok, [["running"]]} =
             DB.query(db, "SELECT mechanicalStatus FROM sessions WHERE sessionKey='k1'")

    assert :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: claimed.owner_lease)

    assert_receive {:firehose_notice,
                    %{"class" => "turn.ended", "refs" => refs, "payload" => payload}}

    assert refs["turnSeq"] == seq
    assert refs["sessionKey"] == "k1"
    assert payload["status"] == "delivered"
    Hub.delivered(hub, self())
    assert_receive {:firehose_notice, %{"class" => "session.updated"}}
    Hub.delivered(hub, self())

    assert {:ok, [["idle"]]} =
             DB.query(db, "SELECT mechanicalStatus FROM sessions WHERE sessionKey='k1'")

    assert :already_terminal = Ledger.finish(db, seq, "failed", "late callback")
    refute_receive {:firehose_notice, _}

    assert {:ok, [["delivered", nil]]} =
             DB.query(db, "SELECT status,error FROM turns WHERE seq=?1", [seq])
  end

  test "Firehose enqueue and claim publish mechanical state and one winning start", %{db: db} do
    alias Tightbeam.Firehose.Hub
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('carla',0,1)")
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: false})
    seq = enqueue!(db, "k1", "start publication")
    assert_receive {:firehose_notice, %{"class" => "session.updated", "payload" => session}}
    assert session["mechanicalStatus"] == "running"
    Hub.delivered(hub, self())
    assert {:ok, turn} = Ledger.claim_next(db, "k1", "lane")
    assert turn.seq == seq

    assert_receive {:firehose_notice,
                    %{"class" => "turn.started", "refs" => refs, "payload" => payload}}

    assert refs["turnSeq"] == seq
    assert payload["status"] == "running"
    Hub.delivered(hub, self())
    assert Tightbeam.Org.get(db, "k1").mechanical_status == "running"
    assert :busy = Ledger.claim_next(db, "k1", "loser")
    assert :none = Ledger.claim_next(db, "k2", "empty")
    refute_receive {:firehose_notice, _}

    assert {:ok, [["running", "lane"]]} =
             DB.query(db, "SELECT status,owner FROM turns WHERE seq=?1", [seq])
  end

  test "Firehose retirement drain preserves row commits and suppresses rollback and replay", %{
    db: db
  } do
    alias Tightbeam.Firehose.Hub
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('carla',0,1)")
    seq = enqueue!(db, "k1", "retirement")
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: false})

    assert {:error, %RuntimeError{message: "retire rollback"}} =
             DB.transaction(db, fn txn ->
               assert [^seq] = Ledger.drain_queued_for_retire_in_txn(txn, "k1", "retired")

               assert [%{domain: "turn", row_id: ^seq, field: %{new: "canceled"}}] =
                        DB.take_row_commits(txn)

               raise "retire rollback"
             end)

    refute_receive {:firehose_notice, _}

    assert {:ok, [["queued", nil]]} =
             DB.query(db, "SELECT status,endedAt FROM turns WHERE seq=?1", [seq])

    assert {:ok, [^seq]} =
             DB.transaction(db, fn txn ->
               result = Ledger.drain_queued_for_retire_in_txn(txn, "k1", "retired")

               assert [%{domain: "turn", row_id: ^seq, field: %{old: "queued", new: "canceled"}}] =
                        DB.take_row_commits(txn)

               result
             end)

    assert_receive {:firehose_notice,
                    %{"class" => "turn.ended", "refs" => refs, "payload" => payload}}

    assert refs["turnSeq"] == seq
    assert payload["status"] == "canceled"
    Hub.delivered(hub, self())

    assert {:ok, []} =
             DB.transaction(db, &Ledger.drain_queued_for_retire_in_txn(&1, "k1", "retired"))

    refute_receive {:firehose_notice, _}
  end

  test "Firehose unclaimable emits only newly failed turns and preserves active queued work", %{
    db: db
  } do
    alias Tightbeam.Firehose.Hub
    :ok = DB.execute(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('carla',0,1)")
    failed = enqueue!(db, "k1", "unclaimable")
    active = enqueue!(db, "k2", "active")
    :ok = DB.execute(db, "UPDATE sessions SET state='retired' WHERE sessionKey='k1'")
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: db, user_id: "carla", is_admin: false})
    assert [^failed] = Ledger.fail_unclaimable(db, "k1", :session_retired)

    assert_receive {:firehose_notice,
                    %{"class" => "turn.ended", "refs" => refs, "payload" => payload}}

    assert refs["turnSeq"] == failed
    assert payload["status"] == "failed"
    assert payload["error"] =~ "session retired"
    Hub.delivered(hub, self())
    assert_receive {:firehose_notice, %{"class" => "session.updated"}}
    Hub.delivered(hub, self())
    assert Tightbeam.Org.get(db, "k1").mechanical_status == "idle"
    assert [] = Ledger.fail_unclaimable(db, "k1", :session_retired)
    assert [] = Ledger.fail_unclaimable(db, "k2", :session_retired)
    refute_receive {:firehose_notice, _}
    assert {:ok, [["queued"]]} = DB.query(db, "SELECT status FROM turns WHERE seq=?1", [active])
  end

  test "seq is the authoritative execution order", %{db: db} do
    s1 = enqueue!(db, "k1", "first")
    s2 = enqueue!(db, "k1", "second")
    assert s2 > s1

    {:ok, t1} = Ledger.claim_next(db, "k1", "lane-a")
    assert t1.prompt == "first"
  end

  test "one turn per session, enforced in SQL", %{db: db} do
    enqueue!(db, "k1", "a")
    enqueue!(db, "k1", "b")

    {:ok, t} = Ledger.claim_next(db, "k1", "lane")
    assert :busy = Ledger.claim_next(db, "k1", "lane")

    :ok = Ledger.finish(db, t.seq, "delivered", nil, owner_lease: t.owner_lease)
    {:ok, t2} = Ledger.claim_next(db, "k1", "lane")
    assert t2.prompt == "b"
    assert :none = Ledger.claim_next(db, "k2", "lane")
  end

  test "exactly-one durable terminal transition (CAS)", %{db: db} do
    enqueue!(db, "k1", "a")
    {:ok, t} = Ledger.claim_next(db, "k1", "lane")

    assert :ok = Ledger.finish(db, t.seq, "delivered", nil, owner_lease: t.owner_lease)
    assert :already_terminal = Ledger.finish(db, t.seq, "failed", nil, owner_lease: t.owner_lease)
  end

  test "wakeId dedupe: at-least-once attempts, exactly-once enqueue", %{db: db} do
    assert {:ok, _} =
             Ledger.enqueue(db, %{
               session_key: "k1",
               message_id: "m1",
               origin: "system",
               prompt: "p",
               wake_id: "w_1"
             })

    assert {:error, :duplicate_wake} =
             Ledger.enqueue(db, %{
               session_key: "k1",
               message_id: "m2",
               origin: "system",
               prompt: "p",
               wake_id: "w_1"
             })
  end

  test "recovery: running turns become failed_unknown, never re-queued", %{db: db} do
    enqueue!(db, "k1", "orphan")
    {:ok, t} = Ledger.claim_next(db, "k1", "lane")

    assert [seq] = Ledger.recover_running(db)
    assert seq == t.seq
    assert Ledger.recover_running(db) == []
    # next queued work proceeds; the orphan is terminal
    enqueue!(db, "k1", "next")
    {:ok, t2} = Ledger.claim_next(db, "k1", "lane")
    assert t2.prompt == "next"
  end

  test "explicit repair appends one deduplicated attempt without rewriting the terminal", %{
    db: db
  } do
    :ok =
      DB.execute(db, """
      INSERT INTO assignments
        (id,subject,holderKey,openedBySession,openedAt,state,holderHarness,holderProvider)
      VALUES ('asg_repair','repair me','k1','k1',1,'open','claude','anthropic')
      """)

    {:ok, source_seq} =
      Ledger.enqueue(db, %{
        session_key: "k1",
        message_id: "m-repair",
        origin: "agent:test",
        prompt: "continue the same work",
        assignment_id: "asg_repair",
        job_ref: "wi_repair"
      })

    {:ok, turn} = Ledger.claim_next(db, "k1", "lane")

    :ok =
      Ledger.finish(db, source_seq, "failed", "adapter unavailable",
        owner_lease: turn.owner_lease
      )

    assert {:ok, {:appended, attempt_seq, attempt_id}} =
             Ledger.repair_terminal(db, source_seq, "asg_repair", "repair-key", "agent:test")

    assert {:ok, {:duplicate, ^attempt_seq, ^attempt_id}} =
             Ledger.repair_terminal(db, source_seq, "asg_repair", "repair-key", "agent:test")

    assert {:ok,
            [
              [^source_seq, "failed", "asg_repair", "continue the same work"],
              [^attempt_seq, "queued", "asg_repair", "continue the same work"]
            ]} =
             DB.query(
               db,
               "SELECT seq,status,assignmentId,prompt FROM turns ORDER BY seq"
             )
  end

  test "assignment repair claims before effects and replays one terminal result", %{db: db} do
    :ok =
      DB.execute(db, """
      INSERT INTO assignments
        (id,subject,holderKey,openedBySession,openedAt,state,holderHarness,holderProvider)
      VALUES
        ('asg_operation_one','repair one','k1','k1',1,'open','claude','anthropic'),
        ('asg_operation_two','repair two','k1','k1',2,'open','claude','anthropic')
      """)

    assert {:ok, {:claimed, attempt_id}} =
             Ledger.begin_assignment_repair(
               db,
               "asg_operation_one",
               "same-key",
               ~s(["restart",null]),
               "restart",
               "agent:test"
             )

    assert {:ok, {:in_progress, ^attempt_id}} =
             Ledger.begin_assignment_repair(
               db,
               "asg_operation_one",
               "same-key",
               ~s(["restart",null]),
               "restart",
               "agent:test"
             )

    result = %{ok: false, code: "repair_failed", message: "adapter stayed down"}
    assert :ok = Ledger.finish_assignment_repair(db, attempt_id, result)

    assert {:ok, {:replay, ^result}} =
             Ledger.begin_assignment_repair(
               db,
               "asg_operation_one",
               "same-key",
               ~s(["restart",null]),
               "restart",
               "agent:test"
             )

    assert {:error, :repair_key_conflict} =
             Ledger.begin_assignment_repair(
               db,
               "asg_operation_one",
               "same-key",
               ~s(["resume",null]),
               "resume",
               "agent:test"
             )

    assert {:ok, {:claimed, other_attempt_id}} =
             Ledger.begin_assignment_repair(
               db,
               "asg_operation_two",
               "same-key",
               ~s(["restart",null]),
               "restart",
               "agent:test"
             )

    assert other_attempt_id != attempt_id
  end

  test "concurrent assignment repair callers elect exactly one effect owner", %{db: db} do
    :ok =
      DB.execute(db, """
      INSERT INTO assignments
        (id,subject,holderKey,openedBySession,openedAt,state,holderHarness,holderProvider)
      VALUES ('asg_operation_race','repair race','k1','k1',1,'open','claude','anthropic')
      """)

    results =
      1..8
      |> Task.async_stream(
        fn _ ->
          Ledger.begin_assignment_repair(
            db,
            "asg_operation_race",
            "race-key",
            ~s(["restart",null]),
            "restart",
            "agent:test"
          )
        end,
        max_concurrency: 8,
        ordered: false
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, {:claimed, attempt_id}}] =
             Enum.filter(results, &match?({:ok, {:claimed, _}}, &1))

    assert Enum.count(results, &match?({:ok, {:in_progress, ^attempt_id}}, &1)) == 7
  end

  # The stamp is the WHOLE identity, in fields. A context variant and a
  # reasoning level are different questions, and a turn's provenance has to be
  # able to tell `gpt-5.6-sol` at high from the same model at medium, and from
  # its 1M-context sibling. Reading back only model+harness would pass with the
  # effort and context columns never written at all.
  test "claim stamps every field of the session's selected mind after a tune",
       %{db: db} do
    first = enqueue!(db, "k1", "before tune")

    assert {:ok, [["queued", nil, nil, nil, nil]]} = mind(db, first)

    :ok =
      DB.execute(
        db,
        """
        UPDATE sessions
        SET model='gpt-5.6-sol', thinkingLevel='high', modelContext='1m', harness='codex'
        WHERE sessionKey='k1'
        """
      )

    assert {:ok, %{seq: ^first} = claimed} = Ledger.claim_next(db, "k1", "lane")

    assert {:ok, [["running", "gpt-5.6-sol", "high", "1m", "codex"]]} = mind(db, first)

    # The trace reads TERMINAL turns — the stamp must survive terminalization.
    :ok = Ledger.finish(db, first, "delivered", nil, owner_lease: claimed.owner_lease)

    assert {:ok, [["delivered", "gpt-5.6-sol", "high", "1m", "codex"]]} = mind(db, first)
  end

  defp mind(db, seq) do
    DB.query(
      db,
      "SELECT status, model, thinkingLevel, modelContext, harness FROM turns WHERE seq = ?1",
      [seq]
    )
  end

  test "publication feed: terminal rows surface until marked published", %{db: db} do
    enqueue!(db, "k1", "a")
    {:ok, t} = Ledger.claim_next(db, "k1", "lane")
    :ok = Ledger.finish(db, t.seq, "delivered", nil, owner_lease: t.owner_lease)

    assert [%{seq: seq, status: "delivered"}] = Ledger.unpublished_terminals(db)
    :ok = Ledger.mark_published(db, seq)
    assert Ledger.unpublished_terminals(db) == []
  end

  test "reconciler feed + conservation audit", %{db: db} do
    enqueue!(db, "k1", "a")
    enqueue!(db, "k2", "b")
    assert Enum.sort(Ledger.pending_sessions(db)) == ["k1", "k2"]

    # nothing is old yet
    assert Ledger.non_terminal_older_than(db, 60_000) == []
    # everything is "old" at 0ms — the audit sees pending work
    assert length(Ledger.non_terminal_older_than(db, -1)) == 2
  end

  # The single writer every turn passes through. `Org.personal_session_key/1`
  # COMPOSES a key from a user id, so a well-formed address can name no session
  # at all — and the enqueue that accepts one has already lost the prompt.
  test "enqueue refuses a turn addressed to a session that has no row", %{db: db} do
    assert {:error, :no_session} =
             Ledger.enqueue(db, %{
               session_key: "agent:main:clawline:carla:main",
               message_id: "m-phantom",
               origin: "process:tightbeam",
               prompt: "a prompt nobody can claim"
             })

    assert {:ok, [[0]]} = DB.query(db, "SELECT COUNT(*) FROM turns")
  end

  # The guard is EXISTENCE, not activeness, and this is the line it must not
  # cross: a `targetGate = 0` decision notice delivers to a retired target by
  # design, and spec escalation-delivery-v1 forbids an active-session gate on
  # that path. The retired target's turn is unclaimable all the same — naming it
  # is `claim_next/3`'s job, not this write's.
  test "enqueue still accepts a notice addressed to a retired session", %{db: db} do
    :ok = DB.execute(db, "UPDATE sessions SET state = 'retired' WHERE sessionKey = 'k2'")

    assert {:ok, _seq} =
             Ledger.enqueue(db, %{
               session_key: "k2",
               message_id: "m-retired",
               origin: "process:tightbeam",
               prompt: "a decision that outlived its session"
             })

    assert {:unclaimable, :session_retired} = Ledger.claim_next(db, "k2", "lane")
  end

  # `:none` meaning both "nothing queued" and "queued work nobody can ever
  # claim" is what let six orphaned turns look like an idle queue for hours.
  test "claim_next separates an empty queue from work nobody can claim", %{db: db} do
    assert :none = Ledger.claim_next(db, "k1", "lane")

    insert_orphan_turn(db, "agent:main:clawline:carla:main")

    assert {:unclaimable, :no_session} =
             Ledger.claim_next(db, "agent:main:clawline:carla:main", "lane")
  end

  test "unclaimable turns age into failed carrying the reason", %{db: db} do
    seq = insert_orphan_turn(db, "agent:main:clawline:carla:main")

    assert [^seq] = Ledger.fail_unclaimable(db, "agent:main:clawline:carla:main", :no_session)

    assert {:ok, [["failed", error]]} =
             DB.query(db, "SELECT status, error FROM turns WHERE seq = ?1", [seq])

    assert error =~ "no session row"

    # The named terminal rides the existing at-least-once publication feed.
    assert [%{seq: ^seq, status: "failed"}] = Ledger.unpublished_terminals(db)
    assert Ledger.fail_unclaimable(db, "agent:main:clawline:carla:main", :no_session) == []
  end

  # Review finding 3. The diagnosis and the failure are separate transactions,
  # so the cause has to be re-asserted by the UPDATE itself. A session created
  # in that window makes the turn claimable again, and aging it anyway destroys
  # live work on the strength of a reading that had already expired.
  test "a session appearing after the diagnosis spares its turn", %{db: db} do
    seq = insert_orphan_turn(db, "agent:main:clawline:carla:main")

    assert {:unclaimable, :no_session} =
             Ledger.claim_next(db, "agent:main:clawline:carla:main", "lane")

    :ok =
      DB.execute(db, """
      INSERT INTO sessions
        (sessionKey, displayName, ownerUserId, origin, archetype, identityName,
         harness, provider, model, thinkingLevel, modelContext, createdAt, updatedAt)
      VALUES
        ('agent:main:clawline:carla:main', 'Carla', 'carla', 'user:carla', 'default',
         'default', 'claude', 'anthropic', 'claude-sonnet-5', 'medium', NULL, 1, 1);
      """)

    assert Ledger.fail_unclaimable(db, "agent:main:clawline:carla:main", :no_session) == []
    assert {:ok, [["queued"]]} = DB.query(db, "SELECT status FROM turns WHERE seq = ?1", [seq])
    assert {:ok, %{seq: ^seq}} = Ledger.claim_next(db, "agent:main:clawline:carla:main", "lane")
  end

  # Re-review finding. Identifying the aged rows by the error string this
  # function itself wrote makes a second aging re-report the first batch, so the
  # lane announces rows it did not touch. Only the statement that did the work
  # knows what it did.
  test "aging reports the rows it transitioned, never a previous batch", %{db: db} do
    first = insert_orphan_turn(db, "agent:main:clawline:carla:main")
    assert [^first] = Ledger.fail_unclaimable(db, "agent:main:clawline:carla:main", :no_session)

    second = insert_orphan_turn(db, "agent:main:clawline:carla:main")
    assert [^second] = Ledger.fail_unclaimable(db, "agent:main:clawline:carla:main", :no_session)
  end

  # A turn the ledger would refuse today, written the way the pre-guard gateway
  # wrote it — the reproduction for the ORPHANS already in a live database.
  defp insert_orphan_turn(db, session_key) do
    :ok =
      DB.execute(db, """
        INSERT INTO turns (sessionKey, messageId, origin, prompt, createdAt)
        VALUES ('#{session_key}', 'm_#{System.unique_integer([:positive])}',
                'process:tightbeam', 'orphan', 1)
      """)

    {:ok, [[seq]]} =
      DB.query(db, "SELECT seq FROM turns WHERE sessionKey = ?1 ORDER BY seq DESC LIMIT 1", [
        session_key
      ])

    seq
  end

  test "transaction rollback leaves no partial rows", %{db: db} do
    assert {:error, _} =
             DB.transaction(db, fn txn ->
               Ledger.enqueue_in_txn(txn, %{
                 session_key: "k1",
                 message_id: "m",
                 origin: "user:test",
                 prompt: "p"
               })

               raise "boom"
             end)

    {:ok, rows} = DB.query(db, "SELECT COUNT(*) FROM turns")
    assert rows == [[0]]
  end

  test "fresh schema has trace columns and indexes and is idempotent", %{db: db} do
    assert :ok = Ledger.ensure_schema(db)
    assert {:ok, columns} = DB.query(db, "PRAGMA table_info(turns)")

    trace_columns =
      for [_cid, name, _type, not_null, default, _pk] <- columns,
          name in ~w(assignmentId jobRef model harness),
          do: {name, not_null, default}

    assert trace_columns == [
             {"assignmentId", 0, nil},
             {"jobRef", 0, nil},
             {"model", 0, nil},
             {"harness", 0, nil}
           ]

    assert {:ok, indexes} = DB.query(db, "PRAGMA index_list(turns)")
    index_names = Enum.map(indexes, &Enum.at(&1, 1))
    assert "turns_job_ref" in index_names
    assert "turns_assignment_id" in index_names
  end

  test "operator stranded clear is unknown, audited, idempotent, and frees the lane", %{db: db} do
    first = enqueue!(db, "k1", "provider outage")
    assert {:ok, %{seq: ^first}} = Ledger.claim_next(db, "k1", "lane")

    assert {:ok, %{seq: ^first, replayed: false}} =
             Ledger.clear_stranded(
               db,
               "k1",
               first,
               "provider request outcome was lost",
               "clear-1",
               "user:operator"
             )

    assert {:ok, %{seq: ^first, replayed: true}} =
             Ledger.clear_stranded(
               db,
               "k1",
               first,
               "provider request outcome was lost",
               "clear-1",
               "user:operator"
             )

    assert {:error, :idempotency_conflict} =
             Ledger.clear_stranded(
               db,
               "k1",
               first,
               "a different reason",
               "clear-1",
               "user:operator"
             )

    assert {:error, :not_running} =
             Ledger.clear_stranded(db, "k1", first, "another attempt", "clear-2", "user:operator")

    assert {:ok, [["failed_unknown", error]]} =
             DB.query(db, "SELECT status,error FROM turns WHERE seq=?1", [first])

    assert error == "operator cleared stranded turn: provider request outcome was lost"

    assert Enum.any?(
             Tightbeam.EventLog.lifecycle_events(db),
             &(&1.kind == "stranded_turn_cleared")
           )

    second = enqueue!(db, "k1", "eligible after clear")
    assert {:ok, %{seq: ^second}} = Ledger.claim_next(db, "k1", "replacement-lane")
  end
end
