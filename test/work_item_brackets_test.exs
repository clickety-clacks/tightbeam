defmodule Tightbeam.WorkItemBracketsTest do
  @moduledoc """
  The work-item-brackets-v1 required proofs (fail-on-revert). Each test names
  the proof number it discharges; see the spec §Required proofs.
  """
  use Tightbeam.TestCase, async: false

  setup do
    previous = Application.get_env(:tightbeam, :wait_links_enabled)
    Application.put_env(:tightbeam, :wait_links_enabled, true)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:tightbeam, :wait_links_enabled),
        else: Application.put_env(:tightbeam, :wait_links_enabled, previous)
    end)

    :ok
  end

  alias Tightbeam.Model

  alias Tightbeam.{
    Assignments,
    ConnRegistry,
    DB,
    Dispatch,
    Gateway,
    Ledger,
    NoticeBatcher,
    Org,
    Projection,
    RailRemedy,
    Roles,
    Rules,
    Wakes,
    WorkItems,
    WorkState
  }

  alias Tightbeam.DB.Txn

  # Records the doorbells one subscriber actually received, drained by a call.
  #
  # The drain is what makes the assertions timing-free. `ConnRegistry` delivers
  # with a bare `send` from inside its own `handle_call`, so a doorbell is in
  # this process's mailbox before the publishing verb returns to the test; the
  # `drain/1` call the test issues next is therefore enqueued behind it, and a
  # GenServer serves its mailbox in order. Whatever was published has been
  # recorded by the time `drain/1` answers.
  #
  # This replaced a `spawn`ed process that forwarded each push onward to the
  # test. That hop was unsynchronized: a verb returning proved only that the
  # doorbell had reached the relay, never that the relay had been scheduled to
  # pass it on, so every `refute_receive` across it could pass on a loaded
  # machine simply because the relay had not run yet — a false PASS on the
  # assertions that exist to catch a doorbell being emitted when it must not be.
  defmodule Observer do
    use GenServer

    def start_link(_opts), do: GenServer.start_link(__MODULE__, [])

    @doc "Every payload received since the last drain, oldest first."
    def drain(observer), do: GenServer.call(observer, :drain)

    @impl true
    def init(received), do: {:ok, received}

    @impl true
    def handle_call(:drain, _from, received), do: {:reply, Enum.reverse(received), []}

    @impl true
    def handle_info({:push, payload}, received), do: {:noreply, [payload | received]}
  end

  setup context do
    previous_item_wait_flag = Application.get_env(:tightbeam, :work_item_waits_enabled)
    Application.put_env(:tightbeam, :work_item_waits_enabled, true)

    on_exit(fn ->
      if is_nil(previous_item_wait_flag),
        do: Application.delete_env(:tightbeam, :work_item_waits_enabled),
        else: Application.put_env(:tightbeam, :work_item_waits_enabled, previous_item_wait_flag)
    end)

    db = :"brackets_db_#{System.unique_integer([:positive])}"

    db_opts =
      if context[:persistent_db] do
        base =
          Path.join(
            System.tmp_dir!(),
            "tb-followthrough-restart-#{System.unique_integer([:positive])}"
          )

        on_exit(fn -> File.rm_rf!(base) end)
        prepared = Tightbeam.GuardRuntimeFixture.prepare!(base, "schema_shape_runtime.exs")

        [
          path: Path.join(prepared.base, "state.db"),
          name: db,
          guard_inputs: [],
          payload_root: prepared.payload
        ]
      else
        [path: ":memory:", name: db]
      end

    start_supervised!({DB, db_opts})
    start_supervised!({ConnRegistry, name: ConnRegistry})
    start_supervised!({Tightbeam.NoticeBatcherFixture.LaneStub, Tightbeam.LaneManager})

    :ok = Tightbeam.Schema.ensure_all(db)

    register_hosts(db, %{
      "lab1" => %{
        ssh: nil,
        base_dir: Application.fetch_env!(:tightbeam, :base_dir),
        cli_bin: nil
      }
    })

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 1, 1), ('dana', 0, 1), ('eve', 0, 1)"
      )

    # Owners are always users; bracket wakes target the owner's personal session.
    carla_main = session(db, Org.personal_session_key("carla"), "carla")
    _dana_main = session(db, Org.personal_session_key("dana"), "dana")
    holder = session(db, "holder", "carla")
    dsession = session(db, "dsession", "dana")

    base = Path.join(System.tmp_dir!(), "tb-brackets-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    handlers = Gateway.handlers(%{db: db, wake_tick_ms: 1_000})
    Tightbeam.TerminalReactionFixture.load_work_items!(base, Map.keys(handlers))
    on_exit(fn -> File.rm_rf!(base) end)

    %{
      db: db,
      db_opts: db_opts,
      law_base: base,
      handlers: handlers,
      carla_main: carla_main,
      holder: holder,
      dsession: dsession
    }
  end

  test "owner follow-through observes only successful exact notice turns once", ctx do
    Application.put_env(:tightbeam, :work_item_followthrough_enabled, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :work_item_followthrough_enabled) end)

    for terminal <- ~w(delivered failed canceled failed_unknown) do
      item = create(ctx, {:user, "carla"}, %{title: "Follow through #{terminal}"})
      update(ctx, item.id, %{delivery_owner_session_key: "holder"})
      {:ok, assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "work", item.id)
      complete(ctx, "holder", assignment.id)
      finish_delivery_queue(ctx.db, "holder")
      wake_id = slate_wake_id(ctx.db, item.id)

      {:ok, seq} =
        Ledger.enqueue(ctx.db, %{
          session_key: "holder",
          message_id: "s_follow_#{terminal}",
          origin: "process:tightbeam",
          prompt: "slate notice",
          wake_id: wake_id
        })

      {:ok, _} =
        DB.query(ctx.db, "UPDATE wakes SET state='fired',deliveredTurnSeq=?2 WHERE wakeId=?1", [
          wake_id,
          seq
        ])

      {:ok, turn} = Ledger.claim_next(ctx.db, "holder", "follow-through-test")
      assert turn.seq == seq
      assert :ok = Ledger.finish(ctx.db, seq, terminal, nil, owner_lease: turn.owner_lease)

      assert :already_terminal =
               Ledger.finish(ctx.db, seq, terminal, nil, owner_lease: turn.owner_lease)

      {:ok, rows} =
        DB.query(
          ctx.db,
          "SELECT event FROM row_reaction_events WHERE json_extract(event,'$.operation')='owner_turn_completed' AND json_extract(event,'$.workItemId')=?1",
          [item.id]
        )

      if terminal == "delivered" do
        assert [[encoded]] = rows
        event = JSON.decode!(encoded)
        assert event["source"]["id"] == seq
        assert event["sourceAfter"]["followThrough"]["misses"] == 1
      else
        assert rows == []
      end
    end
  end

  test "successive misses keep one owner notice and expose missing supervision", ctx do
    enable_followthrough()
    {item, first} = followthrough_item(ctx)
    finish_notice(ctx, first)
    second = slate_wake_id(ctx.db, item.id)
    assert second != first
    assert Wakes.get(ctx.db, second).session_key == "holder"
    assert Wakes.get(ctx.db, second).prompt =~ "route: unavailable"
    assert item_wake_count(ctx.db, item.id) == 1
    finish_notice(ctx, second)
    third = slate_wake_id(ctx.db, item.id)
    assert third != second
    assert Wakes.get(ctx.db, third).session_key == "holder"
    assert item_wake_count(ctx.db, item.id) == 1
    :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert slate_wake_id(ctx.db, item.id) == third
    assert item_wake_count(ctx.db, item.id) == 1
  end

  test "explicit policy elects a unique current exec and ambiguous election stays with owner",
       ctx do
    enable_followthrough()
    session(ctx.db, "exec-a", "carla")
    session(ctx.db, "exec-b", "carla")

    for candidates <- [["exec-a"], ["exec-a", "exec-b"]] do
      relations =
        Enum.map_join(candidates, ",", fn key ->
          ~s({ owner_session_key = "holder", supervisor_session_key = "#{key}" })
        end)

      File.write!(Path.join(ctx.law_base, "identity/rules/followthrough-supervision.toml"), """
      [[reaction]]
      name = "explicit-supervision"
      family = "work-item-followthrough-supervision"
      archetypes = ["*"]
      english = "Explicit current supervision for this isolated test."
      settings = { relations = [#{relations}] }
      """)

      Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
      {item, first} = followthrough_item(ctx)
      finish_notice(ctx, first)
      second = slate_wake_id(ctx.db, item.id)
      assert Wakes.get(ctx.db, second).session_key == "holder"
      finish_notice(ctx, second)
      notice = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
      assert notice.session_key == if(length(candidates) == 1, do: "exec-a", else: "holder")

      assert notice.prompt =~
               if(length(candidates) == 1, do: "route: available", else: "route: ambiguous")

      assert item_wake_count(ctx.db, item.id) == 1
      :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id)).session_key == notice.session_key

      Application.put_env(:tightbeam, :work_item_followthrough_enabled, false)
      :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id)).session_key == "holder"
      assert item_wake_count(ctx.db, item.id) == 1
      enable_followthrough()
    end
  end

  test "disposition, new work, custody change and cancellation before terminal do not count",
       ctx do
    enable_followthrough()
    session(ctx.db, "next-owner", "carla")

    for change <- [:close, :assign, :handoff, :cancel] do
      {item, first} = followthrough_item(ctx)
      turn = start_notice(ctx, first)

      case change do
        :close ->
          dispose(ctx, "work-item-close", {:user, "carla"}, item.id)

        :assign ->
          disp_assign(ctx, {:user, "carla"}, "holder", "next work", item.id)

        :handoff ->
          update(ctx, item.id, %{delivery_owner_session_key: "next-owner"})

        :cancel ->
          current = slate_wake_id(ctx.db, item.id)

          DB.transaction(ctx.db, fn txn ->
            command = %{
              wake_id: current,
              requester: %{kind: "process", id: "tightbeam:row-reactions"},
              reason_kind: "superseded",
              causal_source: %{kind: "wake", id: current}
            }

            {:ok, outcome} = Wakes.public_cancellation_outcome_in_txn(txn, command)
            Wakes.cancel_in_txn(txn, Map.put(command, :outcome, outcome))
          end)
      end

      :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

      assert {:ok, [[0]]} =
               DB.query(
                 ctx.db,
                 "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.operation')='owner_turn_completed' AND json_extract(event,'$.workItemId')=?1",
                 [item.id]
               )
    end
  end

  test "standing item wait suppresses terminal follow-through and resets after resolution", ctx do
    enable_followthrough()
    {item, first} = followthrough_item(ctx)
    turn = start_notice(ctx, first)

    assert %{wait: %{active: true}} =
             record_item_wait(ctx, item.id, %{
               condition_kind: "test-dependency",
               condition_scope: item.id
             })

    :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert item_wake_count(ctx.db, item.id) == 1

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.operation')='owner_turn_completed' AND json_extract(event,'$.workItemId')=?1",
               [item.id]
             )

    :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert slate_wake_id(ctx.db, item.id) == nil
    scheduler = item_wait_scheduler(ctx)

    Tightbeam.ConditionFacts.file(ctx.db, scheduler, %{
      kind: "test-dependency",
      scope: item.id,
      origin: "process:tightbeam"
    })

    refute get(ctx, item.id).wait.active
    finish_delivery_queue(ctx.db, "holder")
    resumed = slate_wake_id(ctx.db, item.id)
    assert is_binary(resumed)
    finish_notice(ctx, resumed)
    event = item_observation(ctx.db, item.id, "owner_turn_completed")
    assert event["sourceAfter"]["followThrough"]["misses"] == 1
  end

  test "terminal rollback emits no follow-up and retry commits one", ctx do
    enable_followthrough()
    {item, first} = followthrough_item(ctx)
    turn = start_notice(ctx, first)
    pending = slate_wake_id(ctx.db, item.id)

    assert {:error, %RuntimeError{}} =
             DB.transaction(ctx.db, fn txn ->
               assert Ledger.finish_in_txn(txn, turn.seq, "delivered", nil,
                        owner_lease: turn.owner_lease
                      )

               raise "rollback terminal"
             end)

    assert slate_wake_id(ctx.db, item.id) == pending
    assert Wakes.get(ctx.db, pending).state == "pending"
    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    refute slate_wake_id(ctx.db, item.id) == pending
    assert Wakes.get(ctx.db, pending).state == "canceled"
    assert item_wake_count(ctx.db, item.id) == 1
  end

  test "gateway delivery provenance drives follow-through for the actual owner turn", ctx do
    enable_followthrough()
    {item, first} = followthrough_item(ctx)
    deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, first))
    source = Wakes.get(ctx.db, first)
    assert is_integer(source.delivered_turn_seq)

    assert {:ok, [["delivered"]]} =
             DB.query(ctx.db, "SELECT status FROM turns WHERE seq=?1", [source.delivered_turn_seq])

    next = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
    assert next.prompt =~ "completed owner turn"
    assert item_wake_count(ctx.db, item.id) == 1
  end

  test "successor starts a new episode after coverage replaces the pending follow-up", ctx do
    enable_followthrough()
    session(ctx.db, "successor-owner", "carla")
    {item, first} = followthrough_item(ctx)
    finish_notice(ctx, first)
    pending = slate_wake_id(ctx.db, item.id)
    update(ctx, item.id, %{delivery_owner_session_key: "successor-owner"})
    successor = slate_wake_id(ctx.db, item.id)
    assert successor != pending
    assert Wakes.get(ctx.db, pending).state == "canceled"
    assert Wakes.get(ctx.db, successor).session_key == "successor-owner"
    assert item_wake_count(ctx.db, item.id) == 1
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert slate_wake_id(ctx.db, item.id) == successor
    finish_notice(ctx, successor)

    {:ok, [[encoded]]} =
      DB.query(
        ctx.db,
        "SELECT event FROM row_reaction_events WHERE json_extract(event,'$.operation')='owner_turn_completed' AND json_extract(event,'$.workItemId')=?1 ORDER BY admittedAt DESC,rowid DESC LIMIT 1",
        [item.id]
      )

    context = JSON.decode!(encoded)["sourceAfter"]["followThrough"]
    assert context["ownerSessionKey"] == "successor-owner"
    assert context["misses"] == 1
    assert item_wake_count(ctx.db, item.id) == 1
  end

  test "a disposition after successful terminal withdraws the sole follow-up", ctx do
    enable_followthrough()

    for disposition <- [:close, :assign, :wait] do
      {item, first} = followthrough_item(ctx)
      finish_notice(ctx, first)
      pending = slate_wake_id(ctx.db, item.id)

      case disposition do
        :close ->
          dispose(ctx, "work-item-close", {:user, "carla"}, item.id)

        :assign ->
          disp_assign(ctx, {:user, "carla"}, "holder", "next work", item.id)

        :wait ->
          record_item_wait(ctx, item.id, %{
            condition_kind: "after-terminal",
            condition_scope: item.id
          })
      end

      assert Wakes.get(ctx.db, pending).state == "canceled"
      assert slate_wake_id(ctx.db, item.id) == nil
      :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert Wakes.get(ctx.db, pending).state == "canceled"
    end
  end

  test "one successful batch counts each slate source and ignores its disposed sibling", ctx do
    enable_followthrough()
    {item, first} = followthrough_item(ctx)
    {sibling, second} = followthrough_item(ctx)
    _ = NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1000)
    assert [%{delivery_wake_id: carrier}] = NoticeBatcher.source_refs(ctx.db, first)
    assert [%{delivery_wake_id: ^carrier}] = NoticeBatcher.source_refs(ctx.db, second)
    {:ok, turn} = Ledger.claim_next(ctx.db, "holder", "batch-follow-through-test")
    assert turn.wake_id == carrier
    assert %{ok: true} = dispose(ctx, "work-item-close", {:user, "carla"}, sibling.id)
    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert item_wake_count(ctx.db, item.id) == 1
    assert item_wake_count(ctx.db, sibling.id) == 0
    assert item_observation(ctx.db, item.id, "owner_turn_completed")["source"]["id"] == turn.seq
  end

  test "follow-through stays disabled when recorded item waits are disabled", ctx do
    enable_followthrough()
    Application.put_env(:tightbeam, :work_item_waits_enabled, false)
    refute Tightbeam.RowReactions.work_item_followthrough_enabled?()
    {item, first} = followthrough_item(ctx)
    finish_notice(ctx, first)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.operation')='owner_turn_completed' AND json_extract(event,'$.workItemId')=?1",
               [item.id]
             )

    assert Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id)).due_at >
             System.system_time(:millisecond) + 60_000
  end

  test "disabling either flag restores one ordinary horizon across repeated recovery", ctx do
    enable_followthrough()

    for flag <- [:work_item_followthrough_enabled, :work_item_waits_enabled] do
      Application.put_env(:tightbeam, :work_item_followthrough_enabled, true)
      Application.put_env(:tightbeam, :work_item_waits_enabled, true)
      {item, first} = followthrough_item(ctx)
      finish_notice(ctx, first)
      pending = slate_wake_id(ctx.db, item.id)
      assert Wakes.get(ctx.db, pending).prompt =~ "completed owner turn"
      Application.put_env(:tightbeam, flag, false)
      :ok = Tightbeam.RowReactions.recover(ctx.db)
      restored = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
      assert restored.wake_id == pending
      assert restored.session_key == "holder"
      refute restored.prompt =~ "completed owner turn"
      assert restored.due_at > System.system_time(:millisecond) + 60_000
      :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert Wakes.get(ctx.db, pending).due_at == restored.due_at
      assert item_wake_count(ctx.db, item.id) == 1
      assert %{ok: true} = dispose(ctx, "work-item-close", {:user, "carla"}, item.id)
    end
  end

  test "terminally undeliverable follow-up retries the actual pointer with bounded pacing", ctx do
    enable_followthrough()
    {item, first} = followthrough_item(ctx)
    finish_notice(ctx, first)
    failed = slate_wake_id(ctx.db, item.id)
    at = System.system_time(:millisecond)

    {:ok, {:canceled, _}} =
      DB.transaction(ctx.db, fn txn ->
        Wakes.undeliverable_delivery_in_txn(txn, failed, "target unavailable", at)
      end)

    retry = slate_wake_id(ctx.db, item.id)
    assert retry != failed
    assert Wakes.get(ctx.db, failed).state == "canceled"
    wake = Wakes.get(ctx.db, retry)
    assert wake.due_at >= at + 30_000
    assert wake.due_at <= at + 1_800_000
    assert wake.session_key == "holder"
    for _ <- 1..2, do: assert(:ok == Tightbeam.RowReactions.recover(ctx.db))
    assert slate_wake_id(ctx.db, item.id) == retry
    assert Wakes.get(ctx.db, retry).due_at == wake.due_at
    assert item_wake_count(ctx.db, item.id) == 1

    session(ctx.db, "retry-successor", "carla")
    update(ctx, item.id, %{delivery_owner_session_key: "retry-successor"})

    successor = slate_wake_id(ctx.db, item.id)
    assert successor != retry
    assert Wakes.get(ctx.db, retry).state == "canceled"
    assert Wakes.get(ctx.db, successor).session_key == "retry-successor"
    assert item_wake_count(ctx.db, item.id) == 1

    # The ownership transition elects a new coverage notice. Its first failed
    # attempt starts a fresh retry chain; later failures still reach the cap.
    for attempt <- 1..9 do
      previous = slate_wake_id(ctx.db, item.id)
      before = System.system_time(:millisecond)

      {:ok, {:canceled, _}} =
        DB.transaction(ctx.db, fn txn ->
          Wakes.undeliverable_delivery_in_txn(txn, previous, "target unavailable", before)
        end)

      after_at = System.system_time(:millisecond)
      next = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
      delay = min(30_000 * Integer.pow(2, attempt - 1), 1_800_000)
      assert next.wake_id != previous
      assert next.session_key == "retry-successor"
      assert next.due_at >= before + delay
      assert next.due_at <= after_at + delay
      assert :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert slate_wake_id(ctx.db, item.id) == next.wake_id
      assert item_wake_count(ctx.db, item.id) == 1
    end

    assert {:ok, [[1, 1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*), MAX(json_extract(event,'$.sourceAfter.followThrough.misses')) FROM row_reaction_events WHERE json_extract(event,'$.operation')='owner_turn_completed' AND json_extract(event,'$.workItemId')=?1",
               [item.id]
             )
  end

  test "a real wait withdraws the paced retry without reviving the failed notice", ctx do
    enable_followthrough()
    {item, first} = followthrough_item(ctx)
    finish_notice(ctx, first)
    failed = slate_wake_id(ctx.db, item.id)

    {:ok, {:canceled, _}} =
      DB.transaction(ctx.db, fn txn ->
        Wakes.undeliverable_delivery_in_txn(
          txn,
          failed,
          "target unavailable",
          System.system_time(:millisecond)
        )
      end)

    retry = slate_wake_id(ctx.db, item.id)
    assert retry != failed

    assert %{wait: %{active: true}} =
             record_item_wait(ctx, item.id, %{
               condition_kind: "retry-dependency",
               condition_scope: item.id
             })

    for _ <- 1..2, do: assert(:ok == Tightbeam.RowReactions.recover(ctx.db))
    assert slate_wake_id(ctx.db, item.id) == nil
    assert Wakes.get(ctx.db, retry).state == "canceled"
    assert Wakes.get(ctx.db, failed).state == "canceled"
    assert item_wake_count(ctx.db, item.id) == 1
  end

  test "scalar supervision settings leave ordinary operations and terminal commits available",
       ctx do
    enable_followthrough()

    for scalar <- [~s("invalid"), "true", "7"], enabled <- [false, true] do
      Application.put_env(:tightbeam, :work_item_followthrough_enabled, enabled)

      File.write!(Path.join(ctx.law_base, "identity/rules/followthrough-supervision.toml"), """
      [[reaction]]
      name = "explicit-supervision"
      family = "work-item-followthrough-supervision"
      archetypes = ["*"]
      english = "Malformed supervision must not block ordinary work."
      settings = { relations = #{scalar} }
      """)

      Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
      {item, first} = followthrough_item(ctx)
      finish_notice(ctx, first)
      wake = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
      assert wake.session_key == "holder"
      if enabled, do: assert(wake.prompt =~ "route: unavailable")
      assert %{ok: true} = dispose(ctx, "work-item-close", {:user, "carla"}, item.id)
      assert item_wake_count(ctx.db, item.id) == 0
    end
  end

  test "flag-off retries survive old served rules through recovery and real delivery", ctx do
    Application.delete_env(:tightbeam, :work_item_followthrough_enabled)

    File.cp!(
      Path.join(__DIR__, "fixtures/work_items/pre_followthrough_rules.toml"),
      Path.join(ctx.law_base, "identity/rules/row-reaction-work-items.toml")
    )

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    {item, first} = followthrough_item(ctx)

    {:ok, {:canceled, _}} =
      DB.transaction(ctx.db, fn txn ->
        Wakes.undeliverable_delivery_in_txn(
          txn,
          first,
          "recipient unavailable",
          System.system_time(:millisecond)
        )
      end)

    retry = slate_wake_id(ctx.db, item.id)
    assert retry != first
    for _ <- 1..2, do: assert(:ok == Tightbeam.RowReactions.recover(ctx.db))
    assert slate_wake_id(ctx.db, item.id) == retry
    assert item_wake_count(ctx.db, item.id) == 1
    _ = NoticeBatcher.recover(ctx.db, Wakes.get(ctx.db, retry).due_at + 1000)
    assert [%{delivery_wake_id: carrier}] = NoticeBatcher.source_refs(ctx.db, retry)
    {:ok, turn} = Ledger.claim_next(ctx.db, "holder", "old-rule-retry")
    assert turn.wake_id == carrier
    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert :ok = Wakes.reconcile_turn_delivered_sources(ctx.db, turn.seq)
    assert item_wake_count(ctx.db, item.id) == 1

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.operation')='owner_turn_completed' AND json_extract(event,'$.workItemId')=?1",
               [item.id]
             )
  end

  test "oversized ordinary routing notice keeps its cancellation through general recovery", ctx do
    Application.delete_env(:tightbeam, :work_item_followthrough_enabled)
    path = Path.join(ctx.law_base, "identity/rules/row-reaction-work-items.toml")
    oversized = String.duplicate("x", 1_100_000)

    rules =
      String.replace(
        File.read!(path),
        ~s(template = "work-item-routing",),
        ~s(template = "work-item-routing", prompt = "#{oversized}",)
      )

    File.write!(path, rules)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    item = create(ctx, {:user, "carla"}, %{title: "Ordinary routing size failure"})
    first = routing_wake_id(ctx.db, item.id)
    wake = Wakes.get(ctx.db, first)

    DB.query(ctx.db, "UPDATE sessions SET harness='codex' WHERE sessionKey=?1", [wake.session_key])

    assert byte_size(wake.prompt) == 1_100_000
    _ = NoticeBatcher.recover(ctx.db, wake.due_at + 1000)
    assert Wakes.get(ctx.db, first).state == "canceled"
    for _ <- 1..2, do: assert(:ok == Tightbeam.RowReactions.recover(ctx.db))
    assert routing_wake_id(ctx.db, item.id) == nil
    assert item_wake_count(ctx.db, item.id) == 0

    assert {:ok, [["canceled"]]} =
             DB.query(
               ctx.db,
               "SELECT status FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
               [first]
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM wake_retry_attempts WHERE predecessorWakeId=?1",
               [first]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='notice_source_submission_too_large' AND subject=?1",
               [first]
             )
  end

  test "oversized rendered slate becomes one paced compact retry without an owner miss", ctx do
    Application.delete_env(:tightbeam, :work_item_followthrough_enabled)
    rules_path = Path.join(ctx.law_base, "identity/rules/row-reaction-work-items.toml")
    oversized = String.duplicate("x", 1_100_000)
    rules = File.read!(rules_path)

    rules =
      Regex.replace(
        ~r/prompt = .*?, replace_wake_id =/,
        rules,
        fn _ -> "prompt = \"#{oversized}\", replace_wake_id =" end
      )

    File.write!(rules_path, rules)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    DB.query(ctx.db, "UPDATE sessions SET harness='codex' WHERE sessionKey='holder'", [])
    {item, coverage} = followthrough_item(ctx)
    assert Wakes.get(ctx.db, coverage).prompt =~ "Open a card, record a wait"
    # Coverage events have a substrate prompt. Actual delivery rearms the
    # ordinary slate using the elected rule's oversized rendered prompt.
    finish_notice(ctx, coverage)
    first = slate_wake_id(ctx.db, item.id)
    assert first != coverage
    assert byte_size(Wakes.get(ctx.db, first).prompt) == 1_100_000
    at = System.system_time(:millisecond)
    _ = NoticeBatcher.recover(ctx.db, Wakes.get(ctx.db, first).due_at + 1000)
    retry = slate_wake_id(ctx.db, item.id)
    assert retry != first
    assert Wakes.get(ctx.db, first).state == "canceled"
    compact = Wakes.get(ctx.db, retry)
    assert compact.due_at >= at + 30_000
    assert compact.prompt =~ item.id
    assert compact.prompt =~ "exceeded the delivery limit"
    assert byte_size(compact.prompt) < 1000
    for _ <- 1..2, do: assert(:ok == Tightbeam.RowReactions.recover(ctx.db))
    assert Wakes.get(ctx.db, retry).prompt == compact.prompt
    assert item_wake_count(ctx.db, item.id) == 1

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.operation')='owner_turn_completed' AND json_extract(event,'$.workItemId')=?1",
               [item.id]
             )

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM lifecycle_events WHERE kind='notice_source_submission_too_large' AND subject=?1",
               [first]
             )

    _ = NoticeBatcher.recover(ctx.db, compact.due_at + 1000)
    assert [%{delivery_wake_id: carrier}] = NoticeBatcher.source_refs(ctx.db, retry)
    {:ok, turn} = Ledger.claim_next(ctx.db, "holder", "compact-retry")
    assert turn.wake_id == carrier
    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    assert :ok = Wakes.reconcile_turn_delivered_sources(ctx.db, turn.seq)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.operation')='owner_turn_completed' AND json_extract(event,'$.workItemId')=?1",
               [item.id]
             )

    assert item_wake_count(ctx.db, item.id) == 1
  end

  @tag persistent_db: true
  test "database restart retains the episode and single pending follow-up", ctx do
    enable_followthrough()
    {item, first} = followthrough_item(ctx)
    finish_notice(ctx, first)
    pending = slate_wake_id(ctx.db, item.id)
    stop_supervised!(DB)
    start_supervised!({DB, ctx.db_opts})
    :ok = Tightbeam.Schema.ensure_all(ctx.db)
    :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert slate_wake_id(ctx.db, item.id) == pending
    assert item_wake_count(ctx.db, item.id) == 1
    finish_notice(ctx, pending)

    {:ok, [[encoded]]} =
      DB.query(
        ctx.db,
        "SELECT event FROM row_reaction_events WHERE json_extract(event,'$.operation')='owner_turn_completed' AND json_extract(event,'$.workItemId')=?1 ORDER BY admittedAt DESC,rowid DESC LIMIT 1",
        [item.id]
      )

    assert JSON.decode!(encoded)["sourceAfter"]["followThrough"]["misses"] == 2
    assert item_wake_count(ctx.db, item.id) == 1
  end

  defp enable_followthrough do
    prior = Application.get_env(:tightbeam, :work_item_followthrough_enabled)
    Application.put_env(:tightbeam, :work_item_followthrough_enabled, true)

    on_exit(fn ->
      if is_nil(prior),
        do: Application.delete_env(:tightbeam, :work_item_followthrough_enabled),
        else: Application.put_env(:tightbeam, :work_item_followthrough_enabled, prior)
    end)
  end

  defp followthrough_item(ctx) do
    item = create(ctx, {:user, "carla"}, %{title: "Owner follow-through"})
    update(ctx, item.id, %{delivery_owner_session_key: "holder"})
    {:ok, assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "work", item.id)
    complete(ctx, "holder", assignment.id)
    finish_delivery_queue(ctx.db, "holder")
    {item, slate_wake_id(ctx.db, item.id)}
  end

  defp start_notice(ctx, wake_id) do
    wake = Wakes.get(ctx.db, wake_id)

    {:ok, seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: wake.session_key,
        message_id: "s_notice_#{System.unique_integer([:positive])}",
        origin: "process:tightbeam",
        prompt: wake.prompt,
        wake_id: wake_id
      })

    {:ok, _} =
      DB.query(ctx.db, "UPDATE wakes SET state='fired',deliveredTurnSeq=?2 WHERE wakeId=?1", [
        wake_id,
        seq
      ])

    :ok = WorkItems.reconcile_delivered_brackets(ctx.db, wake.session_key, wake_id)
    {:ok, turn} = Ledger.claim_next(ctx.db, wake.session_key, "follow-through-test")
    assert turn.seq == seq
    turn
  end

  defp finish_notice(ctx, wake_id) do
    turn = start_notice(ctx, wake_id)
    assert :ok = Ledger.finish(ctx.db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
  end

  test "item waits default off refuses commands without storing wakes or links", ctx do
    Application.delete_env(:tightbeam, :work_item_waits_enabled)
    refute Tightbeam.WorkItemWaits.enabled?()
    item = create(ctx, {:user, "carla"}, %{title: "Flag off"})
    before = DB.query(ctx.db, "SELECT COUNT(*) FROM wakes", [])

    for verb <- ["work-item-wait", "work-item-wait-withdraw"] do
      assert %{code: "feature_disabled"} =
               ctx.handlers[verb].(
                 work_item_call(verb, {:user, "carla"}, %{work_item_id: item.id})
               )
    end

    assert DB.query(ctx.db, "SELECT COUNT(*) FROM wakes", []) == before
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM work_item_waits", [])

    result =
      ctx.handlers["work-item-get"].(
        work_item_call("work-item-get", {:user, "carla"}, %{work_item_id: item.id})
      )

    refute Map.has_key?(result, :wait)
  end

  test "custody transfer keeps assigned and bare item ownership after source retirement", ctx do
    alias Tightbeam.Firehose.Hub
    owner = ctx.holder.owner_user_id
    source = ctx.holder.session_key
    session(ctx.db, "successor", owner)
    hub = start_supervised!({Hub, name: nil})
    item = create(ctx, {:user, owner}, %{title: "Transferred assignment"})
    bare = create(ctx, {:user, owner}, %{title: "Transferred bare item"})
    for id <- [item.id, bare.id], do: update(ctx, id, %{delivery_owner_session_key: source})
    {:ok, assignment} = disp_assign(ctx, {:user, owner}, source, "continuing work", item.id)
    before = Map.new([item.id, bare.id], &{&1, get(ctx, &1).workItem})
    routing = routing_wake_id(ctx.db, bare.id)
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: owner, is_admin: false})

    call = %{
      principal: {:user, owner},
      firehose_hub: hub,
      params: %{
        from_session_key: source,
        to_session_key: "successor",
        idempotency_key: "transfer-items"
      }
    }

    result = ctx.handlers["session-custody-transfer"].(call)
    assert is_binary(result["eventId"])

    assert Enum.sort(Enum.map(result["after"]["workItems"], & &1["id"])) ==
             Enum.sort([item.id, bare.id])

    for _ <- [item.id, bare.id] do
      assert_receive {:firehose_notice, %{"class" => "work_item.updated", "payload" => payload}}
      Hub.delivered(hub, self())
      id = payload["id"]
      current = get(ctx, id).workItem
      assert current.deliveryOwnerSessionKey == "successor"
      assert current.rowVersion > before[id].rowVersion
      assert current.createdByUser == before[id].createdByUser
      assert current.createdBySession == before[id].createdBySession
      assert payload["rowVersion"] == current.rowVersion
      assert payload["holders"] == current.holders
    end

    assert routing_wake_id(ctx.db, bare.id) == routing
    assert Wakes.get(ctx.db, routing).session_key == Org.personal_session_key(owner)
    assert ctx.handlers["session-custody-transfer"].(call) == result
    refute_receive {:firehose_notice, %{"class" => "work_item.updated"}}

    retired =
      ctx.handlers["retire"].(%{
        verb: "retire",
        origin: "user:" <> owner,
        principal: {:user, owner},
        session_key: source,
        params: %{}
      })

    assert source in retired.retired_session_keys

    assert {:ok, [["open", "successor"]]} =
             DB.query(ctx.db, "SELECT state,holderKey FROM assignments WHERE id=?1", [
               assignment.id
             ])

    for id <- [item.id, bare.id],
        do: assert(get(ctx, id).workItem.deliveryOwnerSessionKey == "successor")
  end

  test "item-only custody transfer preserves routing and raises one new slate per bare item",
       ctx do
    owner = ctx.holder.owner_user_id
    source = Org.personal_session_key(owner)
    session(ctx.db, "successor", owner)
    bare = create(ctx, {:user, owner}, %{title: "Routing remains personal"})
    drained = create(ctx, {:user, owner}, %{title: "Slate follows delivery owner"})
    for id <- [bare.id, drained.id], do: update(ctx, id, %{delivery_owner_session_key: source})

    {:ok, assignment} =
      disp_assign(ctx, {:user, owner}, ctx.holder.session_key, "finish", drained.id)

    complete(ctx, ctx.holder.session_key, assignment.id)
    routing = routing_wake_id(ctx.db, bare.id)
    slate = slate_wake_id(ctx.db, drained.id)
    assert Wakes.get(ctx.db, slate).session_key == source

    call = %{
      principal: {:user, owner},
      params: %{
        from_session_key: source,
        to_session_key: "successor",
        idempotency_key: "item-only"
      }
    }

    result = ctx.handlers["session-custody-transfer"].(call)
    assert is_binary(result["eventId"])
    assert result["after"]["assignments"] == []
    assert routing_wake_id(ctx.db, bare.id) == routing
    assert Wakes.get(ctx.db, routing).session_key == source
    current_slate = slate_wake_id(ctx.db, drained.id)
    refute current_slate == slate
    assert Wakes.get(ctx.db, slate).state == "canceled"
    assert Wakes.get(ctx.db, current_slate).session_key == "successor"
    assert Wakes.get(ctx.db, slate_wake_id(ctx.db, bare.id)).session_key == "successor"
    assert ctx.handlers["session-custody-transfer"].(call) == result
    assert slate_wake_id(ctx.db, drained.id) == current_slate

    deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, current_slate))
    rearmed = Wakes.get(ctx.db, slate_wake_id(ctx.db, drained.id))
    assert rearmed.wake_id != current_slate
    assert rearmed.session_key == "successor"
  end

  test "absent work-item rails preserve create, assignment and close results without reminders",
       ctx do
    Rules.load!(Path.join(ctx.law_base, "absent"), Map.keys(ctx.handlers))
    item = create(ctx, {:user, "carla"}, %{title: "No automatic reminders"})
    assert item.state == "open"
    assert routing_wake_id(ctx.db, item.id) == nil
    {:ok, assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "No reminder work", item.id)
    assert assignment.id
    result = attest(ctx, "holder", assignment.id, "completion")
    refute Map.has_key?(result, :code)
    assert slate_wake_id(ctx.db, item.id) == nil
    assert item_wake_count(ctx.db, item.id) == 0
  end

  test "changing a rail revises its pending wake in place and removing it cancels only the reaction",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Revise the reminder"})
    id = routing_wake_id(ctx.db, item.id)
    original = Wakes.get(ctx.db, id)
    path = Path.join(ctx.law_base, "identity/rules/row-reaction-work-items.toml")
    bytes = File.read!(path)
    File.write!(path, String.replace(bytes, "86400000", "7000"))
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.RowReactions.recover(ctx.db)
    revised = Wakes.get(ctx.db, id)
    assert routing_wake_id(ctx.db, item.id) == id
    assert revised.due_at == original.due_at - 86_400_000 + 7000
    File.rm!(path)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert Wakes.get(ctx.db, id).state == "canceled"
    assert routing_wake_id(ctx.db, item.id) == nil
    assert WorkItems.state_for(ctx.db, item.id) == "open"
    File.write!(path, bytes)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert routing_wake_id(ctx.db, item.id) == nil
    assert Wakes.get(ctx.db, id).state == "canceled"
  end

  for field <- ["routingWakeId", "slateWakeId"] do
    @legacy_pointer field
    test "legacy #{field} keeps its pending wake across recovery and delivers once", ctx do
      item = create(ctx, {:user, "carla"}, %{title: "Adopt pending reminder"})

      if @legacy_pointer == "slateWakeId" do
        {:ok, assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "Finish", item.id)
        complete(ctx, "holder", assignment.id)
      end

      id = column(ctx.db, item.id, @legacy_pointer)
      assert is_binary(id)
      wake = Wakes.get(ctx.db, id)
      forget_reaction_pointer_ledger(ctx.db, item.id)

      for _ <- 1..2 do
        assert :ok = Tightbeam.RowReactions.recover(ctx.db)
        assert column(ctx.db, item.id, @legacy_pointer) == id
        assert Wakes.get(ctx.db, id).due_at == wake.due_at
        assert Wakes.get(ctx.db, id).session_key == wake.session_key
        assert Wakes.get(ctx.db, id).prompt == wake.prompt
        assert item_wake_count(ctx.db, item.id) == 1
      end

      assert {:ok, [["pending"]]} =
               DB.query(
                 ctx.db,
                 "SELECT status FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
                 [id]
               )

      deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, id))
      assert :ok = Tightbeam.RowReactions.recover(ctx.db)
      recipient = wake.session_key

      assert {:ok, [[^recipient]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT t.sessionKey FROM turns t
                 WHERE t.wakeId=?1 OR t.wakeId IN (
                   SELECT b.deliveryWakeId
                   FROM notice_batch_members m JOIN notice_batches b ON b.batchId=m.batchId
                   WHERE m.sourceWakeId=?1 AND b.state='delivered'
                 )
                 """,
                 [id]
               )

      assert Wakes.get(ctx.db, id).state == "fired"
    end
  end

  test "legacy reminders adopted before their rails load are held, then resume once", ctx do
    routed = create(ctx, {:user, "carla"}, %{title: "Adopt before rails"})
    id = routing_wake_id(ctx.db, routed.id)
    wake = Wakes.get(ctx.db, id)
    forget_reaction_pointer_ledger(ctx.db, routed.id)

    action_state = fn ->
      DB.query(
        ctx.db,
        "SELECT status,lastError FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
        [id]
      )
    end

    # First boot of the new release: the identity holds no work-item rails yet.
    Rules.load!(Path.join(ctx.law_base, "absent"), Map.keys(ctx.handlers))

    for _ <- 1..2 do
      :ok = Tightbeam.RowReactions.recover(ctx.db)

      assert {:ok, [["held", "rail-not-loaded:" <> _]]} = action_state.()
      assert routing_wake_id(ctx.db, routed.id) == id
      assert Wakes.get(ctx.db, id).state == "pending"
      assert item_wake_count(ctx.db, routed.id) == 1
    end

    # Relearn publishes the rails; the next law load resumes the same wake once.
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))

    for _ <- 1..2 do
      :ok = Tightbeam.RowReactions.recover(ctx.db)

      assert {:ok, [["pending", nil]]} = action_state.()
      assert routing_wake_id(ctx.db, routed.id) == id
      assert Wakes.get(ctx.db, id).due_at == wake.due_at
      assert Wakes.get(ctx.db, id).state == "pending"
      assert item_wake_count(ctx.db, routed.id) == 1
    end
  end

  test "a held legacy reminder is withdrawn, not resumed, if its item was assigned meanwhile",
       ctx do
    kept = create(ctx, {:user, "carla"}, %{title: "Still unrouted"})
    routed = create(ctx, {:user, "carla"}, %{title: "Assigned while rails absent"})
    kept_id = routing_wake_id(ctx.db, kept.id)
    routed_id = routing_wake_id(ctx.db, routed.id)
    forget_reaction_pointer_ledger(ctx.db, kept.id)
    forget_reaction_pointer_ledger(ctx.db, routed.id)

    Rules.load!(Path.join(ctx.law_base, "absent"), Map.keys(ctx.handlers))
    :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, _} = disp_assign(ctx, {:user, "carla"}, "holder", "Work while absent", routed.id)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))

    for _ <- 1..2 do
      :ok = Tightbeam.RowReactions.recover(ctx.db)

      # The untouched item keeps its single owed reminder.
      assert routing_wake_id(ctx.db, kept.id) == kept_id
      assert Wakes.get(ctx.db, kept_id).state == "pending"
      assert item_wake_count(ctx.db, kept.id) == 1

      # The assigned item is routed: no reminder fires or repeats for it.
      assert routing_wake_id(ctx.db, routed.id) == nil
      assert Wakes.get(ctx.db, routed_id).state == "canceled"
      assert item_wake_count(ctx.db, routed.id) == 0

      assert {:ok, [["canceled"]]} =
               DB.query(
                 ctx.db,
                 "SELECT status FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
                 [routed_id]
               )
    end
  end

  test "canceled and missing legacy references are never replaced during adoption", ctx do
    for status <- ["canceled", "missing"] do
      item = create(ctx, {:user, "carla"}, %{title: "Adopt #{status} reminder"})
      id = routing_wake_id(ctx.db, item.id)
      forget_reaction_pointer_ledger(ctx.db, item.id)

      if status == "missing" do
        assert {:ok, _} = DB.query(ctx.db, "DELETE FROM wakes WHERE wakeId=?1", [id])
      else
        assert {:ok, true} =
                 DB.transaction(ctx.db, fn txn ->
                   command = %{
                     wake_id: id,
                     requester: %{kind: "process", id: "tightbeam:row-reactions"},
                     reason_kind: "superseded",
                     causal_source: %{kind: "wake", id: id}
                   }

                   {:ok, outcome} = Wakes.public_cancellation_outcome_in_txn(txn, command)
                   Wakes.cancel_in_txn(txn, Map.put(command, :outcome, outcome))
                 end)
      end

      :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert routing_wake_id(ctx.db, item.id) == id

      assert {:ok, [[actual]]} =
               DB.query(
                 ctx.db,
                 "SELECT status FROM row_reaction_actions WHERE json_extract(result,'$.wake_id')=?1",
                 [id]
               )

      assert actual == if(status == "missing", do: "held", else: "canceled")
      assert item_wake_count(ctx.db, item.id) == 0
    end
  end

  test "a pending current pointer and an unrelated delivery cannot rearm a reminder", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Require actual delivery"})
    id = routing_wake_id(ctx.db, item.id)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               WorkItems.rearm_on_fire_in_txn(txn, id, %{work_item_id: item.id})
             end)

    assert routing_wake_id(ctx.db, item.id) == id
    assert item_wake_count(ctx.db, item.id) == 1
    other = create(ctx, {:user, "carla"}, %{title: "Other pointer"})
    other_id = routing_wake_id(ctx.db, other.id)
    deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, other_id))

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               WorkItems.rearm_on_fire_in_txn(txn, other_id, %{work_item_id: item.id})
             end)

    assert routing_wake_id(ctx.db, item.id) == id
    assert item_wake_count(ctx.db, item.id) == 1
  end

  defp forget_reaction_pointer_ledger(db, item_id) do
    {:ok, _} =
      DB.query(
        db,
        "DELETE FROM row_reaction_actions WHERE eventId IN (SELECT eventId FROM row_reaction_events WHERE json_extract(event,'$.workItemId')=?1)",
        [item_id]
      )

    {:ok, _} =
      DB.query(
        db,
        "DELETE FROM row_reaction_events WHERE json_extract(event,'$.workItemId')=?1",
        [item_id]
      )

    {:ok, _} =
      DB.query(db, "DELETE FROM row_reaction_cutovers WHERE source='work-item-references/v1'")
  end

  test "unaltered declarations cancel mixed-archetype slate references atomically", ctx do
    Tightbeam.TerminalReactionFixture.load_work_items!(
      ctx.law_base,
      Map.keys(ctx.handlers),
      false
    )

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET archetype='agentic-engineering.pdo' WHERE sessionKey='dsession'"
             )

    for action <- ["assign", "close", "missing", "refused"] do
      item = create(ctx, {:user, "carla"}, %{title: "Mixed audience #{action}"})
      update(ctx, item.id, %{delivery_owner_session_key: "dsession"})
      {:ok, assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "work", item.id)
      complete(ctx, "holder", assignment.id)
      slate = slate_wake_id(ctx.db, item.id)
      assert Wakes.get(ctx.db, slate).session_key == "dsession"

      case action do
        "assign" ->
          assert {:ok, _} = disp_assign(ctx, {:user, "carla"}, "holder", "next", item.id)
          assert slate_wake_id(ctx.db, item.id) == nil
          assert Wakes.get(ctx.db, slate).state == "canceled"

        "close" ->
          assert %{ok: true} = dispose(ctx, "work-item-close", {:user, "carla"}, item.id)
          assert slate_wake_id(ctx.db, item.id) == nil
          assert Wakes.get(ctx.db, slate).state == "canceled"

        "missing" ->
          assert {:ok, _} = DB.query(ctx.db, "DELETE FROM wakes WHERE wakeId=?1", [slate])
          assert {:error, _} = disp_assign(ctx, {:user, "carla"}, "holder", "refuse", item.id)
          assert slate_wake_id(ctx.db, item.id) == slate

          assert {:ok, [[0]]} =
                   DB.query(
                     ctx.db,
                     "SELECT COUNT(*) FROM assignments WHERE workItemId=?1 AND state='open'",
                     [item.id]
                   )

        "refused" ->
          assert {:error, %WorkItems.CancellationRefused{}} =
                   DB.transaction(ctx.db, fn txn ->
                     Txn.q(txn, "UPDATE work_items SET title='Must roll back' WHERE id=?1", [
                       item.id
                     ])

                     WorkItems.cancel_brackets_in_txn(txn, item.id, %{
                       causal_source: %{kind: "session_transition", id: "missing-session"},
                       outcome: %{kind: "no_replacement"}
                     })
                   end)

          assert get(ctx, item.id).workItem.title == item.title
          assert slate_wake_id(ctx.db, item.id) == slate
          assert Wakes.get(ctx.db, slate).state == "pending"
      end
    end
  end

  test "observations retain user/session principals, source times and overwritten states", ctx do
    user_item = create(ctx, {:user, "carla"}, %{title: "User source"})
    session_item = create(ctx, {:session, "holder"}, %{title: "Session source"})
    user_event = item_observation(ctx.db, user_item.id, "created")
    assert user_event["principal"] == %{"kind" => "user", "id" => "carla"}
    assert user_event["before"]["sourceRow"] == nil
    assert user_event["sourceAfter"]["id"] == user_item.id
    assert user_event["at"] == user_event["sourceAfter"]["createdAt"]

    assert item_observation(ctx.db, session_item.id, "created")["principal"] == %{
             "kind" => "session",
             "id" => "holder"
           }

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, user_item.id, %{reason: "later"})

    closed = item_observation(ctx.db, user_item.id, "transition")
    assert closed["before"]["sourceRow"]["state"] == "open"
    assert closed["sourceAfter"]["state"] == "iceboxed"
    assert closed["principal"] == %{"kind" => "user", "id" => "carla"}
    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:session, "holder"}, user_item.id)
    reopened = item_observation(ctx.db, user_item.id, "reopened")
    assert reopened["before"]["sourceRow"]["state"] == "iceboxed"
    assert reopened["sourceAfter"]["state"] == "open"
    assert reopened["principal"] == %{"kind" => "session", "id" => "holder"}

    {:ok, assignment} =
      disp_assign(ctx, {:session, "holder"}, "holder", "actual source", user_item.id)

    assigned = item_observation(ctx.db, user_item.id, "transition")
    assert assigned["before"]["sourceRow"] == nil
    assert assigned["sourceAfter"]["id"] == assignment.id
    assert assigned["principal"] == %{"kind" => "session", "id" => "holder"}
    complete(ctx, "holder", assignment.id)
    finished = item_observation(ctx.db, user_item.id, "assignment_closed")
    assert finished["before"]["sourceRow"]["state"] == "open"
    assert finished["sourceAfter"]["state"] == "closed"
    assert finished["principal"] == %{"kind" => "session", "id" => "holder"}
  end

  defp item_observation(db, id, operation) do
    {:ok, [[event]]} =
      DB.query(
        db,
        "SELECT event FROM row_reaction_events WHERE json_extract(event,'$.workItemId')=?1 AND json_extract(event,'$.operation')=?2 ORDER BY rowid DESC LIMIT 1",
        [id, operation]
      )

    JSON.decode!(event)
  end

  test "changed rail sees source before and after facts identically at admission and recovery",
       ctx do
    path = Path.join(ctx.law_base, "identity/rules/row-reaction-work-items.toml")
    contents = File.read!(path)

    condition =
      ~s(when = { op = "and", args = [{ op = "eq", args = [{ ref = "event.operation" }, "reopened"] }, { op = "eq", args = [{ ref = "event.before.sourceRow.state" }, "iceboxed"] }, { op = "eq", args = [{ ref = "event.sourceAfter.state" }, "open"] }] })

    File.write!(path, Regex.replace(~r/^when = .*$/m, contents, condition, global: false))
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    item = create(ctx, {:user, "carla"}, %{title: "Initial source facts"})
    assert routing_wake_id(ctx.db, item.id) == nil

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "later"})

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)
    id = routing_wake_id(ctx.db, item.id)
    assert is_binary(id)
    assert item_wake_count(ctx.db, item.id) == 1
    :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert routing_wake_id(ctx.db, item.id) == id
    assert item_wake_count(ctx.db, item.id) == 1
    assert Wakes.get(ctx.db, id).state == "pending"
  end

  test "an elected reopen reaction records an assignment action before its command runs", ctx do
    refute Tightbeam.FeatureFlags.subtree_rules?()
    refute Tightbeam.FeatureFlags.follow_up_data_rows?()
    refute Tightbeam.FeatureFlags.row_reaction_assign_writer?()

    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_assign_writer) end)
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)

    item = create(ctx, {:user, "carla"}, %{title: "Reopen assignment action"})

    assert %{deliveryOwnerSessionKey: "holder"} =
             update(ctx, item.id, %{delivery_owner_session_key: "holder"})

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "waiting"})

    # No source operation creates an assignment until a rule is explicitly elected.
    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])

    Roles.create!(ctx.db, "reopen-handler", "carla", "holder")

    rule_path = Path.join(ctx.law_base, "identity/rules/reopen-assign.toml")

    rule_source = """
    [[reaction]]
    name = "reopen-assign"
    family = "reopen-assignment"
    archetypes = ["*"]
    events = ["work_item_observation"]
    when = { op = "and", args = [{ op = "eq", args = [{ ref = "event.operation" }, "reopened"] }, { op = "eq", args = [{ ref = "event.before.sourceRow.state" }, "iceboxed"] }, { op = "eq", args = [{ ref = "event.sourceAfter.state" }, "open"] }] }

    [[reaction.effects]]
    slot = "assignment"
    kind = "assign"
    when = true
    value = { target_role = "reopen-handler", session_key = "holder", work_item_id = { ref = "event.workItemId" }, subject = "Resume this item" }
    """

    File.write!(rule_path, rule_source)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.FilingRemedy.install_handlers(ctx.db, ctx.handlers)
    worker = :persistent_term.get({Tightbeam.Recognition, GenServer.whereis(ctx.db)}, nil)
    if worker, do: :ok = :sys.suspend(worker)
    on_exit(fn -> if worker && Process.alive?(worker), do: :sys.resume(worker) end)

    # The compatible reader loads this rule while the writer is off.
    off_item = create(ctx, {:user, "carla"}, %{title: "Writer disabled"})
    update(ctx, off_item.id, %{delivery_owner_session_key: "holder"})

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, off_item.id, %{reason: "waiting"})

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, off_item.id)

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_actions WHERE family='reopen-assignment'"
             )

    Application.put_env(:tightbeam, :row_reaction_assign_writer, true)

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "again"})

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)

    assert {:ok, [[action_id, "pending", plan]]} =
             DB.query(
               ctx.db,
               "SELECT id,status,plan FROM row_reaction_actions WHERE family='reopen-assignment'"
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.workItemId')=?1 AND json_extract(event,'$.kind')='work_item_state_change'",
               [item.id]
             )

    assert JSON.decode!(plan)["kind"] == "assign"

    assert {:ok, [[^action_id, 2]]} =
             DB.query(ctx.db, "SELECT id,version FROM pending_recognition WHERE id=?1", [
               action_id
             ])

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])

    facts = %{
      "actionId" => action_id,
      "org" => "carla",
      "eventId" => JSON.decode!(plan)["source_event_id"]
    }

    # A compatible rollback reader keeps elected work and ordinary commands
    # working while its new-action writer is disabled.
    Application.put_env(:tightbeam, :row_reaction_assign_writer, false)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["pending"]]} =
             DB.query(ctx.db, "SELECT status FROM row_reaction_actions WHERE id=?1", [action_id])

    assert {:ok, [[2, 0]]} =
             DB.query(ctx.db, "SELECT version,flagged FROM pending_recognition WHERE id=?1", [
               action_id
             ])

    ordinary_item = create(ctx, {:user, "carla"}, %{title: "Ordinary command under reader"})

    assert {:ok, %{id: _}} =
             disp_assign(ctx, {:user, "carla"}, "holder", "ordinary", ordinary_item.id)

    Application.put_env(:tightbeam, :row_reaction_assign_writer, true)

    File.write!(rule_path, String.replace(rule_source, "Resume this item", "Changed subject"))
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))

    assert_raise RuntimeError, ~r/reaction assignment action failed/, fn ->
      Tightbeam.RowReactions.Assign.run(ctx.db, action_id, 1, facts)
    end

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])

    assert {:ok, [["pending", stale_error]]} =
             DB.query(ctx.db, "SELECT status,lastError FROM row_reaction_actions WHERE id=?1", [
               action_id
             ])

    assert stale_error =~ "reaction_action_stale"

    File.write!(rule_path, rule_source)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    assert :ok = Tightbeam.RowReactions.Assign.run(ctx.db, action_id, 1, facts)

    assert {:ok, [[assignment_id, "holder", "Resume this item"]]} =
             DB.query(
               ctx.db,
               "SELECT id,holderKey,subject FROM assignments WHERE workItemId=?1",
               [
                 item.id
               ]
             )

    assert {:ok, [["accepted", result]]} =
             DB.query(ctx.db, "SELECT status,result FROM row_reaction_actions WHERE id=?1", [
               action_id
             ])

    assert JSON.decode!(result)["assignment_id"] == assignment_id
    assert :ok = Tightbeam.RowReactions.Assign.run(ctx.db, action_id, 1, facts)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])

    # Simulate a worker stopping after the command commits but before it
    # settles the action. Recovery must read back the original accepted ID.
    retry_item = create(ctx, {:user, "carla"}, %{title: "Reopen assignment retry"})
    update(ctx, retry_item.id, %{delivery_owner_session_key: "holder"})

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, retry_item.id, %{
               reason: "waiting"
             })

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, retry_item.id)

    assert {:ok, [[retry_action_id, retry_plan]]} =
             DB.query(
               ctx.db,
               "SELECT id,plan FROM row_reaction_actions WHERE family='reopen-assignment' AND json_extract(plan,'$.value.work_item_id')=?1",
               [retry_item.id]
             )

    {:ok, call} =
      RailRemedy.assign_action_call(
        ctx.db,
        "reopen-assign",
        "carla",
        "reopen-handler",
        %{subject: "Resume this item", work_item: retry_item.id},
        retry_action_id
      )

    assert {:ok, %{id: original_id}} = Dispatch.dispatch(ctx.db, ctx.handlers, call)
    :ok = Roles.bind(ctx.db, "reopen-handler", "dsession")
    File.rm!(rule_path)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))

    :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["accepted", recovered_result]]} =
             DB.query(ctx.db, "SELECT status,result FROM row_reaction_actions WHERE id=?1", [
               retry_action_id
             ])

    assert JSON.decode!(recovered_result)["assignment_id"] == original_id

    assert :ok =
             Tightbeam.RowReactions.Assign.run(ctx.db, retry_action_id, 1, %{
               "actionId" => retry_action_id,
               "org" => "carla",
               "eventId" => JSON.decode!(retry_plan)["source_event_id"]
             })

    File.write!(rule_path, rule_source)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Roles.bind(ctx.db, "reopen-handler", "holder")

    assert {:ok, [["accepted", retry_result]]} =
             DB.query(ctx.db, "SELECT status,result FROM row_reaction_actions WHERE id=?1", [
               retry_action_id
             ])

    assert JSON.decode!(retry_result)["assignment_id"] == original_id

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [
               retry_item.id
             ])

    assert is_pid(worker)
    :ok = :sys.resume(worker)
    worker_item = create(ctx, {:user, "carla"}, %{title: "Worker reopen action"})
    update(ctx, worker_item.id, %{delivery_owner_session_key: "holder"})

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, worker_item.id, %{
               reason: "waiting"
             })

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, worker_item.id)
    assert [[_, "holder"]] = await_item_assignments(ctx.db, worker_item.id)
    :ok = :sys.suspend(worker)

    canceled_item = create(ctx, {:user, "carla"}, %{title: "Withdrawn reopen action"})
    update(ctx, canceled_item.id, %{delivery_owner_session_key: "holder"})

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, canceled_item.id, %{
               reason: "waiting"
             })

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, canceled_item.id)

    assert {:ok, [[canceled_action_id, canceled_plan]]} =
             DB.query(
               ctx.db,
               "SELECT id,plan FROM row_reaction_actions WHERE family='reopen-assignment' AND json_extract(plan,'$.value.work_item_id')=?1",
               [canceled_item.id]
             )

    :ok = Roles.bind(ctx.db, "reopen-handler", "dsession")

    assert_raise RuntimeError, ~r/reaction assignment action failed/, fn ->
      Tightbeam.RowReactions.Assign.run(ctx.db, canceled_action_id, 1, %{
        "actionId" => canceled_action_id,
        "org" => "carla",
        "eventId" => JSON.decode!(canceled_plan)["source_event_id"]
      })
    end

    assert {:ok, [["pending", 1, error]]} =
             DB.query(
               ctx.db,
               "SELECT status,attempts,lastError FROM row_reaction_actions WHERE id=?1",
               [
                 canceled_action_id
               ]
             )

    assert error =~ "target_unavailable"
    assert WorkItems.state_for(ctx.db, canceled_item.id) == "open"

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE pending_recognition SET attempts=5,flagged=1 WHERE id=?1",
               [canceled_action_id]
             )

    :ok = Roles.bind(ctx.db, "reopen-handler", "holder")

    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [[5, 0]]} =
             DB.query(ctx.db, "SELECT attempts,flagged FROM pending_recognition WHERE id=?1", [
               canceled_action_id
             ])

    :ok = :sys.resume(worker)
    assert [[_, "holder"]] = await_item_assignments(ctx.db, canceled_item.id)
    :ok = :sys.suspend(worker)

    assert {:ok, [["accepted", ^error]]} =
             DB.query(ctx.db, "SELECT status,lastError FROM row_reaction_actions WHERE id=?1", [
               canceled_action_id
             ])

    withdrawn_item = create(ctx, {:user, "carla"}, %{title: "Withdrawn pending action"})
    update(ctx, withdrawn_item.id, %{delivery_owner_session_key: "holder"})

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, withdrawn_item.id, %{
               reason: "waiting"
             })

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, withdrawn_item.id)

    assert {:ok, [[withdrawn_action_id, withdrawn_plan]]} =
             DB.query(
               ctx.db,
               "SELECT id,plan FROM row_reaction_actions WHERE family='reopen-assignment' AND json_extract(plan,'$.value.work_item_id')=?1",
               [withdrawn_item.id]
             )

    File.rm!(rule_path)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["canceled"]]} =
             DB.query(ctx.db, "SELECT status FROM row_reaction_actions WHERE id=?1", [
               withdrawn_action_id
             ])

    assert :ok =
             Tightbeam.RowReactions.Assign.run(ctx.db, withdrawn_action_id, 1, %{
               "actionId" => withdrawn_action_id,
               "org" => "carla",
               "eventId" => JSON.decode!(withdrawn_plan)["source_event_id"]
             })

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [
               withdrawn_item.id
             ])
  end

  test "assignment claim checks the computed target and its current role inside the command",
       ctx do
    previous_scope = Application.get_env(:tightbeam, :subtree_rules)
    Application.put_env(:tightbeam, :subtree_rules, true)
    Application.put_env(:tightbeam, :row_reaction_assign_writer, true)

    on_exit(fn ->
      if is_nil(previous_scope),
        do: Application.delete_env(:tightbeam, :subtree_rules),
        else: Application.put_env(:tightbeam, :subtree_rules, previous_scope)

      Application.delete_env(:tightbeam, :row_reaction_assign_writer)
    end)

    session(ctx.db, "outside-branch", "carla")
    Roles.create!(ctx.db, "source-root", "carla", "holder")
    Roles.create!(ctx.db, "reopen-handler", "carla", "holder")

    source = create(ctx, {:user, "carla"}, %{title: "Reopen in source scope"})
    target = create(ctx, {:user, "carla"}, %{title: "Computed target"})
    update(ctx, source.id, %{delivery_owner_session_key: "holder"})
    update(ctx, target.id, %{delivery_owner_session_key: "outside-branch"})

    rule_path = Path.join(ctx.law_base, "identity/rules/reopen-scoped-assign.toml")

    File.write!(rule_path, """
    [[reaction]]
    name = "reopen-scoped-assign"
    family = "scoped-reopen-assignment"
    archetypes = ["*"]
    scope = { subtree_of = "role:source-root" }
    events = ["work_item_observation"]
    when = { op = "and", args = [{ op = "eq", args = [{ ref = "event.operation" }, "reopened"] }, { op = "eq", args = [{ ref = "event.before.sourceRow.state" }, "iceboxed"] }] }

    [[reaction.effects]]
    slot = "assignment"
    kind = "assign"
    when = true
    value = { target_role = "reopen-handler", session_key = "holder", work_item_id = "#{target.id}", subject = "Scoped assignment" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.FilingRemedy.install_handlers(ctx.db, ctx.handlers)
    worker = :persistent_term.get({Tightbeam.Recognition, GenServer.whereis(ctx.db)}, nil)
    if worker, do: :ok = :sys.suspend(worker)
    on_exit(fn -> if worker && Process.alive?(worker), do: :sys.resume(worker) end)

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, source.id, %{reason: "wait"})

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, source.id)

    assert {:ok, [[action_id, plan]]} =
             DB.query(
               ctx.db,
               "SELECT id,plan FROM row_reaction_actions WHERE family='scoped-reopen-assignment'"
             )

    assert JSON.decode!(plan)["scope_role"] == "source-root"

    facts = %{
      "actionId" => action_id,
      "org" => "carla",
      "eventId" => JSON.decode!(plan)["source_event_id"]
    }

    assert_raise RuntimeError, ~r/reaction assignment action failed/, fn ->
      Tightbeam.RowReactions.Assign.run(ctx.db, action_id, 1, facts)
    end

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [target.id])

    # A pre-dispatch read succeeds, then the role moves before the ordinary
    # assignment transaction reaches its insert. Its internal callback refuses.
    update(ctx, target.id, %{delivery_owner_session_key: "holder"})

    {:ok, call} =
      RailRemedy.assign_action_call(
        ctx.db,
        "reopen-scoped-assign",
        "carla",
        "reopen-handler",
        %{subject: "Scoped assignment", work_item: target.id},
        action_id
      )

    {:ok, action} = DB.transaction(ctx.db, &Tightbeam.RowReactions.Store.action(&1, action_id))

    call =
      Map.put(call, :on_work_item_interlock, fn txn ->
        case Tightbeam.RowReactions.claim_assignment_in_txn(txn, action) do
          :ok ->
            :ok

          {:error, reason} ->
            throw(
              {:delivery_owner_error, %{code: Atom.to_string(reason), message: inspect(reason)}}
            )
        end
      end)

    update(ctx, target.id, %{delivery_owner_session_key: "outside-branch"})
    refute match?({:ok, _}, Dispatch.dispatch(ctx.db, ctx.handlers, call))

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [target.id])

    update(ctx, target.id, %{delivery_owner_session_key: "holder"})
    :ok = Roles.bind(ctx.db, "reopen-handler", "outside-branch")
    refute match?({:ok, _}, Dispatch.dispatch(ctx.db, ctx.handlers, call))

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [target.id])

    :ok = Roles.bind(ctx.db, "reopen-handler", "holder")
    assert :ok = Tightbeam.RowReactions.Assign.run(ctx.db, action_id, 1, facts)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [target.id])
  end

  test "a pending notice cannot turn into an assignment when its rule changes", ctx do
    Application.put_env(:tightbeam, :row_reaction_assign_writer, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_assign_writer) end)

    Roles.create!(ctx.db, "reopen-handler", "carla", "holder")
    item = create(ctx, {:user, "carla"}, %{title: "Notice remains notice"})
    update(ctx, item.id, %{delivery_owner_session_key: "holder"})
    rule_path = Path.join(ctx.law_base, "identity/rules/reopen-kind-change.toml")

    header = """
    [[reaction]]
    name = "reopen-kind-change"
    family = "reopen-kind-change"
    archetypes = ["*"]
    events = ["work_item_observation"]
    when = { op = "eq", args = [{ ref = "event.operation" }, "reopened"] }

    [[reaction.effects]]
    slot = "same-slot"
    when = true
    """

    File.write!(
      rule_path,
      header <>
        """
        kind = "notice"
        value = { wake_id = "w_kind_change", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "notice", due_at = 4102444800000, on_unavailable = "schedule" }
        """
    )

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.FilingRemedy.install_handlers(ctx.db, ctx.handlers)
    worker = :persistent_term.get({Tightbeam.Recognition, GenServer.whereis(ctx.db)}, nil)
    if worker, do: :ok = :sys.suspend(worker)
    on_exit(fn -> if worker && Process.alive?(worker), do: :sys.resume(worker) end)

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "wait"})

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)

    assert {:ok, [[action_id, "pending"]]} =
             DB.query(
               ctx.db,
               "SELECT id,status FROM row_reaction_actions WHERE family='reopen-kind-change'"
             )

    File.write!(
      rule_path,
      header <>
        """
        kind = "assign"
        value = { target_role = "reopen-handler", session_key = "holder", work_item_id = "#{item.id}", subject = "Never retroactive" }
        """
    )

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["canceled", plan]]} =
             DB.query(ctx.db, "SELECT status,plan FROM row_reaction_actions WHERE id=?1", [
               action_id
             ])

    assert JSON.decode!(plan)["kind"] == "notice"
    assert Wakes.get(ctx.db, "w_kind_change").state == "canceled"

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "again"})

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)

    assert {:ok, [[new_action_id, "pending", new_plan]]} =
             DB.query(
               ctx.db,
               "SELECT id,status,plan FROM row_reaction_actions WHERE family='reopen-kind-change' AND id!=?1",
               [action_id]
             )

    assert JSON.decode!(new_plan)["kind"] == "assign"

    assert :ok =
             Tightbeam.RowReactions.Assign.run(ctx.db, new_action_id, 1, %{
               "actionId" => new_action_id,
               "org" => "carla",
               "eventId" => JSON.decode!(new_plan)["source_event_id"]
             })

    assert {:ok, [["accepted"]]} =
             DB.query(ctx.db, "SELECT status FROM row_reaction_actions WHERE id=?1", [
               new_action_id
             ])

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])
  end

  test "a delivery-owner handoff evaluates the frozen recipient's audience in both directions",
       ctx do
    previous_scope = Application.get_env(:tightbeam, :subtree_rules)
    Application.put_env(:tightbeam, :subtree_rules, true)
    Application.put_env(:tightbeam, :row_reaction_assign_writer, true)

    on_exit(fn ->
      if is_nil(previous_scope),
        do: Application.delete_env(:tightbeam, :subtree_rules),
        else: Application.put_env(:tightbeam, :subtree_rules, previous_scope)

      Application.delete_env(:tightbeam, :row_reaction_assign_writer)
    end)

    session(ctx.db, "new-delivery-owner", "carla")
    Roles.create!(ctx.db, "reopen-handler", "carla", "holder")
    Roles.create!(ctx.db, "audience:assign", "carla", "holder")
    item = create(ctx, {:user, "carla"}, %{title: "Frozen recipient audience"})
    update(ctx, item.id, %{delivery_owner_session_key: "holder"})
    rule_path = Path.join(ctx.law_base, "identity/rules/reopen-audience-assign.toml")

    File.write!(rule_path, """
    [[reaction]]
    name = "reopen-audience-assign"
    family = "reopen-audience-assign"
    archetypes = ["other-agent"]
    roles = ["audience:*"]
    events = ["work_item_observation"]
    when = { op = "and", args = [{ op = "eq", args = [{ ref = "event.operation" }, "reopened"] }, { op = "eq", args = [{ ref = "event.before.sourceRow.state" }, "iceboxed"] }] }

    [[reaction.effects]]
    slot = "assignment"
    kind = "assign"
    when = true
    value = { target_role = "reopen-handler", session_key = { ref = "facts.people.delivery_owner.session_key" }, work_item_id = { ref = "event.workItemId" }, subject = "Audience bound assignment" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.FilingRemedy.install_handlers(ctx.db, ctx.handlers)
    worker = :persistent_term.get({Tightbeam.Recognition, GenServer.whereis(ctx.db)}, nil)
    if worker, do: :ok = :sys.suspend(worker)
    on_exit(fn -> if worker && Process.alive?(worker), do: :sys.resume(worker) end)

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "wait"})

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)

    assert {:ok, [[action_id, plan]]} =
             DB.query(
               ctx.db,
               "SELECT id,plan FROM row_reaction_actions WHERE family='reopen-audience-assign'"
             )

    assert JSON.decode!(plan)["value"]["session_key"] == "holder"
    assert :ok = Roles.bind(ctx.db, "audience:assign", "new-delivery-owner")
    update(ctx, item.id, %{delivery_owner_session_key: "new-delivery-owner"})
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["canceled"]]} =
             DB.query(ctx.db, "SELECT status FROM row_reaction_actions WHERE id=?1", [action_id])

    facts = %{
      "actionId" => action_id,
      "org" => "carla",
      "eventId" => JSON.decode!(plan)["source_event_id"]
    }

    assert :ok = Tightbeam.RowReactions.Assign.run(ctx.db, action_id, 1, facts)

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])

    :ok = Roles.bind(ctx.db, "audience:assign", "holder")

    # The inverse handoff changes the live expression to an ineligible new
    # owner. Recovery must keep the originally elected holder's action.
    inverse = create(ctx, {:user, "carla"}, %{title: "Eligible frozen recipient"})
    update(ctx, inverse.id, %{delivery_owner_session_key: "holder"})

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, inverse.id, %{reason: "wait"})

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, inverse.id)

    assert {:ok, [[inverse_action_id, inverse_plan]]} =
             DB.query(
               ctx.db,
               "SELECT id,plan FROM row_reaction_actions WHERE family='reopen-audience-assign' AND json_extract(plan,'$.value.work_item_id')=?1",
               [inverse.id]
             )

    update(ctx, inverse.id, %{delivery_owner_session_key: "new-delivery-owner"})
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["pending"]]} =
             DB.query(ctx.db, "SELECT status FROM row_reaction_actions WHERE id=?1", [
               inverse_action_id
             ])

    assert :ok =
             Tightbeam.RowReactions.Assign.run(ctx.db, inverse_action_id, 1, %{
               "actionId" => inverse_action_id,
               "org" => "carla",
               "eventId" => JSON.decode!(inverse_plan)["source_event_id"]
             })

    assert {:ok, [["holder"]]} =
             DB.query(ctx.db, "SELECT holderKey FROM assignments WHERE workItemId=?1", [
               inverse.id
             ])

    # This revision elects a map initially, then a scalar after handoff.
    # The scalar must not erase the audience check for the frozen holder.
    File.write!(rule_path, """
    [[reaction]]
    name = "reopen-audience-assign"
    family = "reopen-audience-assign"
    archetypes = ["other-agent"]
    roles = ["audience:*"]
    events = ["work_item_observation"]
    when = { op = "and", args = [{ op = "eq", args = [{ ref = "event.operation" }, "reopened"] }, { op = "eq", args = [{ ref = "event.before.sourceRow.state" }, "iceboxed"] }] }

    [[reaction.effects]]
    slot = "assignment"
    kind = "assign"
    when = true
    value = { op = "if", args = [{ op = "eq", args = [{ ref = "facts.people.delivery_owner.session_key" }, "holder"] }, { target_role = "reopen-handler", session_key = "holder", work_item_id = { ref = "event.workItemId" }, subject = "Conditional audience" }, "scalar"] }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    scalar_item = create(ctx, {:user, "carla"}, %{title: "Conditional frozen recipient"})
    update(ctx, scalar_item.id, %{delivery_owner_session_key: "holder"})

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, scalar_item.id, %{
               reason: "wait"
             })

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, scalar_item.id)

    assert {:ok, [[scalar_action_id, scalar_plan]]} =
             DB.query(
               ctx.db,
               "SELECT id,plan FROM row_reaction_actions WHERE family='reopen-audience-assign' AND json_extract(plan,'$.value.work_item_id')=?1",
               [scalar_item.id]
             )

    assert JSON.decode!(scalar_plan)["value"]["session_key"] == "holder"
    update(ctx, scalar_item.id, %{delivery_owner_session_key: "new-delivery-owner"})
    assert :ok = Roles.bind(ctx.db, "audience:assign", "new-delivery-owner")

    # The role change leaves a window before recovery. The ordinary assignment
    # transaction must reject the now-ineligible frozen holder in that window.
    assert {:ok, [["pending"]]} =
             DB.query(ctx.db, "SELECT status FROM row_reaction_actions WHERE id=?1", [
               scalar_action_id
             ])

    scalar_facts = %{
      "actionId" => scalar_action_id,
      "org" => "carla",
      "eventId" => JSON.decode!(scalar_plan)["source_event_id"]
    }

    assert_raise RuntimeError, ~r/reaction_action_stale/, fn ->
      Tightbeam.RowReactions.Assign.run(ctx.db, scalar_action_id, 1, scalar_facts)
    end

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [
               scalar_item.id
             ])

    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["canceled"]]} =
             DB.query(ctx.db, "SELECT status FROM row_reaction_actions WHERE id=?1", [
               scalar_action_id
             ])

    assert :ok = Tightbeam.RowReactions.Assign.run(ctx.db, scalar_action_id, 1, scalar_facts)

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [
               scalar_item.id
             ])
  end

  test "notice-to-cancellation edits keep their selected target with the assignment writer off",
       ctx do
    refute Tightbeam.FeatureFlags.row_reaction_assign_writer?()
    item = create(ctx, {:user, "carla"}, %{title: "Notice cancellation edit"})
    update(ctx, item.id, %{delivery_owner_session_key: "holder"})

    Wakes.schedule(ctx.db, %{
      wake_id: "w_requested_cancel",
      session_key: "holder",
      owner_user_id: "carla",
      origin: "process:tightbeam",
      prompt: "requested cancellation target",
      due_at: 4_102_444_800_000,
      sender_scheduled: true
    })

    rule_path = Path.join(ctx.law_base, "identity/rules/reopen-cancel-edit.toml")

    header = """
    [[reaction]]
    name = "reopen-cancel-edit"
    family = "reopen-cancel-edit"
    archetypes = ["*"]
    events = ["work_item_observation"]
    when = { op = "eq", args = [{ ref = "event.operation" }, "reopened"] }

    [[reaction.effects]]
    slot = "same-slot"
    when = true
    """

    File.write!(
      rule_path,
      header <>
        """
        kind = "notice"
        value = { wake_id = "w_original_notice", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "original notice", due_at = 4102444800000, on_unavailable = "schedule" }
        """
    )

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "wait"})

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)

    assert {:ok, [[action_id, "pending"]]} =
             DB.query(
               ctx.db,
               "SELECT id,status FROM row_reaction_actions WHERE family='reopen-cancel-edit'"
             )

    assert Wakes.get(ctx.db, "w_original_notice").state == "pending"
    assert Wakes.get(ctx.db, "w_requested_cancel").state == "pending"

    File.write!(
      rule_path,
      header <>
        """
        kind = "cancel_notice"
        value = { wake_id = "w_requested_cancel" }
        """
    )

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["accepted", result]]} =
             DB.query(ctx.db, "SELECT status,result FROM row_reaction_actions WHERE id=?1", [
               action_id
             ])

    assert JSON.decode!(result)["canceled_wake_id"] == "w_requested_cancel"
    assert Wakes.get(ctx.db, "w_requested_cancel").state == "canceled"
    assert Wakes.get(ctx.db, "w_original_notice").state == "pending"
  end

  test "changed withdrawal preserves explicit icebox and reopen for routing and slate populations",
       ctx do
    for population <- ["routing", "slate"] do
      Tightbeam.TerminalReactionFixture.load_work_items!(
        ctx.law_base,
        Map.keys(ctx.handlers),
        false
      )

      item = create(ctx, {:user, "carla"}, %{title: "Changed withdrawal #{population}"})

      if population == "slate" do
        {:ok, assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "work", item.id)
        complete(ctx, "holder", assignment.id)
      end

      delivered_id =
        if population == "routing",
          do: routing_wake_id(ctx.db, item.id),
          else: slate_wake_id(ctx.db, item.id)

      deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, delivered_id))

      old_id =
        if population == "routing",
          do: routing_wake_id(ctx.db, item.id),
          else: slate_wake_id(ctx.db, item.id)

      refute old_id == delivered_id
      disable_work_item_withdrawals(ctx)
      :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert Wakes.get(ctx.db, old_id).state == "pending"

      assert %{ok: true} =
               dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "later"})

      assert Wakes.get(ctx.db, old_id).state == "pending"
      assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)
      replacement = routing_wake_id(ctx.db, item.id)
      assert is_binary(replacement)
      refute replacement == old_id
      :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert routing_wake_id(ctx.db, item.id) == replacement
      assert Wakes.get(ctx.db, replacement).state == "pending"

      assert {:ok, :ok} =
               DB.transaction(ctx.db, fn txn ->
                 WorkItems.rearm_on_fire_in_txn(txn, delivered_id, %{work_item_id: item.id})
               end)

      assert routing_wake_id(ctx.db, item.id) == replacement
      :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert routing_wake_id(ctx.db, item.id) == replacement

      if population == "routing" do
        assert Wakes.get(ctx.db, old_id).state == "canceled"
        assert item_wake_count(ctx.db, item.id) == 1
      else
        # Changing withdrawal intentionally retains this independently elected
        # slate action and its identity; reopen does not fabricate cancellation.
        assert slate_wake_id(ctx.db, item.id) == old_id
        assert Wakes.get(ctx.db, old_id).state == "pending"
        assert item_wake_count(ctx.db, item.id) == 2
      end
    end
  end

  test "absent rails leave explicit disposition and reopen available with saved references",
       ctx do
    for population <- ["routing", "slate"] do
      Tightbeam.TerminalReactionFixture.load_work_items!(
        ctx.law_base,
        Map.keys(ctx.handlers),
        false
      )

      item = create(ctx, {:user, "carla"}, %{title: "No policy on #{population} reopen"})

      if population == "slate" do
        {:ok, assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "work", item.id)
        complete(ctx, "holder", assignment.id)
      end

      pointer = if population == "routing", do: "routingWakeId", else: "slateWakeId"
      old_id = column(ctx.db, item.id, pointer)
      Rules.load!(Path.join(ctx.law_base, "absent"), Map.keys(ctx.handlers))

      assert %{ok: true} =
               dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "later"})

      assert column(ctx.db, item.id, pointer) == old_id
      assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)
      assert column(ctx.db, item.id, pointer) == old_id
      :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert column(ctx.db, item.id, pointer) == nil
      assert Wakes.get(ctx.db, old_id).state == "canceled"
      assert WorkItems.state_for(ctx.db, item.id) == "open"
    end
  end

  test "an elected reopen replacement still refuses missing saved wake history", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Unknown retained history"})
    old_id = routing_wake_id(ctx.db, item.id)
    disable_work_item_withdrawals(ctx)

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "later"})

    assert {:ok, _} = DB.query(ctx.db, "DELETE FROM wakes WHERE wakeId=?1", [old_id])

    assert {:error, %{message: message}} =
             Dispatch.dispatch(
               ctx.db,
               ctx.handlers,
               work_item_call("work-item-reopen", {:user, "carla"}, %{work_item_id: item.id})
             )

    assert message =~ "missing wake"
    assert WorkItems.state_for(ctx.db, item.id) == "iceboxed"
    assert routing_wake_id(ctx.db, item.id) == old_id
    assert item_wake_count(ctx.db, item.id) == 0
  end

  defp disable_work_item_withdrawals(ctx) do
    path = Path.join(ctx.law_base, "identity/rules/row-reaction-work-items.toml")

    contents =
      File.read!(path)
      |> String.split("[[reaction]]")
      |> Enum.map_join("[[reaction]]", fn block ->
        if String.contains?(block, "-withdraw\""),
          do:
            String.replace(
              block,
              ~s(events = ["work_item_observation"]),
              ~s(events = ["disabled_observation"])
            ),
          else: block
      end)

    File.write!(path, contents)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
  end

  test "changed rail controls terminal-state delivery eligibility without a compiled open-item filter",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Changed terminal eligibility"})
    old_id = routing_wake_id(ctx.db, item.id)
    disable_work_item_withdrawals(ctx)

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "later"})

    path = Path.join(ctx.law_base, "identity/rules/row-reaction-work-items.toml")
    bytes = File.read!(path)

    bytes =
      String.replace(
        bytes,
        ~s({ ref = "facts.work_item.state" }, "open"),
        ~s({ ref = "facts.work_item.state" }, "iceboxed"),
        global: false
      )

    File.write!(path, bytes)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert Wakes.get(ctx.db, old_id).state == "pending"
    deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, old_id))
    replacement = routing_wake_id(ctx.db, item.id)
    assert is_binary(replacement)
    refute replacement == old_id
    assert Wakes.get(ctx.db, replacement).state == "pending"
    assert item_wake_count(ctx.db, item.id) == 1
    assert WorkItems.state_for(ctx.db, item.id) == "iceboxed"
  end

  ## Proof 1 — create arms bracket 1; keyed replay returns the original, arms nothing.

  test "Proof 1: create (keyed and keyless) arms bracket 1; keyed replay is inert", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Route me"})
    assert item.state == "open"
    assert item.ownerUserId == "carla"

    routing = routing_wake_id(ctx.db, item.id)
    assert is_binary(routing)
    wake = Wakes.get(ctx.db, routing)
    assert wake.consumer == "prompt"
    assert wake.session_key == Org.personal_session_key("carla")
    assert wake.work_item_id == item.id
    assert wake.prompt =~ "route it or icebox it"
    assert item_wake_count(ctx.db, item.id) == 1

    keyed = create(ctx, {:user, "carla"}, %{title: "Keyed", idempotency_key: "kc"})
    original_routing = routing_wake_id(ctx.db, keyed.id)
    assert is_binary(original_routing)

    replay = create(ctx, {:user, "carla"}, %{title: "Different title", idempotency_key: "kc"})
    assert replay.id == keyed.id
    # Replay arms NOTHING new: same routing wake, still exactly one pending wake.
    assert routing_wake_id(ctx.db, keyed.id) == original_routing
    assert item_wake_count(ctx.db, keyed.id) == 1
    assert work_item_count(ctx.db) == 2
  end

  ## Proof 2 — first assign AND first dispatch cancel bracket 1; both persist workItemId.

  test "Proof 2: first assign and first dispatch each cancel bracket 1 and persist workItemId",
       ctx do
    a_item = create(ctx, {:user, "carla"}, %{title: "Assign path"})
    a_routing = routing_wake_id(ctx.db, a_item.id)
    {:ok, assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "work", a_item.id)
    assert assignment.workItemId == a_item.id
    assert routing_wake_id(ctx.db, a_item.id) == nil
    assert Wakes.get(ctx.db, a_routing).state == "canceled"

    assert [
             "tightbeam:work-items",
             "routing_bracket_satisfied",
             "assignment_transition",
             source_assignment_id,
             "disposition",
             "assignment_transition",
             disposition_assignment_id,
             "work_item",
             assignment_work_item,
             "linked_work_open",
             "routing_bracket",
             bracket_id,
             1
           ] = cancellation(ctx.db, a_routing)

    assert source_assignment_id == assignment.id
    assert disposition_assignment_id == assignment.id
    assert assignment_work_item == a_item.id
    assert bracket_id == a_item.id

    d_item = create(ctx, {:user, "carla"}, %{title: "Dispatch path"})
    d_routing = routing_wake_id(ctx.db, d_item.id)
    {:ok, dispatched} = disp_dispatch(ctx, {:user, "carla"}, "holder", "work", d_item.id)
    assert dispatched.workItemId == d_item.id
    assert routing_wake_id(ctx.db, d_item.id) == nil
    assert Wakes.get(ctx.db, d_routing).state == "canceled"
    assert Enum.at(cancellation(ctx.db, d_routing), 0) == "tightbeam:work-items"
  end

  test "typed bracket refusal rolls back the caller transaction", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Refused bracket"})
    routing = routing_wake_id(ctx.db, item.id)

    assert {:error, %WorkItems.CancellationRefused{wake_id: ^routing}} =
             DB.transaction(ctx.db, fn txn ->
               WorkItems.cancel_brackets_in_txn(txn, item.id, %{
                 causal_source: %{kind: "session_transition", id: "missing-session"},
                 outcome: %{kind: "no_replacement"}
               })
             end)

    assert routing_wake_id(ctx.db, item.id) == routing
    assert Wakes.get(ctx.db, routing).state == "pending"

    assert {:ok, []} =
             DB.query(ctx.db, "SELECT wakeId FROM wake_cancellations WHERE wakeId=?1", [routing])
  end

  test "linked assign and dispatch roll back the complete accepted bundle", ctx do
    for {verb, dispatch_fun} <- [
          {"assign", &disp_assign(&1, {:user, "carla"}, "holder", &2, &3)},
          {"dispatch", &disp_dispatch(&1, {:user, "carla"}, "holder", &2, &3)}
        ] do
      subject = "forced #{verb} rollback"
      item = create(ctx, {:user, "carla"}, %{title: subject})
      routing = routing_wake_id(ctx.db, item.id)

      :ok =
        DB.execute(
          ctx.db,
          """
          CREATE TRIGGER force_#{verb}_bracket_rollback
          BEFORE UPDATE OF state ON wakes
          WHEN OLD.wakeId='#{routing}' AND NEW.state='canceled'
          BEGIN
            SELECT RAISE(ABORT, 'forced #{verb} bracket rollback');
          END;
          """
        )

      assert {:error, %{code: "server_error", message: message}} =
               dispatch_fun.(ctx, subject, item.id)

      assert message =~ "forced #{verb} bracket rollback"
      assert routing_wake_id(ctx.db, item.id) == routing
      assert Wakes.get(ctx.db, routing).state == "pending"

      assert {:ok, [[0, 0, 0, 0, 0, 0]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT
                   (SELECT count(*) FROM assignments WHERE subject=?1),
                   (SELECT count(*) FROM wakes w JOIN assignments a ON a.id=w.assignmentId
                      WHERE a.subject=?1 AND w.consumer LIKE 'assignment_inactivity_%'),
                   (SELECT count(*) FROM effort_checkin_generations g
                      JOIN assignments a ON a.id=g.assignmentId WHERE a.subject=?1),
                   (SELECT count(*) FROM wake_cancellations WHERE wakeId=?2),
                   (SELECT count(*) FROM events
                      WHERE verb=?3 AND payload LIKE '%' || ?1 || '%'),
                   (SELECT count(*) FROM turns WHERE prompt LIKE '%' || ?1 || '%')
                 """,
                 [subject, routing, verb]
               )
    end
  end

  test "linked assign and dispatch roll back the complete bundle when event append fails", ctx do
    for {verb, dispatch_fun} <- [
          {"assign", &disp_assign(&1, {:user, "carla"}, "holder", &2, &3)},
          {"dispatch", &disp_dispatch(&1, {:user, "carla"}, "holder", &2, &3)}
        ] do
      subject = "forced #{verb} event rollback"
      item = create(ctx, {:user, "carla"}, %{title: subject})
      routing = routing_wake_id(ctx.db, item.id)

      :ok =
        DB.execute(
          ctx.db,
          """
          CREATE TRIGGER force_#{verb}_event_rollback
          BEFORE INSERT ON events
          WHEN NEW.verb='#{verb}' AND NEW.payload LIKE '%#{subject}%'
          BEGIN
            SELECT RAISE(ABORT, 'forced #{verb} event rollback');
          END;
          """
        )

      # The event append is part of the handler's own transaction now, so its
      # failure rolls the bundle back and comes back as the handler's error.
      assert {:error, %{code: "server_error", message: message}} =
               dispatch_fun.(ctx, subject, item.id)

      assert message =~ "forced #{verb} event rollback"
      assert routing_wake_id(ctx.db, item.id) == routing
      assert Wakes.get(ctx.db, routing).state == "pending"

      assert {:ok, [[0, 0, 0, 0, 0, 0]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT
                   (SELECT count(*) FROM assignments WHERE subject=?1),
                   (SELECT count(*) FROM wakes w JOIN assignments a ON a.id=w.assignmentId
                      WHERE a.subject=?1 AND w.consumer LIKE 'assignment_inactivity_%'),
                   (SELECT count(*) FROM effort_checkin_generations g
                      JOIN assignments a ON a.id=g.assignmentId WHERE a.subject=?1),
                   (SELECT count(*) FROM wake_cancellations WHERE wakeId=?2),
                   (SELECT count(*) FROM events
                      WHERE verb=?3 AND payload LIKE '%' || ?1 || '%'),
                   (SELECT count(*) FROM turns WHERE prompt LIKE '%' || ?1 || '%')
                 """,
                 [subject, routing, verb]
               )
    end
  end

  ## Proof 3 — bracket-1 fire re-arms; icebox cancels and stops the nag.

  test "Proof 3: an ignored bracket-1 wake re-arms on fire; icebox stops the nag", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Nagged"})
    old = routing_wake_id(ctx.db, item.id)

    deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, old))

    assert Wakes.get(ctx.db, old).state == "fired"
    new = routing_wake_id(ctx.db, item.id)
    assert new != old
    assert Wakes.get(ctx.db, new).state == "pending"

    # One nag turn was delivered to the owner's personal session.
    assert Enum.any?(
             Projection.list_after(ctx.db, Org.personal_session_key("carla"), nil, 10),
             &(&1.content =~ "route it or icebox it")
           )

    assert %{ok: true, workItem: %{state: "iceboxed"}} =
             dispose(ctx, "work-item-icebox", {:user, ctx.holder.owner_user_id}, item.id, %{
               reason: "waiting for the next review"
             })

    assert routing_wake_id(ctx.db, item.id) == nil
    assert Wakes.get(ctx.db, new).state == "canceled"

    assert [
             "tightbeam:work-items",
             "routing_bracket_satisfied",
             "work_item_transition",
             _source_id,
             "disposition",
             "work_item_transition",
             _disposition_id,
             "work_item",
             item_id,
             "linked_work_not_open",
             nil,
             nil,
             0
           ] = cancellation(ctx.db, new)

    assert item_id == item.id
  end

  ## Proof 4 — last-close of a non-terminal item arms the slate wake in the close txn;
  ## cannot-proceed alone stays open; next assign cancels; re-arms on the next last-close.

  test "Proof 4: every close path arms bracket 2 while cannot-proceed stays open", ctx do
    # Completion path + the full assign/cancel/re-arm cycle.
    item = create(ctx, {:user, "carla"}, %{title: "Slate"})
    {:ok, a} = disp_assign(ctx, {:user, "carla"}, "holder", "w", item.id)
    complete(ctx, "holder", a.id)

    slate = slate_wake_id(ctx.db, item.id)
    assert is_binary(slate)
    wake = Wakes.get(ctx.db, slate)
    # Durable row (survives a crash between commit and any delivery — no callback).
    assert wake.state == "pending"
    assert wake.session_key == Org.personal_session_key("carla")
    assert wake.prompt =~ "Assignment #{a.id} was completed by session:holder."
    assert wake.prompt =~ "Open a card, record a wait, close, icebox, or fail the item."

    {:ok, a2} = disp_assign(ctx, {:user, "carla"}, "holder", "w2", item.id)
    assert a2.workItemId == item.id
    assert slate_wake_id(ctx.db, item.id) == nil
    assert Wakes.get(ctx.db, slate).state == "canceled"

    complete(ctx, "holder", a2.id)
    slate2 = slate_wake_id(ctx.db, item.id)
    assert is_binary(slate2)
    assert slate2 != slate

    # Cannot-proceed keeps the assignment and item open; disposer revocation then closes it.
    paused_item = create(ctx, {:user, "carla"}, %{title: "Paused"})
    {:ok, paused} = disp_assign(ctx, {:user, "carla"}, "holder", "paused", paused_item.id)
    cannot_proceed(ctx, "holder", paused.id)
    assert slate_wake_id(ctx.db, paused_item.id) == nil
    revoke(ctx, paused.id)
    assert is_binary(slate_wake_id(ctx.db, paused_item.id))

    # Revoke path.
    revoke_item = create(ctx, {:user, "carla"}, %{title: "Revoked"})
    {:ok, ra} = disp_assign(ctx, {:user, "carla"}, "holder", "rw", revoke_item.id)
    revoke(ctx, ra.id)
    assert is_binary(slate_wake_id(ctx.db, revoke_item.id))

    # Retire-strand path (interrupt_for_retire closes the strand's open assignments).
    strand_holder = session(ctx.db, "strand-holder", "carla")
    retire_item = create(ctx, {:user, "carla"}, %{title: "Stranded"})
    {:ok, _ta} = disp_assign(ctx, {:user, "carla"}, "strand-holder", "tw", retire_item.id)

    {:ok, _} =
      DB.transaction(ctx.db, fn txn ->
        Assignments.interrupt_for_retire_in_txn(
          txn,
          strand_holder.session_key,
          "carla",
          "user:carla"
        )
      end)

    assert is_binary(slate_wake_id(ctx.db, retire_item.id))
  end

  ## Proof 5 — terminal dispositions transition, cancel both brackets, refuse work, no-op, reopen.

  test "Proof 5: dispositions transition, cancel both brackets, refuse work, no-op, reopen",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Disposed"})
    {:ok, a} = disp_assign(ctx, {:user, "carla"}, "holder", "w", item.id)
    complete(ctx, "holder", a.id)
    slate = slate_wake_id(ctx.db, item.id)
    assert is_binary(slate)

    assert %{ok: true, workItem: %{state: "iceboxed"}} =
             dispose(ctx, "work-item-icebox", {:user, ctx.holder.owner_user_id}, item.id, %{
               reason: "waiting for the next review"
             })

    # Cancels BOTH brackets (slate wake canceled, both ids cleared).
    assert Wakes.get(ctx.db, slate).state == "canceled"
    assert routing_wake_id(ctx.db, item.id) == nil
    assert slate_wake_id(ctx.db, item.id) == nil

    # Refuses assign/dispatch afterward (terminal guard).
    assert {:error, %{code: "work_item_not_open"}} =
             disp_assign(ctx, {:user, "carla"}, "holder", "again", item.id)

    # Same-state disposition is a no-op success.
    assert %{ok: true, workItem: %{state: "iceboxed"}} =
             dispose(ctx, "work-item-icebox", {:user, ctx.holder.owner_user_id}, item.id, %{
               reason: "waiting for the next review"
             })

    # Reopen re-arms bracket 1.
    assert %{ok: true, workItem: %{state: "open"}} =
             dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)

    reopened_routing = routing_wake_id(ctx.db, item.id)
    assert is_binary(reopened_routing)
    assert Wakes.get(ctx.db, reopened_routing).state == "pending"

    # close and fail transition and refuse too.
    close_item = create(ctx, {:user, "carla"}, %{title: "Closeable"})

    assert %{ok: true, workItem: %{state: "closed"}} =
             dispose(ctx, "work-item-close", {:user, "carla"}, close_item.id)

    assert {:error, %{code: "work_item_not_open"}} =
             disp_assign(ctx, {:user, "carla"}, "holder", "x", close_item.id)

    fail_item = create(ctx, {:user, "carla"}, %{title: "Failable"})

    assert %{ok: true, workItem: %{state: "failed"}} =
             dispose(ctx, "work-item-fail", {:user, "carla"}, fail_item.id)

    assert {:error, %{code: "work_item_not_open"}} =
             disp_assign(ctx, {:user, "carla"}, "holder", "x", fail_item.id)
  end

  ## Disposition authority — owner-or-admin, resolved through the session's user.

  test "disposition authority: an admin session disposes a foreign item; a non-admin cannot",
       ctx do
    eves_item = create(ctx, {:user, "eve"}, %{title: "Eve's item"})

    # A non-admin session (dana) cannot dispose another user's item.
    assert %{code: "not_authorized"} =
             dispose(ctx, "work-item-close", {:session, "dsession"}, eves_item.id)

    # "holder" is owned by carla, who is admin — an admin session (not the owner)
    # disposes it. Before the fix this was wrongly refused (session != owner).
    assert %{ok: true, workItem: %{state: "closed"}} =
             dispose(ctx, "work-item-close", {:session, "holder"}, eves_item.id)

    # A non-admin session still disposes its OWN owner's item.
    danas_item = create(ctx, {:user, "dana"}, %{title: "Dana's item"})

    assert %{ok: true, workItem: %{state: "iceboxed"}} =
             dispose(ctx, "work-item-icebox", {:session, "dsession"}, danas_item.id, %{
               reason: "waiting for the next review"
             })
  end

  ## Proof 6 — owner resolution: session-created items anchor to the session's owning user.

  test "Proof 6: a session-created item is owned by its session's user; bracket targets the main",
       ctx do
    item = create(ctx, {:session, "dsession"}, %{title: "Session filed"})
    assert item.ownerUserId == "dana"
    assert item.createdBySession == "dsession"

    wake = Wakes.get(ctx.db, routing_wake_id(ctx.db, item.id))
    # The bracket wake reaches the durable personal session, never the creator session.
    assert wake.session_key == Org.personal_session_key("dana")
    refute wake.session_key == "dsession"
  end

  ## Proof 7 — assignment close still arms the work-item slate without retired check-ins.

  test "Proof 7: a dispatched assignment closes and arms the slate without effort check-ins",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Coexist"})
    {:ok, d} = disp_dispatch(ctx, {:user, "carla"}, "holder", "w", item.id)

    assert effort_state(ctx.db, d.id) == nil

    complete(ctx, "holder", d.id)

    # Ordinary assignment closure and the work-item slate still proceed.
    assert effort_state(ctx.db, d.id) == nil
    assert is_binary(slate_wake_id(ctx.db, item.id))
    assert assignment_state(ctx.db, d.id) == "closed"
  end

  ## Proof 8 — feature_smoke journey.

  test "Proof 9: create -> nag -> dispatch cancels -> revoke arms slate -> fail disposes", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Journey"})

    # Idle past the triage horizon: the routing wake fires and re-nags.
    deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, routing_wake_id(ctx.db, item.id)))

    assert Enum.any?(
             Projection.list_after(ctx.db, Org.personal_session_key("carla"), nil, 10),
             &(&1.content =~ "route it or icebox it")
           )

    # Dispatch cancels bracket 1.
    {:ok, d} = disp_dispatch(ctx, {:user, "carla"}, "holder", "ship", item.id)
    assert routing_wake_id(ctx.db, item.id) == nil

    # Revoke (last close) arms the slate wake, which then arrives.
    revoke(ctx, d.id)
    slate = slate_wake_id(ctx.db, item.id)
    assert is_binary(slate)
    deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, slate))

    assert Enum.any?(
             Projection.list_after(ctx.db, Org.personal_session_key("carla"), nil, 10),
             &(&1.content =~ "Open a card, record a wait, close, icebox, or fail the item.")
           )

    # work-item-fail disposes and cancels bracket 2.
    assert %{ok: true, workItem: %{state: "failed", failReason: "shipped elsewhere"}} =
             dispose(ctx, "work-item-fail", {:user, "carla"}, item.id, %{
               reason: "shipped elsewhere"
             })

    assert slate_wake_id(ctx.db, item.id) == nil
  end

  ## Proof 10 — dispatch replay bypasses the terminal guard.

  test "Proof 10: a keyed dispatch replay returns the original across any workItemId, even disposed",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Replay"})
    other = create(ctx, {:user, "carla"}, %{title: "Other"})

    {:ok, orig} = disp_dispatch(ctx, {:user, "carla"}, "holder", "ship", item.id, key: "dk")
    assert orig.workItemId == item.id

    # Dispose the item since — the replay must still succeed (no terminal-guard eval).
    revoke(ctx, orig.id)
    dispose(ctx, "work-item-fail", {:user, "carla"}, item.id)

    for work_item_id <- [item.id, other.id, nil, "wi_unknown"] do
      assert {:ok, replay} =
               disp_dispatch(ctx, {:user, "carla"}, "holder", "ship", work_item_id, key: "dk")

      assert replay.id == orig.id
      assert replay.workItemId == item.id
    end
  end

  test "Proof 10 (added): a keyed assign replay through Dispatch is statute-inert", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Assign replay"})
    {:ok, orig} = disp_assign(ctx, {:user, "carla"}, "holder", "seed", item.id, key: "ak")
    assert orig.workItemId == item.id

    # Install a statute that Rules.decide WOULD deny a user-origin assign under.
    load_rules(ctx, """
    [[rule]]
    name = "deny-assign"
    verb = "assign"
    archetypes = ["*"]
    text = "assign denied"
    [[rule.deny_when]]
    fact = "caller.origin_class"
    op = "eq"
    value = "user"
    """)

    # The statute is live: a fresh (non-replay) assign is denied by the rail.
    assert {:error, %{code: "rule_denied"}} =
             disp_assign(ctx, {:user, "carla"}, "holder", "fresh", item.id)

    # The keyed replay short-circuits ABOVE the rail: the original assignment
    # returns untouched and no remedy episode is filed (statute inertness).
    assert {:ok, replay} =
             disp_assign(ctx, {:user, "carla"}, "holder", "ignored", item.id, key: "ak")

    assert replay.id == orig.id
    assert replay.workItemId == item.id
    assert RailRemedy.episode(ctx.db, "deny-assign", item.id) == nil
  end

  ## Proof 11 — disposition-while-open is refused with a legible error.

  test "Proof 11: icebox/close/fail are refused while any assignment is open", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Busy"})
    {:ok, _a} = disp_assign(ctx, {:user, "carla"}, "holder", "w", item.id)

    for verb <- ["work-item-icebox", "work-item-close", "work-item-fail"] do
      extra = if verb == "work-item-icebox", do: %{reason: "waiting for review"}, else: %{}

      assert %{code: "assignments_open"} =
               dispose(ctx, verb, {:user, ctx.holder.owner_user_id}, item.id, extra)
    end
  end

  ## Proof 13 — fail and icebox reasons share the persisted failReason field.

  test "Proof 13: work-item-fail and work-item-icebox reasons persist and surface", ctx do
    owner = ctx.holder.owner_user_id
    iceboxed = create(ctx, {:user, owner}, %{title: "Iceboxed with reason"})

    assert %{code: "missing_reason"} =
             dispose(ctx, "work-item-icebox", {:user, owner}, iceboxed.id)

    assert %{code: "missing_reason"} =
             dispose(ctx, "work-item-icebox", {:user, owner}, iceboxed.id, %{reason: " \t "})

    assert %{workItem: %{state: "open", failReason: nil}} = get(ctx, iceboxed.id)

    assert %{workItem: %{state: "iceboxed", failReason: "waiting for a decision"}} =
             dispose(ctx, "work-item-icebox", {:user, owner}, iceboxed.id, %{
               reason: "waiting for a decision"
             })

    assert get(ctx, iceboxed.id).workItem.failReason == "waiting for a decision"

    assert Enum.find(list(ctx).workItems, &(&1.id == iceboxed.id)).failReason ==
             "waiting for a decision"

    assert WorkState.item_detail(ctx.db, iceboxed.id).workItem.failReason ==
             "waiting for a decision"

    item = create(ctx, {:user, owner}, %{title: "Failed with reason"})

    assert %{workItem: %{failReason: "cannot repro"}} =
             dispose(ctx, "work-item-fail", {:user, owner}, item.id, %{reason: "cannot repro"})

    assert get(ctx, item.id).workItem.failReason == "cannot repro"
    assert Enum.find(list(ctx).workItems, &(&1.id == item.id)).failReason == "cannot repro"
    assert WorkState.item_detail(ctx.db, item.id).workItem.failReason == "cannot repro"

    closed = create(ctx, {:user, owner}, %{title: "Closed"})

    assert %{workItem: %{failReason: nil}} =
             dispose(ctx, "work-item-close", {:user, owner}, closed.id)
  end

  ## Proof 14 — response shapes carry owner/state/failReason; never wake ids.

  test "Proof 14: every response object exposes owner/state/failReason and hides wake ids", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Shaped"})

    objects = [
      item,
      get(ctx, item.id).workItem,
      Enum.find(list(ctx).workItems, &(&1.id == item.id)),
      update(ctx, item.id, %{title: "Reshaped"}),
      WorkState.item_detail(ctx.db, item.id).workItem,
      Enum.find(WorkState.list_items(ctx.db, %{}).items, &(&1.workItem.id == item.id)).workItem
    ]

    for object <- objects do
      assert Map.has_key?(object, :ownerUserId)
      assert Map.has_key?(object, :state)
      assert Map.has_key?(object, :failReason)
      refute Map.has_key?(object, :routingWakeId)
      refute Map.has_key?(object, :slateWakeId)
    end

    disposition = dispose(ctx, "work-item-close", {:user, "carla"}, item.id)
    assert %{ok: true, workItem: work_item} = disposition
    assert map_size(disposition) == 2
    refute Map.has_key?(disposition.workItem, :routingWakeId)
    refute Map.has_key?(work_item, :assignments)

    # A same-state no-op returns the same ok envelope and changes nothing.
    assert %{ok: true, workItem: %{state: "closed"}} =
             dispose(ctx, "work-item-close", {:user, "carla"}, item.id)
  end

  ## Proof 15 — create doorbell: one on a real create, zero on a keyed replay.

  test "Proof 15: an actual create publishes to the owner's board (unassigned); replay is silent",
       ctx do
    carla = observe("carla")
    eve = observe("eve")

    # An UNASSIGNED item has no holders: the doorbell must still reach its owner.
    item = create(ctx, {:user, "carla"}, %{title: "Doorbell", idempotency_key: "dk"})
    assert doorbell_count(ctx.db, item.id) == 1
    assert [%{"type" => "work_item_event", "kind" => "metadata"}] = Observer.drain(carla)
    assert Observer.drain(eve) == []

    replay = create(ctx, {:user, "carla"}, %{title: "Doorbell", idempotency_key: "dk"})
    assert replay.id == item.id
    assert doorbell_count(ctx.db, item.id) == 1
    assert Observer.drain(carla) == []

    assert item.id in item_ids(WorkState.list_items(ctx.db, %{owner_user_id: "carla"}))
    refute item.id in item_ids(WorkState.list_items(ctx.db, %{owner_user_id: "eve"}))
  end

  ## Proof 16 — the in-txn state='open' interlock aborts an insert racing a disposition.

  test "Proof 16: through Dispatch, a disposition landing between the guards aborts the insert",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Raced"})

    # The pre-statute guard (Dispatch precheck) will read this open state and proceed.
    assert WorkItems.state_for(ctx.db, item.id) == "open"

    call =
      assign_call({:user, "carla"}, "holder", "w", item.id)
      |> Map.put(:on_work_item_interlock, fn txn ->
        # A genuine disposition (close) commits AFTER the pre-statute guard read
        # but BEFORE the insert — the same mechanics work-item-close applies
        # (cancel both brackets, set state). The substrate is one BEGIN IMMEDIATE
        # connection, so this txn seam is how a committed disposition interleaves;
        # a literal second connection would serialize behind this transaction.
        Txn.q(txn, "UPDATE work_items SET state = 'closed' WHERE id = ?1", [item.id])

        Tightbeam.CausalEvents.append_in_txn(txn, %{
          kind: "disposition_transition",
          job_ref: item.id,
          assignment_id: nil,
          session_key: nil,
          detail: %{workItemId: item.id, fromState: "open", toState: "closed"}
        })

        [[transition_id]] = Txn.q(txn, "SELECT last_insert_rowid()")

        WorkItems.cancel_brackets_in_txn(txn, item.id, %{
          causal_source: %{kind: "work_item_transition", id: to_string(transition_id)},
          outcome: %{
            kind: "disposition",
            disposition_kind: "work_item_transition",
            disposition_id: to_string(transition_id)
          }
        })
      end)

    # Driven through the chokepoint: precheck saw open, only the in-txn interlock
    # catches the disposition and aborts the insert.
    assert {:error, %{code: "work_item_not_open"}} = Dispatch.dispatch(ctx.db, ctx.handlers, call)

    # The now-terminal item never acquired an assignment.
    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM assignments WHERE workItemId = ?1", [item.id])

    assert WorkItems.state_for(ctx.db, item.id) == "closed"
  end

  ## Proof 17 — bracket-2 slate re-arm on fire.

  test "Proof 17: an ignored slate wake re-arms itself at the next horizon", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Slate re-arm"})
    {:ok, a} = disp_assign(ctx, {:user, "carla"}, "holder", "w", item.id)
    complete(ctx, "holder", a.id)

    slate = slate_wake_id(ctx.db, item.id)
    deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, slate))

    assert Wakes.get(ctx.db, slate).state == "fired"
    new = slate_wake_id(ctx.db, item.id)
    assert new != slate
    assert Wakes.get(ctx.db, new).state == "pending"

    assert Tightbeam.WaitLinks.summaries(ctx.db, [item.id])[item.id].waiting == %{
             agent: false,
             time: false,
             event: false,
             userIds: []
           }

    principal = %{kind: "user", id: "carla", is_admin: true}

    for kind <- ["work-item", "session"], ended <- ["true", "false"] do
      id = if kind == "work-item", do: item.id, else: Wakes.get(ctx.db, new).session_key
      {:ok, request} = Tightbeam.WaitLinks.request(%{"includeEnded" => ended}, kind, id)
      {:ok, page} = Tightbeam.WaitLinks.page(ctx.db, kind, id, principal, request)
      refute Enum.any?(page.items, &(&1[:id] in ["wake:" <> slate, "wake:" <> new]))
    end

    for wake_id <- [slate, new] do
      assert Tightbeam.StateResources.wake(Tightbeam.StateResources.query_wake(ctx.db, wake_id))[
               "waitOn"
             ] == []
    end
  end

  test "slate notices use the recorded delivery owner when scheduled and re-armed", ctx do
    delivery_owner = ctx.dsession.session_key
    item = create(ctx, {:user, ctx.holder.owner_user_id}, %{title: "Slate delivery owner"})

    assert %{deliveryOwnerSessionKey: ^delivery_owner} =
             update(ctx, item.id, %{delivery_owner_session_key: delivery_owner})

    {:ok, assignment} =
      disp_assign(ctx, {:user, ctx.holder.owner_user_id}, "holder", "w", item.id)

    complete(ctx, "holder", assignment.id)

    slate = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
    assert slate.session_key == delivery_owner

    deliver_bracket_wake(ctx.db, slate)

    rearmed = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
    refute rearmed.wake_id == slate.wake_id
    assert rearmed.session_key == delivery_owner
  end

  test "slate notices fall back to the owner personal session when no delivery owner is recorded",
       ctx do
    owner_session = Org.personal_session_key(ctx.holder.owner_user_id)
    item = create(ctx, {:user, ctx.holder.owner_user_id}, %{title: "Slate owner fallback"})

    {:ok, assignment} =
      disp_assign(ctx, {:user, ctx.holder.owner_user_id}, "holder", "w", item.id)

    complete(ctx, "holder", assignment.id)

    slate = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
    assert slate.session_key == owner_session

    deliver_bracket_wake(ctx.db, slate)

    rearmed = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
    refute rearmed.wake_id == slate.wake_id
    assert rearmed.session_key == owner_session
  end

  for retirement_time <- [:before_arm, :before_rearm], mode <- [:ordinary, :ephemeral] do
    @retirement_time retirement_time
    @retirement_mode mode
    test "slate notices fall back after #{@retirement_mode} delivery owner retirement #{@retirement_time}",
         ctx do
      delivery_owner = ctx.dsession.session_key
      owner_session = Org.personal_session_key(ctx.holder.owner_user_id)
      item = create(ctx, {:user, ctx.holder.owner_user_id}, %{title: "Retired delivery owner"})
      update(ctx, item.id, %{delivery_owner_session_key: delivery_owner})

      retire = fn ->
        assert {:ok, %{state: "retired"}} =
                 DB.transaction_then(
                   ctx.db,
                   fn txn ->
                     Org.retire_in_txn(txn, delivery_owner, "test:retirement",
                       mode: @retirement_mode
                     )
                   end,
                   fn txn, session ->
                     Wakes.row_commit_in_txn(txn, [])
                     session
                   end
                 )
      end

      {:ok, assignment} =
        disp_assign(ctx, {:user, ctx.holder.owner_user_id}, "holder", "w", item.id)

      if @retirement_time == :before_arm do
        retire.()
      end

      complete(ctx, "holder", assignment.id)
      slate = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))

      if @retirement_time == :before_arm do
        assert slate.session_key == owner_session
      else
        assert slate.session_key == delivery_owner
        retire.()
      end

      assert get(ctx, item.id).workItem.deliveryOwnerSessionKey == delivery_owner
      current_slate = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
      assert current_slate.session_key == owner_session
      deliver_bracket_wake(ctx.db, current_slate)

      rearmed = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
      refute rearmed.wake_id == current_slate.wake_id
      assert rearmed.session_key == owner_session
    end
  end

  ## Proof 18 — a non-admin owner sees its own UNASSIGNED item through the owner path.

  test "Proof 18: a non-admin owner lists and details its own unassigned item", ctx do
    item = create(ctx, {:user, "dana"}, %{title: "Dana's item"})

    listed = item_ids(WorkState.list_items(ctx.db, %{owner_user_id: "dana"}))
    assert item.id in listed

    detail = WorkState.item_detail(ctx.db, item.id)
    assert detail.workItem.ownerUserId == "dana"
    assert detail.assignments == []

    # A different non-admin, non-owner does not see it (owner path, not admin bypass).
    refute item.id in item_ids(WorkState.list_items(ctx.db, %{owner_user_id: "eve"}))
  end

  ## Proof 19 — disposition doorbells fire on real transitions, stay silent on no-ops.

  test "Proof 19: each real disposition emits a doorbell; a same-state no-op emits none", ctx do
    owner = ctx.holder.owner_user_id
    item = create(ctx, {:user, owner}, %{title: "Doorbells"})
    base = doorbell_count(ctx.db, item.id)

    # A disposition on an UNASSIGNED item still reaches the owner's board.
    observer = observe(owner)
    dispose(ctx, "work-item-icebox", {:user, owner}, item.id, %{reason: "waiting for review"})
    assert doorbell_count(ctx.db, item.id) == base + 1
    assert [%{"type" => "work_item_event", "kind" => "metadata"}] = Observer.drain(observer)

    # Same-state no-op: no doorbell, no publish.
    dispose(ctx, "work-item-icebox", {:user, owner}, item.id, %{reason: "same-state retry"})
    assert doorbell_count(ctx.db, item.id) == base + 1
    assert Observer.drain(observer) == []

    dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)
    assert doorbell_count(ctx.db, item.id) == base + 2

    dispose(ctx, "work-item-close", {:user, "carla"}, item.id)
    assert doorbell_count(ctx.db, item.id) == base + 3

    fail_item = create(ctx, {:user, "carla"}, %{title: "Failing"})
    fail_base = doorbell_count(ctx.db, fail_item.id)
    dispose(ctx, "work-item-fail", {:user, "carla"}, fail_item.id)
    assert doorbell_count(ctx.db, fail_item.id) == fail_base + 1
  end

  test "recorded wait quiets routing only and completion resumes reminders once", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Await upstream"})
    upstream = create(ctx, {:user, "carla"}, %{title: "Upstream"})
    {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Upstream", upstream.id)
    routing = routing_wake_id(ctx.db, item.id)
    %{wait: wait} = record_item_wait(ctx, item.id, %{assignment_id: resolver.id})
    assert wait.active
    assert Wakes.get(ctx.db, routing).state == "canceled"
    assert routing_wake_id(ctx.db, item.id) == nil
    assert slate_wake_id(ctx.db, item.id) == nil
    # Idempotent retry preserves both identity and the original safety deadline.
    assert %{wait: ^wait} = record_item_wait(ctx, item.id, %{assignment_id: resolver.id})
    assert %{assignment: %{outcome: "completed"}} = complete(ctx, "holder", resolver.id)
    wake = Wakes.get(ctx.db, wait.wakeId)
    assert wake.recognition_path == "success"
    refute get(ctx, item.id).wait.active
    reminder = Wakes.get(ctx.db, routing_wake_id(ctx.db, item.id))
    assert reminder.due_at >= wake.recognition_at + 86_400_000
    assert reminder.wake_id != routing

    assert {:ok, _} =
             DB.transaction(ctx.db, fn txn ->
               Tightbeam.WorkItemWaits.release_in_txn(txn, wait.wakeId)
             end)

    assert routing_wake_id(ctx.db, item.id) == reminder.wake_id
  end

  test "assignment activity during an item wait keeps assignment notices but quiets slate", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Waiting item"})
    upstream = create(ctx, {:user, "carla"}, %{title: "Dependency"})
    {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Dependency", upstream.id)
    %{wait: wait} = record_item_wait(ctx, item.id, %{assignment_id: resolver.id})
    {:ok, assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "Related work", item.id)
    assert get(ctx, item.id).wait.active
    assert %{assignment: _} = complete(ctx, "holder", assignment.id)
    assert slate_wake_id(ctx.db, item.id) == nil
    assert get(ctx, item.id).wait.active
    assert %{outcome: "revoked"} = revoke(ctx, resolver.id)
    assert Wakes.get(ctx.db, wait.wakeId).recognition_path == "reconsideration"
    assert get(ctx, item.id).wait.recognitionDisposition == "revoked"
    assert is_binary(slate_wake_id(ctx.db, item.id))
    assert routing_wake_id(ctx.db, item.id) == nil
  end

  test "replacing and withdrawing waits leaves no stale continuation", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Change dependency"})
    upstream = create(ctx, {:user, "carla"}, %{title: "Dependency"})
    {:ok, first} = disp_assign(ctx, {:user, "carla"}, "holder", "First", upstream.id)
    {:ok, second} = disp_assign(ctx, {:user, "carla"}, "holder", "Second", upstream.id)
    %{wait: old} = record_item_wait(ctx, item.id, %{assignment_id: first.id})
    %{wait: next} = record_item_wait(ctx, item.id, %{assignment_id: second.id})
    assert old.wakeId != next.wakeId
    assert Wakes.get(ctx.db, old.wakeId).state == "canceled"
    complete(ctx, "holder", first.id)
    assert get(ctx, item.id).wait.active

    assert %{wait: %{active: false}} =
             ctx.handlers["work-item-wait-withdraw"].(
               work_item_call("work-item-wait-withdraw", {:user, "carla"}, %{
                 work_item_id: item.id
               })
             )

    assert Wakes.get(ctx.db, next.wakeId).state == "canceled"
    reminder = routing_wake_id(ctx.db, item.id)
    assert is_binary(reminder)
    complete(ctx, "holder", second.id)
    assert routing_wake_id(ctx.db, item.id) == reminder
  end

  test "terminal and reopened items do not resurrect waits", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Park waiting work"})
    upstream = create(ctx, {:user, "carla"}, %{title: "Dependency"})
    {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Dependency", upstream.id)
    %{wait: wait} = record_item_wait(ctx, item.id, %{assignment_id: resolver.id})

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, item.id, %{reason: "Paused"})

    assert Wakes.get(ctx.db, wait.wakeId).state == "canceled"
    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, item.id)
    refute get(ctx, item.id).wait.active
    assert is_binary(routing_wake_id(ctx.db, item.id))
    complete(ctx, "holder", resolver.id)
    assert Wakes.get(ctx.db, wait.wakeId).recognition_path == nil
  end

  test "wait resolution addresses current delivery owner and retirement fallback", ctx do
    for retire? <- [false, true] do
      item = create(ctx, {:user, "carla"}, %{title: "Owner changes"})
      upstream = create(ctx, {:user, "carla"}, %{title: "Dependency"})
      {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Dependency", upstream.id)
      %{wait: wait} = record_item_wait(ctx, item.id, %{assignment_id: resolver.id})
      owner = "wait-owner-#{retire?}"
      session(ctx.db, owner, "carla")
      update(ctx, item.id, %{delivery_owner_session_key: owner})
      assert Wakes.get(ctx.db, wait.wakeId).session_key == owner
      if retire?, do: Org.retire(ctx.db, owner, "test:retirement")
      revoke(ctx, resolver.id)
      expected = if retire?, do: Org.personal_session_key("carla"), else: owner
      assert Wakes.get(ctx.db, wait.wakeId).session_key == expected
      assert Wakes.get(ctx.db, wait.wakeId).recognition_path == "reconsideration"
    end
  end

  for resolution <- [:release, :withdraw, :fallback] do
    @resolution resolution
    test "a user-filed item wait follows handoff without silencing either agent until #{@resolution}",
         ctx do
      item = create(ctx, {:user, "carla"}, %{title: "Handoff during a wait"})
      session(ctx.db, "new-owner", "carla")
      upstream = create(ctx, {:user, "carla"}, %{title: "Dependency"})
      {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Dependency", upstream.id)

      target =
        if @resolution == :fallback,
          do: %{condition_kind: "dependency-ready", condition_scope: item.id},
          else: %{assignment_id: resolver.id}

      %{wait: wait} = record_item_wait(ctx, item.id, target)

      assert %{workItem: %{deliveryOwnerSessionKey: "new-owner"}} =
               ctx.handlers["work-item-handoff"].(
                 work_item_call("work-item-handoff", {:user, "carla"}, %{
                   work_item_id: item.id,
                   delivery_owner_session_key: "new-owner",
                   brief: "Coordinate after the dependency clears."
                 })
               )

      assert {:ok, [[card]]} =
               DB.query(
                 ctx.db,
                 "SELECT id FROM assignments WHERE workItemId=?1 AND holderKey='new-owner'",
                 [
                   item.id
                 ]
               )

      # Keep the incoming brief pending. It was created by another principal;
      # the new agent policy suppresses only wakes the holder created.
      # The work-item wait still goes through the real commands.
      assert {:ok, _} =
               DB.query(ctx.db, "UPDATE wakes SET dueAt=?2 WHERE assignmentId=?1", [
                 card,
                 Wakes.no_deadline()
               ])

      {:ok, separate} = disp_assign(ctx, {:user, "carla"}, "holder", "Separate work", item.id)
      assert Wakes.get(ctx.db, wait.wakeId).session_key == "new-owner"
      assert get(ctx, item.id).wait.active
      assert Tightbeam.HolderProd.evidence(ctx.db, card, "new-owner")
      assert Tightbeam.HolderProd.evidence(ctx.db, separate.id, "holder")
      assert slate_wake_id(ctx.db, item.id) == nil

      case @resolution do
        :release ->
          complete(ctx, "holder", resolver.id)

        :withdraw ->
          ctx.handlers["work-item-wait-withdraw"].(
            work_item_call("work-item-wait-withdraw", {:user, "carla"}, %{work_item_id: item.id})
          )

        :fallback ->
          assert {:ok, _} =
                   DB.query(ctx.db, "UPDATE wakes SET dueAt=0 WHERE wakeId=?1", [wait.wakeId])

          assert :ok = Wakes.fire_due(item_wait_scheduler(ctx))

          # The fallback delivers a turn. A holder with a turn waiting is not
          # prodded, so that turn runs before the holder is judged again.
          assert {:ok, turn} = Ledger.claim_next(ctx.db, "new-owner", "item-wait-fallback-test")

          assert :ok =
                   Ledger.finish(ctx.db, turn.seq, "delivered", nil,
                     owner_lease: turn.owner_lease
                   )
      end

      refute get(ctx, item.id).wait.active
      assert Tightbeam.HolderProd.evidence(ctx.db, card, "new-owner")
      assert slate_wake_id(ctx.db, item.id) == nil
    end
  end

  for move <- [:takeover_revoke, :custody_completion, :retirement_sweep, :replacement_revoke],
      waiting? <- [false, true] do
    @move move
    @waiting waiting?
    test "#{@move} raises one coverage alert unless its item waits (wait=#{@waiting})", ctx do
      session(ctx.db, "former-holder", "carla")
      session(ctx.db, "new-owner", "carla")
      item = create(ctx, {:user, "carla"}, %{title: "Item moved during reorganization"})
      upstream = create(ctx, {:user, "carla"}, %{title: "Upstream dependency"})
      {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Dependency", upstream.id)

      wait =
        if @waiting do
          %{wait: wait} = record_item_wait(ctx, item.id, %{assignment_id: resolver.id})
          wait
        end

      {:ok, card} =
        disp_assign(ctx, {:user, "carla"}, "former-holder", "Work in progress", item.id)

      update(ctx, item.id, %{delivery_owner_session_key: "new-owner"})
      assert slate_wake_id(ctx.db, item.id) == nil

      outcome =
        case @move do
          :takeover_revoke ->
            assert %{state: "closed"} =
                     ctx.handlers["revoke-assignment"].(%{
                       verb: "revoke-assignment",
                       principal: {:session, "new-owner"},
                       origin: "agent:new-owner",
                       session_key: "new-owner",
                       params: %{assignment_id: card.id, reason: "Taking over"}
                     })

            "revoked"

          :custody_completion ->
            assert %{assignment: %{state: "closed"}} =
                     complete(ctx, "former-holder", card.id)

            "completed"

          :retirement_sweep ->
            assert %{retired_session_keys: ["former-holder"]} =
                     ctx.handlers["retire"].(%{
                       verb: "retire",
                       principal: {:user, "carla"},
                       origin: "user:carla",
                       session_key: "former-holder",
                       params: %{}
                     })

            "revoked"

          :replacement_revoke ->
            assert %{state: "closed"} = revoke(ctx, card.id)
            "revoked"
        end

      if @waiting do
        assert get(ctx, item.id).wait.active
        assert slate_wake_id(ctx.db, item.id) == nil
        complete(ctx, "holder", resolver.id)

        assert %{session_key: "new-owner", recognition_path: "success"} =
                 Wakes.get(ctx.db, wait.wakeId)

        reminder = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
        assert reminder.session_key == "new-owner"
        assert reminder.due_at > Wakes.get(ctx.db, wait.wakeId).recognition_at
      else
        assert %{session_key: "new-owner", state: "pending", prompt: prompt} =
                 Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))

        assert prompt =~ "Assignment #{card.id} was #{outcome} by "
        assert item_wake_count(ctx.db, item.id) == 1
      end
    end
  end

  test "an agent closing its final card before retirement raises once to its active parent",
       ctx do
    user = "carla"
    item = create(ctx, {:user, user}, %{title: "Unfinished work before retirement"})
    session(ctx.db, "active-parent", user)
    session(ctx.db, "retiring-holder", user)

    assert {:ok, _} =
             DB.query(
               ctx.db,
               "UPDATE sessions SET spawnedBy='active-parent' WHERE sessionKey='retiring-holder'"
             )

    {:ok, assignment} = disp_assign(ctx, {:user, user}, "retiring-holder", "Last card", item.id)

    assert %{assignment: %{outcome: "completed"}} =
             complete(ctx, "retiring-holder", assignment.id)

    alert = slate_wake_id(ctx.db, item.id)
    assert %{session_key: "active-parent", prompt: prompt} = Wakes.get(ctx.db, alert)
    assert prompt =~ "Assignment #{assignment.id} was completed by session:retiring-holder."

    assert %{state: "retired"} = Org.retire(ctx.db, "retiring-holder", "test:retirement")
    assert slate_wake_id(ctx.db, item.id) == alert
  end

  test "item owner and delivery owner can record waits; open assignments retain their own waits",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Wait authority"})

    params = %{
      work_item_id: item.id,
      condition_kind: "assignment-landed",
      condition_scope: item.id,
      after_ms: 60_000,
      wait_reason: "Waiting for landing"
    }

    handler = ctx.handlers["work-item-wait"]

    assert %{code: "not_authorized"} =
             handler.(work_item_call("work-item-wait", {:session, "dsession"}, params))

    update(ctx, item.id, %{delivery_owner_session_key: "dsession"})

    assert %{wait: %{active: true}} =
             handler.(work_item_call("work-item-wait", {:session, "dsession"}, params))

    {:ok, _assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "Active work", item.id)

    assert %{code: "assignments_open"} =
             handler.(work_item_call("work-item-wait", {:user, "carla"}, params))

    assert get(ctx, item.id).wait.active
  end

  test "a compact item dependency keeps its trigger and settles with compact writes off", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Waiting for an assignment"})
    upstream = create(ctx, {:user, "carla"}, %{title: "Upstream work"})
    {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Dependency", upstream.id)
    sentinel = Wakes.no_deadline()
    Application.put_env(:tightbeam, :compact_wake_writes, true)

    assert %{wait: %{active: true, wakeId: wake_id}} =
             record_item_wait(ctx, item.id, %{assignment_id: resolver.id})

    assert {:ok, [[^sentinel, nil, "dependency", "assignment", resolver_id]]} =
             DB.query(
               ctx.db,
               """
               SELECT w.dueAt,w.waitMode,t.waitMode,t.resolverKind,t.resolverId
               FROM wakes w JOIN wake_triggers t USING(wakeId) WHERE w.wakeId=?1
               """,
               [wake_id]
             )

    assert resolver_id == resolver.id
    Application.put_env(:tightbeam, :compact_wake_writes, false)

    for item_waits? <- [false, true], wait_links? <- [false, true] do
      Application.put_env(:tightbeam, :work_item_waits_enabled, item_waits?)
      Application.put_env(:tightbeam, :wait_links_enabled, wait_links?)
      result = get(ctx, item.id)

      if item_waits? do
        assert %{wait: %{active: true, wakeId: ^wake_id} = wait} = result
        assert Map.has_key?(wait, :waitOn) == wait_links?
      else
        refute Map.has_key?(result, :wait)
      end
    end

    assert %{assignment: %{outcome: "completed"}} = complete(ctx, "holder", resolver.id)

    assert %{wait: %{active: false, wakeId: ^wake_id, recognitionPath: "success"}} =
             get(ctx, item.id)

    assert {:ok, [[nil, "success"]]} =
             DB.query(
               ctx.db,
               """
               SELECT w.recognitionPath,t.recognitionPath FROM wakes w
               JOIN wake_triggers t USING(wakeId) WHERE w.wakeId=?1
               """,
               [wake_id]
             )
  end

  test "invalid declarations refuse without quieting the current reminder", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Keep reminder"})
    original = routing_wake_id(ctx.db, item.id)

    assert %{code: "invalid_resolver"} =
             record_item_wait(ctx, item.id, %{assignment_id: "missing"})

    assert %{code: "invalid_wait_target"} =
             record_item_wait(ctx, item.id, %{
               condition_kind: " ",
               condition_scope: "scope"
             })

    assert %{code: "missing_reason"} =
             record_item_wait(ctx, item.id, %{assignment_id: "missing", wait_reason: " "})

    assert %{code: "invalid_fallback"} =
             record_item_wait(ctx, item.id, %{assignment_id: "missing", after_ms: 0})

    assert routing_wake_id(ctx.db, item.id) == original
    assert Wakes.get(ctx.db, original).state == "pending"
    assert get(ctx, item.id).wait == nil
  end

  test "already completed dependency resumes reminders immediately", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Already ready"})
    upstream = create(ctx, {:user, "carla"}, %{title: "Dependency"})
    {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Dependency", upstream.id)
    complete(ctx, "holder", resolver.id)

    assert %{wait: %{active: false, recognitionPath: "success"}} =
             record_item_wait(ctx, item.id, %{assignment_id: resolver.id})

    assert is_binary(routing_wake_id(ctx.db, item.id))
  end

  defp record_item_wait(ctx, id, target) do
    ctx.handlers["work-item-wait"].(
      work_item_call(
        "work-item-wait",
        {:user, "carla"},
        Map.merge(
          %{
            work_item_id: id,
            after_ms: if(target[:condition_kind], do: 10_800_000),
            wait_reason: "Waiting for upstream work"
          },
          target
        )
      )
    )
  end

  test "unannounced events are accepted with the ordinary producer warning and require a fallback",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Agent event"})

    assert %{code: "invalid_fallback"} =
             record_item_wait(ctx, item.id, %{
               condition_kind: "release-live",
               condition_scope: "next-release",
               after_ms: nil
             })

    assert %{wait: %{active: true}, warnings: [%{code: "no-live-producer", kind: "release-live"}]} =
             record_item_wait(ctx, item.id, %{
               condition_kind: "release-live",
               condition_scope: "next-release"
             })
  end

  test "record targets have no deadline by default and accept fallback durations", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Record lifetime"})
    upstream = create(ctx, {:user, "carla"}, %{title: "Dependency"})
    {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Dependency", upstream.id)
    %{wait: wait} = record_item_wait(ctx, item.id, %{assignment_id: resolver.id, after_ms: nil})
    assert wait.dueAt == nil
    assert wait.active

    scheduler = item_wait_scheduler(ctx)
    assert :ok = Wakes.fire_due(scheduler)
    assert get(ctx, item.id).wait.active
    assert Wakes.get(ctx.db, wait.wakeId).recognition_path == nil

    ctx.handlers["work-item-wait-withdraw"].(
      work_item_call("work-item-wait-withdraw", {:user, "carla"}, %{work_item_id: item.id})
    )

    %{wait: timed} =
      record_item_wait(ctx, item.id, %{assignment_id: resolver.id, after_ms: 10_800_000})

    assert is_integer(timed.dueAt)
    assert timed.active
    assert get(ctx, item.id).wait.wakeId == timed.wakeId

    complete(ctx, "holder", resolver.id)
    refute get(ctx, item.id).wait.active
  end

  test "ordinary existing schema gains item waits without rewriting elected rules", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Existing item"})
    reminder = routing_wake_id(ctx.db, item.id)
    rule_path = Path.join(ctx.law_base, "identity/rules/row-reaction-work-items.toml")
    rules = File.read!(rule_path)
    # Boot the release predecessor without either additive wait table. Keep
    # the installed rule bytes and the preexisting work, wake and reaction rows.
    assert {:ok, _} = DB.query(ctx.db, "DROP TABLE work_item_wait_handoff_cards")
    assert {:ok, _} = DB.query(ctx.db, "DROP TABLE work_item_waits")
    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)
    assert File.read!(rule_path) == rules
    assert routing_wake_id(ctx.db, item.id) == reminder

    session(ctx.db, "upgraded-owner", "carla")
    update(ctx, item.id, %{delivery_owner_session_key: "upgraded-owner"})

    assert %{session_key: "upgraded-owner"} =
             Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))

    assert %{wait: %{active: true}} =
             record_item_wait(ctx, item.id, %{
               condition_kind: "agreed-event",
               condition_scope: "upstream"
             })

    assert Wakes.get(ctx.db, reminder).state == "canceled"
    assert File.read!(rule_path) == rules
  end

  test "unchanged customized reminder rules respect item waits and resume their interval", ctx do
    rule_path = Path.join(ctx.law_base, "identity/rules/row-reaction-work-items.toml")
    File.write!(rule_path, File.read!(rule_path) |> String.replace("86400000", "7000"))
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    item = create(ctx, {:user, "carla"}, %{title: "Custom reminder"})
    upstream = create(ctx, {:user, "carla"}, %{title: "Dependency"})
    {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Dependency", upstream.id)
    %{wait: wait} = record_item_wait(ctx, item.id, %{assignment_id: resolver.id, after_ms: nil})
    {:ok, assignment} = disp_assign(ctx, {:user, "carla"}, "holder", "Local work", item.id)
    complete(ctx, "holder", assignment.id)
    assert slate_wake_id(ctx.db, item.id) == nil
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert slate_wake_id(ctx.db, item.id) == nil
    complete(ctx, "holder", resolver.id)
    wake = Wakes.get(ctx.db, wait.wakeId)
    reminder = Wakes.get(ctx.db, slate_wake_id(ctx.db, item.id))
    assert reminder.due_at >= wake.recognition_at + 7000
    assert reminder.due_at < wake.recognition_at + 20_000
  end

  test "fact wait recognizes an existing occurrence and a future matching fact", ctx do
    scheduler = item_wait_scheduler(ctx)

    for historical? <- [true, false] do
      item = create(ctx, {:user, "carla"}, %{title: "Event dependency"})
      scope = item.id

      if historical?,
        do:
          Tightbeam.ConditionFacts.file(ctx.db, scheduler, %{
            kind: "assignment-landed",
            scope: scope,
            origin: "process:tightbeam"
          })

      %{wait: wait} =
        record_item_wait(ctx, item.id, %{
          condition_kind: "assignment-landed",
          condition_scope: scope
        })

      if historical? do
        refute wait.active
      else
        assert wait.active

        Tightbeam.ConditionFacts.file(ctx.db, scheduler, %{
          kind: "assignment-landed",
          scope: "other",
          origin: "process:tightbeam"
        })

        assert get(ctx, item.id).wait.active

        Tightbeam.ConditionFacts.file(ctx.db, scheduler, %{
          kind: "assignment-landed",
          scope: scope,
          origin: "process:tightbeam"
        })
      end

      assert get(ctx, item.id).wait.recognitionPath == "success"
      refute get(ctx, item.id).wait.active
    end
  end

  test "fallback survives scheduler restart and emits one continuation then normal reminder",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Missing event"})

    %{wait: wait} =
      record_item_wait(ctx, item.id, %{
        condition_kind: "assignment-landed",
        condition_scope: item.id
      })

    assert :ok = Tightbeam.Schema.ensure_all(ctx.db)
    assert get(ctx, item.id).wait.active
    scheduler = item_wait_scheduler(ctx)
    DB.query(ctx.db, "UPDATE wakes SET dueAt=1 WHERE wakeId=?1", [wait.wakeId])
    assert :ok = Wakes.fire_due(scheduler)
    assert :ok = Wakes.fire_due(scheduler)
    assert Wakes.get(ctx.db, wait.wakeId).recognition_path == "fallback"
    assert get(ctx, item.id).wait.recognitionPath == "fallback"
    assert is_map(get(ctx, item.id).wait.recognitionEvidence)
    refute get(ctx, item.id).wait.active
    reminder = routing_wake_id(ctx.db, item.id)
    assert is_binary(reminder)
    assert Wakes.get(ctx.db, reminder).state == "pending"
    # A restart replays neither recognition nor delivery.
    stop_supervised!(scheduler)
    scheduler = item_wait_scheduler(ctx)
    assert :ok = Wakes.fire_due(scheduler)
    assert routing_wake_id(ctx.db, item.id) == reminder

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               """
               SELECT COUNT(*) FROM turns t WHERE t.wakeId=?1 OR t.wakeId IN (
                 SELECT b.deliveryWakeId FROM notice_batch_members m JOIN notice_batches b ON b.batchId=m.batchId
                 WHERE m.sourceWakeId=?1 AND b.state='delivered')
               """,
               [wait.wakeId]
             )

    deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, reminder))
    next_reminder = routing_wake_id(ctx.db, item.id)
    assert next_reminder != reminder
    assert Wakes.get(ctx.db, next_reminder).state == "pending"
  end

  test "decision withdrawal and supersession wake for reconsideration", ctx do
    for terminal <- [:withdrawn, :superseded] do
      item = create(ctx, {:user, "carla"}, %{title: "Decision dependency"})

      request =
        Tightbeam.Escalation.operator_ask(ctx.db, %{
          principal: {:session, "holder"},
          session_key: "holder",
          origin: "agent:holder",
          params:
            Tightbeam.TestSupport.OperatorAskFixture.link(ctx.db, "holder", %{
              question: "Choose an outcome",
              options: [%{label: "proceed"}, %{label: "stop"}]
            })
        })

      %{wait: wait} = record_item_wait(ctx, item.id, %{decision_request_id: request.id})

      if terminal == :withdrawn do
        Tightbeam.Escalation.operator_withdraw(ctx.db, %{
          principal: {:session, "holder"},
          origin: "agent:holder",
          params: %{request: request.id, reason: "Question no longer applies"}
        })
      else
        Tightbeam.Escalation.operator_ask(ctx.db, %{
          principal: {:session, "holder"},
          session_key: "holder",
          origin: "agent:holder",
          params:
            Tightbeam.TestSupport.OperatorAskFixture.link(ctx.db, "holder", %{
              question: "Replacement question",
              options: [%{label: "proceed"}, %{label: "stop"}],
              supersedes: request.id
            })
        })
      end

      assert Wakes.get(ctx.db, wait.wakeId).recognition_path == "reconsideration"
      refute get(ctx, item.id).wait.active
    end
  end

  for terminal <- [:answer, :return] do
    @terminal terminal
    test "agent decision #{@terminal} releases one item continuation and restores reminders",
         ctx do
      item = create(ctx, {:user, "carla"}, %{title: "Decision wait"})

      request =
        Tightbeam.Escalation.ask(ctx.db, %{
          verb: "ask",
          principal: {:session, "holder"},
          origin: "agent:holder",
          session_key: Org.personal_session_key("carla"),
          params: %{question: "Which result?"}
        })

      %{wait: wait} = record_item_wait(ctx, item.id, %{decision_request_id: request.id})

      call = %{
        verb: to_string(@terminal),
        principal: {:session, "holder"},
        origin: "agent:holder",
        params: %{request: request.id, reason: "Needs context", answer: "Proceed"}
      }

      result = ctx.handlers[to_string(@terminal)].(call)
      expected = if @terminal == :answer, do: "success", else: "reconsideration"
      assert result.status == if(@terminal == :answer, do: "answered", else: "returned")
      # Recognition is caused by the write, before any scheduler/deadline pass.
      assert Wakes.get(ctx.db, wait.wakeId).recognition_path == expected
      assert get(ctx, item.id).wait.recognitionDisposition == result.status
      refute get(ctx, item.id).wait.active
      reminder = routing_wake_id(ctx.db, item.id)
      assert is_binary(reminder)
      recognized_at = Wakes.get(ctx.db, wait.wakeId).recognition_at
      assert ctx.handlers[to_string(@terminal)].(call).status == result.status
      assert Wakes.get(ctx.db, wait.wakeId).recognition_at == recognized_at
      scheduler = item_wait_scheduler(ctx)
      assert :ok = Wakes.fire_due(scheduler)
      stop_supervised!(scheduler)
      scheduler = item_wait_scheduler(ctx)
      assert :ok = Wakes.fire_due(scheduler)
      assert routing_wake_id(ctx.db, item.id) == reminder

      assert {:ok, [[1]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT COUNT(*) FROM turns t WHERE t.wakeId=?1 OR t.wakeId IN (
                   SELECT b.deliveryWakeId FROM notice_batch_members m JOIN notice_batches b ON b.batchId=m.batchId
                   WHERE m.sourceWakeId=?1 AND b.state='delivered')
                 """,
                 [wait.wakeId]
               )

      deliver_bracket_wake(ctx.db, Wakes.get(ctx.db, reminder))
      next_reminder = routing_wake_id(ctx.db, item.id)
      assert next_reminder != reminder
      assert Wakes.get(ctx.db, next_reminder).state == "pending"
    end
  end

  test "agent withdrawal and retirement withdrawal both recognize item waits", ctx do
    for terminal <- [:withdraw, :retirement] do
      item = create(ctx, {:user, "carla"}, %{title: "Decision withdrawal"})

      request =
        Tightbeam.Escalation.ask(ctx.db, %{
          verb: "ask",
          principal: {:session, "holder"},
          origin: "agent:holder",
          session_key: Org.personal_session_key("carla"),
          params: %{question: "Which result?"}
        })

      %{wait: wait} = record_item_wait(ctx, item.id, %{decision_request_id: request.id})

      if terminal == :withdraw do
        assert %{status: "withdrawn"} =
                 Tightbeam.Escalation.withdraw(ctx.db, %{
                   principal: {:session, "holder"},
                   origin: "agent:holder",
                   params: %{request: request.id, reason: "No longer needed"}
                 })
      else
        assert :ok = Tightbeam.Escalation.withdraw_for_retired(ctx.db, "holder")
      end

      assert Wakes.get(ctx.db, wait.wakeId).recognition_path == "reconsideration"
      assert get(ctx, item.id).wait.recognitionDisposition == "withdrawn"
      refute get(ctx, item.id).wait.active
      assert is_binary(routing_wake_id(ctx.db, item.id))
    end
  end

  test "retirement and boot recovery recognize revoked assignment item waits", ctx do
    for recovery? <- [false, true] do
      holder = "retiring-resolver-#{recovery?}"
      session(ctx.db, holder, "carla")
      item = create(ctx, {:user, "carla"}, %{title: "Wait for retiring resolver"})
      upstream = create(ctx, {:user, "carla"}, %{title: "Dependency"})
      {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, holder, "Dependency", upstream.id)
      %{wait: wait} = record_item_wait(ctx, item.id, %{assignment_id: resolver.id})

      if recovery? do
        Org.retire(ctx.db, holder, "user:carla")
        assert :ok = Tightbeam.Supervision.close_retired_holder_assignments(ctx.db)
      else
        result =
          ctx.handlers["retire"].(%{
            origin: "user:carla",
            principal: {:user, "carla"},
            session_key: holder,
            params: %{}
          })

        assert holder in result.retired_session_keys
      end

      assert get(ctx, item.id).wait.recognitionDisposition == "revoked"
      assert Wakes.get(ctx.db, wait.wakeId).recognition_path == "reconsideration"
      refute get(ctx, item.id).wait.active
      assert is_binary(routing_wake_id(ctx.db, item.id))
    end
  end

  test "statute ruling waiver consumption and withdrawal paths recognize item waits", ctx do
    for terminal <- [:rule, :consume_inline, :waive, :withdraw, :recovery] do
      item = create(ctx, {:user, "carla"}, %{title: "Statute dependency"})

      call = %{
        verb: "attest",
        origin: "agent:holder",
        principal: {:session, "holder"},
        session_key: nil,
        params: %{assignment_id: "dependency-#{terminal}", kind: "completion"}
      }

      statute = %{name: "wait-review-#{terminal}", text: "Owner review"}

      assert {:decision_pending, id} =
               Tightbeam.Escalation.escalate(ctx.db, call, statute, %{
                 question: "Allow the action?",
                 options: nil
               })

      %{wait: wait} = record_item_wait(ctx, item.id, %{decision_request_id: id})

      case terminal do
        kind when kind in [:rule, :consume_inline] ->
          Tightbeam.Escalation.rule(
            ctx.db,
            %{
              origin: "user:carla",
              principal: {:user, "carla"},
              params: %{request_id: id, decision: "allow"}
            },
            authorized: true
          )

        :waive ->
          Tightbeam.Escalation.waive(
            ctx.db,
            %{origin: "user:carla", principal: {:user, "carla"}, params: %{request_id: id}},
            authorized: true
          )

        :withdraw ->
          Tightbeam.Escalation.withdraw(ctx.db, %{
            origin: "user:carla",
            principal: {:user, "carla"},
            params: %{request_id: id, reason: "No longer needed"}
          })

        :recovery ->
          Tightbeam.Escalation.withdraw_episodes(ctx.db, [id], statute.name)
      end

      expected =
        if terminal in [:rule, :consume_inline, :waive], do: "success", else: "reconsideration"

      assert Wakes.get(ctx.db, wait.wakeId).recognition_path == expected,
             "terminal path #{terminal}"

      refute get(ctx, item.id).wait.active
      assert is_binary(routing_wake_id(ctx.db, item.id))

      if terminal in [:rule, :consume_inline] do
        if terminal == :consume_inline do
          assert {:ok, true} =
                   DB.transaction(ctx.db, fn txn ->
                     Tightbeam.Escalation.consume_in_txn(txn, id, "memento-set", "user:carla")
                   end)
        else
          assert Tightbeam.Escalation.consume(ctx.db, id)
        end

        # Consumption follows ruling: suppression has already ended before either path.
        refute get(ctx, item.id).wait.active
        %{wait: consumed} = record_item_wait(ctx, item.id, %{decision_request_id: id})
        assert consumed.recognitionPath == "success"
        assert consumed.recognitionDisposition == "consumed"
        refute consumed.active
      end
    end
  end

  test "operator ruling and historical surrendered assignment are recognized", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Operator dependency"})

    request =
      Tightbeam.Escalation.operator_ask(ctx.db, %{
        principal: {:session, "holder"},
        session_key: "holder",
        origin: "agent:holder",
        params:
          Tightbeam.TestSupport.OperatorAskFixture.link(ctx.db, "holder", %{
            question: "Choose",
            options: [%{label: "proceed"}, %{label: "stop"}]
          })
      })

    %{wait: wait} = record_item_wait(ctx, item.id, %{decision_request_id: request.id})

    assert %{status: "ruled"} =
             Tightbeam.Escalation.operator_rule(ctx.db, %{
               principal: {:user, "carla"},
               origin: "user:carla",
               params: %{request: request.id, decision: "proceed"}
             })

    assert get(ctx, item.id).wait.recognitionDisposition == "ruled"
    assert Wakes.get(ctx.db, wait.wakeId).recognition_path == "success"
    refute get(ctx, item.id).wait.active

    upstream = create(ctx, {:user, "carla"}, %{title: "Legacy dependency"})
    {:ok, resolver} = disp_assign(ctx, {:user, "carla"}, "holder", "Legacy", upstream.id)
    complete(ctx, "holder", resolver.id)
    # Current writers never create surrendered; retain admission for stored history.
    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE assignments SET outcome='surrendered' WHERE id=?1", [
               resolver.id
             ])

    %{wait: historical} = record_item_wait(ctx, item.id, %{assignment_id: resolver.id})
    assert historical.recognitionPath == "reconsideration"
    assert historical.recognitionDisposition == "surrendered"
    refute historical.active
  end

  defp item_wait_scheduler(ctx) do
    name = :"item_wait_scheduler_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {Wakes,
         name: name,
         db: ctx.db,
         tick_ms: 60_000,
         deliver: fn wake ->
           Gateway.deliver_prompt(wake.session_key, wake.origin, wake.prompt,
             db: ctx.db,
             wake_id: wake.wake_id,
             sender: wake.origin,
             target_gate: wake,
             conn_registry: ConnRegistry,
             lane_manager: Tightbeam.LaneManager
           )
         end,
         delivery_opts: [conn_registry: ConnRegistry, lane_manager: Tightbeam.LaneManager]},
        id: name
      )
    )

    name
  end

  ## Helpers ----------------------------------------------------------------

  test "work-item state capture remains off by default", ctx do
    refute Tightbeam.FeatureFlags.read(:row_reaction_work_item_state_capture)
    item = create(ctx, {:user, "carla"}, %{title: "Uncaptured direct state"})

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, [["iceboxed"]]} =
             DB.query(ctx.db, "SELECT state FROM work_items WHERE id=?1", [item.id])

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM sqlite_temp_master WHERE name='capture_work_item_state'"
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.workItemId')=?1 AND json_extract(event,'$.source.kind')='row_capture'",
               [item.id]
             )
  end

  test "only installed occurrence selectors stage their opted-in writes", ctx do
    alias Tightbeam.DB.CaptureStage
    enable_insert_capture(ctx)
    retain_test_captures(ctx, "work_item_state_change")

    item = create(ctx, {:user, "carla"}, %{title: "Selectively captured edit"})
    {:ok, card} = disp_assign(ctx, {:user, "carla"}, "holder", "Unsubscribed state", nil)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               raw_assignment_close(txn, card.id)

               assert [[_, "work_item.state", id, "open", "iceboxed", nil]] =
                        CaptureStage.rows_in_txn(txn)

               assert id == item.id
               :ok
             end)

    assert insert_events(ctx.db, item.id) == []
    assert assignment_capture_events(ctx.db, card.id) == []
    assert {:ok, [["closed"]]} =
             DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [card.id])
  end

  test "current-state startup and commit signals share one work-item receipt", ctx do
    File.write!(Path.join(ctx.law_base, "identity/rules/current-state-item.toml"), """
    [[reaction]]
    name = "current-state-item"
    family = "current-state-item"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_current_state", "work_item_filed_or_modified"]
    when = { op = "eq", args = [{ ref = "facts.work_item.title" }, "Owed"] }

    [[reaction.effects]]
    slot = "notice"
    kind = "notice"
    when = true
    value = { wake_id = "w_rails_current_state_item", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "Subject eligible", due_at = 4102444800000, on_unavailable = "schedule" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    item = create(ctx, {:user, "carla"}, %{title: "Not owed"})
    kind = "work_item_current_state"
    wake_id = "w_rails_current_state_item"

    assert :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert {:ok, :ok} = Tightbeam.RowReactions.recheck_current_state(ctx.db, kind, item.id)
    assert Wakes.get(ctx.db, wake_id) == nil
    assert current_state_actions(ctx.db, kind, item.id) == []

    # The scheduler is absent for this committed write. Startup must find it.
    assert %{title: "Owed"} = update(ctx, item.id, %{title: "Owed"})
    assert Wakes.get(ctx.db, wake_id) == nil
    start_supervised!({Wakes, db: ctx.db, deliver: fn _ -> :ok end})
    assert Wakes.get(ctx.db, wake_id).state == "pending"
    assert [[action_id, "pending"]] = current_state_actions(ctx.db, kind, item.id)

    assert :ok = stop_supervised(Wakes)
    scheduler = start_supervised!({Wakes, db: ctx.db, deliver: fn _ -> :ok end})
    assert [[^action_id, "pending"]] = current_state_actions(ctx.db, kind, item.id)

    other = create(ctx, {:user, "carla"}, %{title: "Rollback fixture"})

    assert {:error, %RuntimeError{}} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET title='Owed' WHERE id=?1", [other.id])

               Tightbeam.Firehose.Publisher.maybe_accepted_in_txn(
                 txn,
                 work_item_call("work-item-update", {:user, "carla"}, %{work_item_id: other.id}),
                 %{id: other.id}
               )

               raise "roll back source"
             end)

    :sys.get_state(scheduler)
    assert get(ctx, other.id).workItem.title == "Rollback fixture"
    assert current_state_actions(ctx.db, kind, other.id) == []

    assert %{title: "Withdrawn"} = update(ctx, item.id, %{title: "Withdrawn"})
    :sys.get_state(scheduler)
    assert Wakes.get(ctx.db, wake_id).state == "canceled"
    assert [[^action_id, "canceled"]] = current_state_actions(ctx.db, kind, item.id)

    assert %{title: "Owed"} = update(ctx, item.id, %{title: "Owed"})
    :sys.get_state(scheduler)
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert Wakes.get(ctx.db, wake_id).state == "canceled"
    assert [[^action_id, "canceled"]] = current_state_actions(ctx.db, kind, item.id)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT count(*) FROM row_reaction_actions WHERE family='current-state-item'")
  end

  @tag persistent_db: true
  test "current-state recovery resumes only the prior-reader hold after the owning rule loads", ctx do
    legacy_error = "no function clause matching in Tightbeam.RowReactions.Snapshot.current/3"
    unrelated_error = "reaction identity collision: unresolved owner"
    rule_path = Path.join(ctx.law_base, "identity/rules/prior-reader.toml")
    reload = fn -> Rules.load!(ctx.law_base, Map.keys(ctx.handlers)) end
    item = create(ctx, {:user, "carla"}, %{title: "Owed"})

    Wakes.schedule(ctx.db, %{
      wake_id: "w_prior_reader_settled",
      session_key: "holder",
      owner_user_id: "carla",
      origin: "process:tightbeam",
      prompt: "Prior receipt target",
      due_at: 4_102_444_800_000,
      sender_scheduled: true
    })

    notices =
      for slot <- ~w(notice unrelated withdraw) do
        eligible =
          if slot == "withdraw",
            do: ~s({ op = "eq", args = [{ ref = "facts.work_item.title" }, "Owed"] }),
            else: "true"

        """
        [[reaction.effects]]
        slot = "#{slot}"
        kind = "notice"
        when = #{eligible}
        value = { wake_id = "w_prior_reader_#{slot}", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "Prior reader fixture", due_at = 4102444800000, on_unavailable = "schedule" }
        """
      end

    rule = """
    [[reaction]]
    name = "prior-reader"
    family = "prior-reader"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_current_state"]
    when = true

    [[reaction.effects]]
    slot = "prior"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_prior_reader_settled" }

    #{Enum.join(notices)}
    """

    File.write!(rule_path, rule)
    reload.()
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    actions = fn ->
      {:ok, rows} =
        DB.query(ctx.db, """
        SELECT slot,id,status,plan,result,lastError FROM row_reaction_actions
        WHERE family='prior-reader' ORDER BY slot
        """)

      Map.new(rows, fn [slot | action] -> {slot, action} end)
    end

    %{
      "notice" => [notice_id, "pending", notice_plan, notice_result, nil],
      "prior" => [_, "accepted", _, _, nil] = prior,
      "unrelated" => [unrelated_id, "pending", unrelated_plan, unrelated_result, nil],
      "withdraw" => [withdraw_id, "pending", _, withdraw_result, nil]
    } = actions.()

    # Persist the same statuses and diagnostic the old reader wrote on rollback.
    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               for {id, error} <- [
                     {notice_id, legacy_error},
                     {withdraw_id, legacy_error},
                     {unrelated_id, unrelated_error}
                   ] do
                 Txn.q(txn, "UPDATE row_reaction_actions SET status='held',lastError=?2 WHERE id=?1", [
                   id,
                   error
                 ])
               end

               :ok
             end)

    held = actions.()
    File.rm!(rule_path)
    reload.()
    stop_supervised!(DB)
    start_supervised!({DB, ctx.db_opts})
    :ok = Tightbeam.Schema.ensure_all(ctx.db)
    start_supervised!({Wakes, db: ctx.db, deliver: fn _ -> :ok end})
    assert actions.() == held
    wake_id = "w_prior_reader_notice"
    assert Wakes.get(ctx.db, wake_id).state == "pending"
    assert {:ok, :held} = DB.transaction(ctx.db, &Tightbeam.RowReactions.prepare_in_txn(&1, wake_id))
    assert %{title: "No longer owed"} = update(ctx, item.id, %{title: "No longer owed"})
    stop_supervised!(Wakes)
    assert actions.() == held

    competing_owner = """
    [[reaction]]
    name = "competing-prior-reader"
    family = "prior-reader"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_current_state"]
    when = true

    #{hd(notices)}
    """

    File.write!(rule_path, rule <> competing_owner)
    reload.()
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert actions.()["notice"] == held["notice"]
    assert Wakes.get(ctx.db, wake_id).state == "pending"

    File.write!(rule_path, rule)
    reload.()
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert %{
             "notice" => [^notice_id, "pending", ^notice_plan, ^notice_result, nil],
             "prior" => ^prior,
             "unrelated" => [^unrelated_id, "held", ^unrelated_plan, ^unrelated_result, ^unrelated_error],
             "withdraw" => [^withdraw_id, "canceled", _, ^withdraw_result, nil]
           } = recovered = actions.()

    assert Wakes.get(ctx.db, "w_prior_reader_withdraw").state == "canceled"
    assert {:ok, :ready} = DB.transaction(ctx.db, &Tightbeam.RowReactions.prepare_in_txn(&1, wake_id))
    assert {:ok, _} = DB.query(ctx.db, "UPDATE wakes SET dueAt=1 WHERE wakeId=?1", [wake_id])
    _ = NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1_000)
    assert [%{delivery_wake_id: carrier}] = NoticeBatcher.source_refs(ctx.db, wake_id)
    assert Wakes.get(ctx.db, wake_id).state == "fired"

    for _ <- 1..2 do
      assert :ok = Tightbeam.RowReactions.recover(ctx.db)
      _ = NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1_000)
    end

    assert %{"notice" => [^notice_id, "accepted", ^notice_plan, receipt, nil]} = settled = actions.()
    assert JSON.decode!(receipt)["wake_id"] == wake_id
    assert Map.delete(settled, "notice") == Map.delete(recovered, "notice")
    assert [%{delivery_wake_id: ^carrier}] = NoticeBatcher.source_refs(ctx.db, wake_id)
    assert {:ok, [[1]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [carrier])
  end

  test "assignment current state elects once on canonical close across reopens", ctx do
    wake_id = "w_assignment_current_state_target"

    Wakes.schedule(ctx.db, %{
      wake_id: wake_id,
      session_key: "holder",
      owner_user_id: "carla",
      origin: "process:tightbeam",
      prompt: "Cancel when the assignment closes",
      due_at: 4_102_444_800_000,
      sender_scheduled: true
    })

    File.write!(Path.join(ctx.law_base, "identity/rules/current-state-assignment.toml"), """
    [[reaction]]
    name = "current-state-assignment"
    family = "current-state-assignment"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["assignment_current_state"]
    when = { op = "eq", args = [{ ref = "facts.assignment.state" }, "closed"] }

    [[reaction.effects]]
    slot = "cancel"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_assignment_current_state_target" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    {:ok, card} = disp_assign(ctx, {:user, "carla"}, "holder", "Current state card", nil)
    kind = "assignment_current_state"
    scheduler = start_supervised!({Wakes, db: ctx.db, deliver: fn _ -> :ok end})
    assert current_state_actions(ctx.db, kind, card.id) == []

    assert %{assignment: %{outcome: "completed"}} = complete(ctx, "holder", card.id)
    :sys.get_state(scheduler)
    assert [[action_id, "accepted"]] = current_state_actions(ctx.db, kind, card.id)
    assert Wakes.get(ctx.db, wake_id).state == "canceled"

    assert %{state: "open"} =
             Assignments.__handle__(
               ctx.db,
               "reopen-assignment",
               work_item_call("reopen-assignment", {:user, "carla"}, %{
                 assignment_id: card.id,
                 reason: "Resume fixture work"
               })
             )
    assert %{assignment: %{outcome: "completed"}} = complete(ctx, "holder", card.id)
    :sys.get_state(scheduler)
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert [[^action_id, "accepted"]] = current_state_actions(ctx.db, kind, card.id)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT count(*) FROM wake_cancellations WHERE wakeId=?1", [wake_id])
  end

  for path <- [:handoff, :holder_custody, :opener_custody] do
    @current_state_assignment_path path
    test "assignment current-state signal fires on #{path} without startup recovery", ctx do
      field =
        if @current_state_assignment_path == :opener_custody,
          do: "currentOpenerSessionKey",
          else: "holderKey"

      File.write!(Path.join(ctx.law_base, "identity/rules/current-state-owner.toml"), """
      [[reaction]]
      name = "current-state-owner"
      family = "current-state-owner"
      policy_context = "organization"
      archetypes = ["*"]
      events = ["assignment_current_state"]
      when = { op = "eq", args = [{ ref = "facts.assignment.#{field}" }, "eligible-owner"] }

      [[reaction.effects]]
      slot = "cancel"
      kind = "cancel_notice"
      when = true
      value = { wake_id = "w_assignment_owner_signal" }
      """)

      Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
      session(ctx.db, "eligible-owner", "carla")
      wake_id = "w_assignment_owner_signal"

      Wakes.schedule(ctx.db, %{
        wake_id: wake_id,
        session_key: "eligible-owner",
        owner_user_id: "carla",
        origin: "process:tightbeam",
        prompt: "Wait for eligible holder",
        due_at: 4_102_444_800_000,
        sender_scheduled: true
      })

      scheduler = start_supervised!({Wakes, db: ctx.db, deliver: fn _ -> :ok end})
      kind = "assignment_current_state"

      id =
        case @current_state_assignment_path do
          :handoff ->
            item = create(ctx, {:user, "carla"}, %{title: "Handoff opens a coordination card"})

            assert %{created: false, workItem: %{deliveryOwnerSessionKey: "eligible-owner"}} =
                     ctx.handlers["work-item-handoff"].(
                       work_item_call("work-item-handoff", {:user, "carla"}, %{
                         work_item_id: item.id,
                         delivery_owner_session_key: "eligible-owner",
                         brief: "Coordinate the work."
                       })
                     )

            assert {:ok, [[id]]} =
                     DB.query(ctx.db, "SELECT id FROM assignments WHERE workItemId=?1", [item.id])

            id

          path when path in [:holder_custody, :opener_custody] ->
            {opener, source} =
              case path do
                :holder_custody ->
                  {{:user, "carla"}, "holder"}

                :opener_custody ->
                  session(ctx.db, "original-opener", "carla")
                  {{:session, "original-opener"}, "original-opener"}
              end

            {:ok, card} = disp_assign(ctx, opener, "holder", "Transfer custody", nil)
            :sys.get_state(scheduler)
            assert current_state_actions(ctx.db, kind, card.id) == []

            call =
              work_item_call("session-custody-transfer", {:user, "carla"}, %{
                from_session_key: source,
                to_session_key: "eligible-owner",
                idempotency_key: "assignment-current-state-custody"
              })

            result = ctx.handlers["session-custody-transfer"].(call)
            assert %{"eventId" => _} = result
            assert ctx.handlers["session-custody-transfer"].(call) == result
            card.id
        end

      :sys.get_state(scheduler)
      assert [[action_id, "accepted"]] = current_state_actions(ctx.db, kind, id)
      assert Wakes.get(ctx.db, wake_id).state == "canceled"

      assert :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert [[^action_id, "accepted"]] = current_state_actions(ctx.db, kind, id)

      assert {:ok, [[1]]} =
               DB.query(ctx.db, "SELECT count(*) FROM wake_cancellations WHERE wakeId=?1", [wake_id])
    end
  end

  defp current_state_actions(db, kind, id) do
    assert {:ok, rows} =
             DB.query(db, "SELECT id,status FROM row_reaction_actions WHERE eventId=?1", [
               "#{kind}:#{id}"
             ])

    rows
  end

  test "managed capture without an elected effect stores no event or action", ctx do
    enable_insert_capture(ctx)
    item = create(ctx, {:user, "carla"}, %{title: "Ignored capture"})
    assert insert_events(ctx.db, item.id) == []

    retain_test_captures(ctx, "work_item_state_change", "false")

    assert {:ok, [before]} = DB.query(ctx.db, capture_row_counts())

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, [["iceboxed"]]} =
             DB.query(ctx.db, "SELECT state FROM work_items WHERE id=?1", [item.id])

    assert {:ok, [^before]} = DB.query(ctx.db, capture_row_counts())
  end

  defp capture_row_counts do
    """
    SELECT
      (SELECT count(*) FROM row_reaction_events WHERE json_extract(event,'$.source.kind')='row_capture'),
      (SELECT count(*) FROM row_reaction_actions a JOIN row_reaction_events e
        ON a.org=e.org AND a.eventId=e.eventId WHERE json_extract(e.event,'$.source.kind')='row_capture')
    """
  end

  test "catalog state capture shares the existing source and sees direct writer transactions",
       ctx do
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)
    retain_test_captures(ctx, "work_item_state_change")

    direct = create(ctx, {:user, "carla"}, %{title: "Captured direct state"})

    assert {:error, %RuntimeError{}} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [direct.id])
               raise "source rollback"
             end)

    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT state FROM work_items WHERE id=?1", [direct.id])

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM temp.capture_work_item_state")

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.exec(txn, "SAVEPOINT captured_state")
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [direct.id])
               Txn.exec(txn, "ROLLBACK TO captured_state")
               Txn.exec(txn, "RELEASE captured_state")
               :ok
             end)

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM temp.capture_work_item_state")

    for {from, to} <- [{"open", "open"}, {"open", "iceboxed"}, {"iceboxed", "open"}] do
      assert {:ok, :ok} =
               DB.transaction(ctx.db, fn txn ->
                 Txn.q(txn, "UPDATE work_items SET state=?2 WHERE id=?1 AND state=?3", [
                   direct.id,
                   to,
                   from
                 ])

                 :ok
               end)
    end

    assert {:ok, rows} =
             DB.query(
               ctx.db,
               "SELECT event FROM row_reaction_events WHERE json_extract(event,'$.workItemId')=?1 AND json_extract(event,'$.kind')='work_item_state_change' ORDER BY admittedAt,eventId",
               [direct.id]
             )

    assert length(rows) == 2
    events = Enum.map(rows, fn [encoded] -> JSON.decode!(encoded) end)
    assert events |> Enum.map(& &1["id"]) |> Enum.uniq() |> length() == 2

    assert MapSet.new(
             Enum.map(events, fn event ->
               assert event["kind"] == "work_item_state_change"
               {get_in(event, ["before", "sourceRow", "state"]), event["after"]["state"]}
             end)
           ) == MapSet.new([{"open", "iceboxed"}, {"iceboxed", "open"}])

    wrapped = create(ctx, {:user, "carla"}, %{title: "Captured disposition"})

    assert %{ok: true} =
             dispose(ctx, "work-item-icebox", {:user, "carla"}, wrapped.id, %{reason: "wait"})

    assert %{ok: true} = dispose(ctx, "work-item-reopen", {:user, "carla"}, wrapped.id)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.workItemId')=?1 AND json_extract(event,'$.operation')='reopened'",
               [wrapped.id]
             )

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.workItemId')=?1 AND json_extract(event,'$.kind')='work_item_state_change'",
               [wrapped.id]
             )

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM temp.capture_work_item_state")
  end

  test "one captured source keeps a failed action separate from another action", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Captured effect isolation"})
    rule_path = Path.join(ctx.law_base, "identity/rules/captured-state-effects.toml")

    File.write!(rule_path, """
    # This legacy observer deliberately does not constrain the operation. A
    # direct captured write must never enter its event kind.
    [[reaction]]
    name = "capture-legacy-broad"
    family = "capture-legacy-broad"
    archetypes = ["*"]
    events = ["work_item_observation"]
    when = true

    [[reaction.effects]]
    slot = "cancel"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_legacy_observer_target" }

    [[reaction]]
    name = "capture-failed-cancel"
    family = "capture-failed-cancel"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = { op = "if", args = [{ op = "eq", args = [{ ref = "facts.work_item.state" }, "open"] }, { ref = "event.after.state" }, true] }

    [[reaction.effects]]
    slot = "cancel"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_missing_capture_target" }

    [[reaction]]
    name = "capture-good-notice"
    family = "capture-good-notice"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = { op = "eq", args = [{ ref = "event.operation" }, "state_captured"] }

    [[reaction.effects]]
    slot = "notice"
    kind = "notice"
    when = true
    value = { wake_id = "w_captured_good_notice", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "captured state", due_at = 4102444800000, on_unavailable = "schedule" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, [["iceboxed"]]} =
             DB.query(ctx.db, "SELECT state FROM work_items WHERE id=?1", [item.id])

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_actions WHERE family='capture-legacy-broad'"
             )

    assert {:ok, [["pending", error]]} =
             DB.query(
               ctx.db,
               "SELECT status,lastError FROM row_reaction_actions WHERE family='capture-failed-cancel'"
             )

    assert error =~ "reaction output is missing"

    assert {:ok, [["pending", nil, result]]} =
             DB.query(
               ctx.db,
               "SELECT status,lastError,result FROM row_reaction_actions WHERE family='capture-good-notice'"
             )

    assert JSON.decode!(result)["wake_id"] == "w_captured_good_notice"
    assert Wakes.get(ctx.db, "w_captured_good_notice").state == "pending"

    # The compatible reader can finish this elected action with its writer off.
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, false)

    Wakes.schedule(ctx.db, %{
      wake_id: "w_missing_capture_target",
      session_key: "holder",
      owner_user_id: "carla",
      origin: "process:tightbeam",
      prompt: "target now available",
      due_at: 4_102_444_800_000,
      sender_scheduled: true
    })

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='open' WHERE id=?1", [item.id])
               :ok
             end)

    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["pending", recheck_error]]} =
             DB.query(
               ctx.db,
               "SELECT status,lastError FROM row_reaction_actions WHERE family='capture-failed-cancel'"
             )

    assert recheck_error =~ "reaction condition must be boolean"
    assert Wakes.get(ctx.db, "w_missing_capture_target").state == "pending"
    assert Wakes.get(ctx.db, "w_captured_good_notice").state == "pending"

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='failed' WHERE id=?1", [item.id])
               :ok
             end)

    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.kind')='work_item_state_change' AND json_extract(event,'$.workItemId')=?1",
               [item.id]
             )

    assert {:ok, [["accepted", nil]]} =
             DB.query(
               ctx.db,
               "SELECT status,lastError FROM row_reaction_actions WHERE family='capture-failed-cancel'"
             )

    assert Wakes.get(ctx.db, "w_missing_capture_target").state == "canceled"
    assert Wakes.get(ctx.db, "w_captured_good_notice").state == "pending"
  end

  test "capture pruning preserves pending effects and accepted compact wake ownership", ctx do
    alias Tightbeam.RowReactions.Store
    enable_insert_capture(ctx)
    previous = Application.get_env(:tightbeam, :compact_wake_writes)
    Application.put_env(:tightbeam, :compact_wake_writes, true)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:tightbeam, :compact_wake_writes),
        else: Application.put_env(:tightbeam, :compact_wake_writes, previous)
    end)

    wake_id = "w_capture_prune_pending_delivery"

    Wakes.schedule(ctx.db, %{
      wake_id: wake_id,
      session_key: "holder",
      owner_user_id: "carla",
      origin: "process:tightbeam",
      prompt: "Capture notice",
      due_at: 4_102_444_800_000,
      sender_scheduled: true,
      compact_trigger: true
    })

    File.write!(Path.join(ctx.law_base, "identity/rules/prune-capture.toml"), """
    [[reaction]]
    name = "prune-capture"
    family = "prune-capture"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_created"]
    when = true

    [[reaction.effects]]
    slot = "notice"
    kind = "notice"
    when = true
    value = { wake_id = "w_capture_prune_pending_delivery", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "Capture notice", due_at = 4102444800000, on_unavailable = "schedule" }

    [[reaction.effects]]
    slot = "cancel"
    kind = "cancel_notice"
    when = { ref = "event.after.state" }
    value = { wake_id = "w_capture_prune_missing" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    item = create(ctx, {:user, "carla"}, %{title: "Prune capture history"})
    [event] = insert_events(ctx.db, item.id)
    assert Wakes.get(ctx.db, wake_id).state == "pending"

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT count(*) FROM wake_triggers WHERE wakeId=?1", [wake_id])

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               org = event["org"]
               event_id = event["id"]
               {^event, facts} = Store.output_event(txn, wake_id)
               [notice] =
                 Enum.filter(Store.actions(txn, org, event_id), fn action ->
                   get_in(action, ["result", "wake_id"]) == wake_id
                 end)

               # Historical readers can find an accepted receipt before the
               # wake is delivered. Keep that ownership shape explicit here.
               Store.record(txn, notice, "accepted", notice["result"], event["at"])
               actions = Store.actions(txn, org, event_id)
               assert Enum.sort(Enum.map(actions, & &1["status"])) == ["accepted", "pending"]

               # Legacy empty elections used the same schema and source shape.
               generation = String.duplicate("0", 32)
               orphan_id = "work-item:#{item.id}:state_created:row_capture:#{generation}"

               orphan =
                 event
                 |> Map.merge(%{"id" => orphan_id, "generation" => generation})
                 |> put_in(["source", "id"], generation)
               Store.remember(txn, orphan, facts)

               Txn.q(
                 txn,
                 "INSERT INTO pending_recognition(id,version,payload,nextAt) VALUES(?1,2,?2,0)",
                 ["reaction_fixture_pointer", JSON.encode!(%{"eventId" => orphan_id})]
               )

               assert :retained = Store.prune_unreferenced_capture_in_txn(txn, org, orphan_id)
               Txn.q(txn, "DELETE FROM pending_recognition WHERE id=?1", ["reaction_fixture_pointer"])

               assert :retained = Store.prune_unreferenced_capture_in_txn(txn, org, event_id)
               assert :pruned = Store.prune_unreferenced_capture_in_txn(txn, org, orphan_id)
               assert :retained = Store.prune_unreferenced_capture_in_txn(txn, org, orphan_id)
               assert Store.event(txn, org, orphan_id) == nil
               assert Store.output_event(txn, wake_id) == {event, facts}
               assert Store.actions(txn, org, event_id) == actions
               :ok
             end)

    assert :ok = Tightbeam.RowReactions.recover(ctx.db)
    assert Wakes.get(ctx.db, wake_id).state == "pending"
    assert [^event] = insert_events(ctx.db, item.id)
  end

  test "unmanaged state writes leave no staged occurrence for a later managed reversal", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Managed capture boundary"})
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)
    retain_test_captures(ctx, "work_item_state_change")

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM temp.capture_work_item_state")

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='open' WHERE id=?1", [item.id])
               :ok
             end)

    assert :ok =
             DB.execute(ctx.db, "UPDATE work_items SET state='iceboxed' WHERE id='#{item.id}'")

    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM temp.capture_work_item_state")

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='open' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, rows} =
             DB.query(
               ctx.db,
               "SELECT event FROM row_reaction_events WHERE json_extract(event,'$.workItemId')=?1 AND json_extract(event,'$.kind')='work_item_state_change'",
               [item.id]
             )

    assert length(rows) == 2

    for [encoded] <- rows do
      event = JSON.decode!(encoded)
      assert get_in(event, ["before", "sourceRow", "state"]) == "iceboxed"
      assert event["after"]["state"] == "open"
    end
  end

  test "a captured rule evaluation failure retains its action and a healthy sibling", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Captured evaluation isolation"})
    rule_path = Path.join(ctx.law_base, "identity/rules/captured-evaluation.toml")

    rule_source = """
    [[reaction]]
    name = "capture-evaluation-fails"
    family = "capture-evaluation-fails"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = { ref = "event.after.state" }

    [[reaction.effects]]
    slot = "cancel"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_capture_evaluation_target" }

    [[reaction]]
    name = "capture-evaluation-sibling"
    family = "capture-evaluation-sibling"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = true

    [[reaction.effects]]
    slot = "notice"
    kind = "notice"
    when = true
    value = { wake_id = "w_capture_evaluation_sibling", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "sibling elected", due_at = 4102444800000, on_unavailable = "schedule" }
    """

    File.write!(rule_path, rule_source)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, [["iceboxed"]]} =
             DB.query(ctx.db, "SELECT state FROM work_items WHERE id=?1", [item.id])

    assert {:ok, [[1]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_events WHERE json_extract(event,'$.kind')='work_item_state_change' AND json_extract(event,'$.workItemId')=?1",
               [item.id]
             )

    assert {:ok, [["pending", first_error, first_attempts]]} =
             DB.query(
               ctx.db,
               "SELECT status,lastError,attempts FROM row_reaction_actions WHERE family='capture-evaluation-fails'"
             )

    assert is_binary(first_error) and first_error != ""
    assert first_attempts >= 1
    assert Wakes.get(ctx.db, "w_capture_evaluation_sibling").state == "pending"

    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, false)
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["pending", retry_error, retry_attempts]]} =
             DB.query(
               ctx.db,
               "SELECT status,lastError,attempts FROM row_reaction_actions WHERE family='capture-evaluation-fails'"
             )

    assert is_binary(retry_error) and retry_error != ""
    assert retry_attempts > first_attempts

    Wakes.schedule(ctx.db, %{
      wake_id: "w_capture_evaluation_target",
      session_key: "holder",
      owner_user_id: "carla",
      origin: "process:tightbeam",
      prompt: "capture evaluation target",
      due_at: 4_102_444_800_000,
      sender_scheduled: true
    })

    File.write!(
      rule_path,
      String.replace(rule_source, ~s(when = { ref = "event.after.state" }), "when = true")
    )

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["canceled", first_error]]} =
             DB.query(
               ctx.db,
               "SELECT status,lastError FROM row_reaction_actions WHERE family='capture-evaluation-fails'"
             )

    assert Wakes.get(ctx.db, "w_capture_evaluation_target").state == "pending"
    assert Wakes.get(ctx.db, "w_capture_evaluation_sibling").state == "pending"

    # The replacement revision can elect its effect on a new occurrence.
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='open' WHERE id=?1", [item.id])
               :ok
             end)

    assert Wakes.get(ctx.db, "w_capture_evaluation_target").state == "canceled"

    assert {:ok, [[2]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM row_reaction_actions WHERE family='capture-evaluation-fails'"
             )
  end

  test "captured placeholder retries only its elected revision", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Captured revision retry"})
    rule_path = Path.join(ctx.law_base, "identity/rules/captured-retry.toml")

    File.write!(rule_path, """
    [[reaction]]
    name = "capture-retry"
    family = "capture-retry"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = { op = "if", args = [{ op = "eq", args = [{ ref = "facts.work_item.state" }, "iceboxed"] }, { ref = "event.after.state" }, true] }

    [[reaction.effects]]
    slot = "cancel"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_capture_retry_target" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, [["pending", failed_plan]]} =
             DB.query(
               ctx.db,
               "SELECT status,plan FROM row_reaction_actions WHERE family='capture-retry'"
             )

    assert JSON.decode!(failed_plan)["evaluation_failed"] == true

    Wakes.schedule(ctx.db, %{
      wake_id: "w_capture_retry_target",
      session_key: "holder",
      owner_user_id: "carla",
      origin: "process:tightbeam",
      prompt: "retry target",
      due_at: 4_102_444_800_000,
      sender_scheduled: true
    })

    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, false)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='open' WHERE id=?1", [item.id])
               :ok
             end)

    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["accepted", selected_plan]]} =
             DB.query(
               ctx.db,
               "SELECT status,plan FROM row_reaction_actions WHERE family='capture-retry'"
             )

    refute JSON.decode!(selected_plan)["evaluation_failed"]
    assert Wakes.get(ctx.db, "w_capture_retry_target").state == "canceled"
  end

  test "a selected captured notice withdraws its wake after a failed recheck", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Captured notice withdrawal"})
    rule_path = Path.join(ctx.law_base, "identity/rules/captured-withdrawal.toml")

    File.write!(rule_path, """
    [[reaction]]
    name = "capture-withdrawal"
    family = "capture-withdrawal"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = { op = "if", args = [{ op = "eq", args = [{ ref = "facts.work_item.state" }, "iceboxed"] }, true, { ref = "event.after.state" }] }

    [[reaction.effects]]
    slot = "notice"
    kind = "notice"
    when = true
    value = { wake_id = "w_capture_withdrawal", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "withdraw me", due_at = 4102444800000, on_unavailable = "schedule" }

    [[reaction]]
    name = "capture-withdrawal-sibling"
    family = "capture-withdrawal-sibling"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = true

    [[reaction.effects]]
    slot = "notice"
    kind = "notice"
    when = true
    value = { wake_id = "w_capture_withdrawal_sibling", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "healthy sibling", due_at = 4102444800000, on_unavailable = "schedule" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    assert Wakes.get(ctx.db, "w_capture_withdrawal").state == "pending"
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, false)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='open' WHERE id=?1", [item.id])
               :ok
             end)

    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["pending", failed_plan]]} =
             DB.query(
               ctx.db,
               "SELECT status,plan FROM row_reaction_actions WHERE family='capture-withdrawal'"
             )

    refute JSON.decode!(failed_plan)["evaluation_failed"]
    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE wakes SET dueAt=1 WHERE wakeId IN (?1,?2)", [
                 "w_capture_withdrawal",
                 "w_capture_withdrawal_sibling"
               ])

               :ok
             end)

    _ = NoticeBatcher.recover(ctx.db, System.system_time(:millisecond) + 1000)
    assert NoticeBatcher.source_refs(ctx.db, "w_capture_withdrawal") == []
    assert Wakes.get(ctx.db, "w_capture_withdrawal").state == "pending"

    assert {:ok, [[0]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM turns WHERE wakeId=?1",
               ["w_capture_withdrawal"]
             )

    assert [%{delivery_wake_id: sibling_carrier}] =
             NoticeBatcher.source_refs(ctx.db, "w_capture_withdrawal_sibling")

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [sibling_carrier])

    assert {:ok, [["pending", failed_reason, attempts]]} =
             DB.query(
               ctx.db,
               "SELECT status,lastError,attempts FROM row_reaction_actions WHERE family='capture-withdrawal'"
             )

    assert is_binary(failed_reason) and failed_reason != ""
    assert attempts >= 2
    File.rm!(rule_path)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["canceled"]]} =
             DB.query(
               ctx.db,
               "SELECT status FROM row_reaction_actions WHERE family='capture-withdrawal'"
             )

    assert Wakes.get(ctx.db, "w_capture_withdrawal").state == "canceled"
  end

  test "colliding captured slots hold no candidate receipt and leave another slot independent",
       ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Captured identity collision"})
    rule_path = Path.join(ctx.law_base, "identity/rules/captured-collision.toml")

    File.write!(rule_path, """
    [[reaction]]
    name = "capture-collision-a"
    family = "capture-collision"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = true

    [[reaction.effects]]
    slot = "same"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_capture_collision_a" }

    [[reaction]]
    name = "capture-collision-b"
    family = "capture-collision"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = true

    [[reaction.effects]]
    slot = "same"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_capture_collision_b" }

    [[reaction]]
    name = "capture-collision-independent"
    family = "capture-collision"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = true

    [[reaction.effects]]
    slot = "independent"
    kind = "notice"
    when = true
    value = { wake_id = "w_capture_collision_good", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "independent", due_at = 4102444800000, on_unavailable = "schedule" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, [["iceboxed"]]} =
             DB.query(ctx.db, "SELECT state FROM work_items WHERE id=?1", [item.id])

    assert {:ok, [["held", conflict_plan, conflict_result, conflict_error]]} =
             DB.query(
               ctx.db,
               "SELECT status,plan,result,lastError FROM row_reaction_actions WHERE family='capture-collision' AND slot='same'"
             )

    assert JSON.decode!(conflict_plan)["kind"] == "identity_conflict"
    assert JSON.decode!(conflict_result) == nil
    assert conflict_error =~ "reaction identity collision"

    assert Enum.sort(JSON.decode!(conflict_plan)["candidates"]) ==
             ["capture-collision-a", "capture-collision-b"]

    assert Wakes.get(ctx.db, "w_capture_collision_good").state == "pending"
  end

  test "late slot collision cannot take an existing captured action receipt", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Captured incumbent"})
    rule_path = Path.join(ctx.law_base, "identity/rules/captured-late-collision.toml")

    incumbent = """
    [[reaction]]
    name = "capture-late-incumbent"
    family = "capture-late"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = true

    [[reaction.effects]]
    slot = "same"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_capture_late_a_missing" }

    [[reaction]]
    name = "capture-late-independent"
    family = "capture-late"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = true

    [[reaction.effects]]
    slot = "independent"
    kind = "notice"
    when = true
    value = { wake_id = "w_capture_late_good", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "independent", due_at = 4102444800000, on_unavailable = "schedule" }
    """

    challenger = """
    [[reaction]]
    name = "capture-late-challenger"
    family = "capture-late"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = true

    [[reaction.effects]]
    slot = "same"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_capture_late_b" }
    """

    File.write!(rule_path, incumbent)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, [[action_id, "pending"]]} =
             DB.query(
               ctx.db,
               "SELECT id,status FROM row_reaction_actions WHERE family='capture-late' AND slot='same'"
             )

    assert Wakes.get(ctx.db, "w_capture_late_good").state == "pending"
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, false)

    Wakes.schedule(ctx.db, %{
      wake_id: "w_capture_late_b",
      session_key: "holder",
      owner_user_id: "carla",
      origin: "process:tightbeam",
      prompt: "challenger target",
      due_at: 4_102_444_800_000,
      sender_scheduled: true
    })

    File.write!(rule_path, incumbent <> challenger)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["pending", pending_plan]]} =
             DB.query(ctx.db, "SELECT status,plan FROM row_reaction_actions WHERE id=?1", [
               action_id
             ])

    assert JSON.decode!(pending_plan)["rule"] == "capture-late-incumbent"
    assert Wakes.get(ctx.db, "w_capture_late_b").state == "pending"
    assert Wakes.get(ctx.db, "w_capture_late_good").state == "pending"

    Wakes.schedule(ctx.db, %{
      wake_id: "w_capture_late_a_ready",
      session_key: "holder",
      owner_user_id: "carla",
      origin: "process:tightbeam",
      prompt: "edited incumbent target",
      due_at: 4_102_444_800_000,
      sender_scheduled: true
    })

    File.write!(
      rule_path,
      String.replace(incumbent, "w_capture_late_a_missing", "w_capture_late_a_ready") <>
        challenger
    )

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["accepted", accepted_plan]]} =
             DB.query(ctx.db, "SELECT status,plan FROM row_reaction_actions WHERE id=?1", [
               action_id
             ])

    assert JSON.decode!(accepted_plan)["rule"] == "capture-late-incumbent"
    assert Wakes.get(ctx.db, "w_capture_late_a_ready").state == "canceled"
    assert Wakes.get(ctx.db, "w_capture_late_b").state == "pending"
    assert Wakes.get(ctx.db, "w_capture_late_good").state == "pending"
  end

  test "a captured assignment claim ignores a failing sibling candidate", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Captured assign isolation"})
    update(ctx, item.id, %{delivery_owner_session_key: "holder"})
    Roles.create!(ctx.db, "capture-assignee", "carla", "holder")

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    rule_path = Path.join(ctx.law_base, "identity/rules/captured-assign-isolation.toml")

    File.write!(rule_path, """
    [[reaction]]
    name = "capture-assign-isolation"
    family = "capture-assign-isolation"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = { op = "eq", args = [{ ref = "event.after.state" }, "open"] }

    [[reaction.effects]]
    slot = "assignment"
    kind = "assign"
    when = true
    value = { target_role = "capture-assignee", session_key = "holder", work_item_id = { ref = "event.workItemId" }, subject = "Captured assignment" }

    [[reaction]]
    name = "capture-assign-bad-sibling"
    family = "capture-assign-bad-sibling"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = { ref = "event.after.state" }

    [[reaction.effects]]
    slot = "notice"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_capture_assign_bad_sibling" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    :ok = Tightbeam.FilingRemedy.install_handlers(ctx.db, ctx.handlers)
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    Application.put_env(:tightbeam, :row_reaction_assign_writer, true)

    on_exit(fn ->
      Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture)
      Application.delete_env(:tightbeam, :row_reaction_assign_writer)
    end)

    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)
    worker = :persistent_term.get({Tightbeam.Recognition, GenServer.whereis(ctx.db)}, nil)
    if worker, do: :ok = :sys.suspend(worker)
    on_exit(fn -> if worker && Process.alive?(worker), do: :sys.resume(worker) end)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='open' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, [[action_id, plan]]} =
             DB.query(
               ctx.db,
               "SELECT id,plan FROM row_reaction_actions WHERE family='capture-assign-isolation'"
             )

    assert :ok =
             Tightbeam.RowReactions.Assign.run(ctx.db, action_id, 1, %{
               "actionId" => action_id,
               "org" => "carla",
               "eventId" => JSON.decode!(plan)["source_event_id"]
             })

    assert {:ok, [["accepted"]]} =
             DB.query(ctx.db, "SELECT status FROM row_reaction_actions WHERE id=?1", [action_id])

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])

    assert {:ok, [["pending", error]]} =
             DB.query(
               ctx.db,
               "SELECT status,lastError FROM row_reaction_actions WHERE family='capture-assign-bad-sibling'"
             )

    assert is_binary(error)
  end

  test "a captured assignment keeps its frozen payload through a failed recheck", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Original"})
    session(ctx.db, "outside-branch", "carla")
    update(ctx, item.id, %{delivery_owner_session_key: "holder"})
    Roles.create!(ctx.db, "capture-frozen-assignee", "carla", "holder")

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    rule_path = Path.join(ctx.law_base, "identity/rules/captured-frozen.toml")

    File.write!(rule_path, """
    [[reaction]]
    name = "capture-frozen"
    family = "capture-frozen"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_change"]
    when = { op = "if", args = [{ op = "eq", args = [{ ref = "facts.work_item.deliveryOwnerSessionKey" }, "outside-branch"] }, { ref = "event.after.state" }, true] }

    [[reaction.effects]]
    slot = "assignment"
    kind = "assign"
    when = true
    value = { target_role = "capture-frozen-assignee", session_key = "holder", work_item_id = { ref = "event.workItemId" }, subject = { op = "if", args = [{ op = "eq", args = [{ ref = "facts.work_item.title" }, "Rebound"] }, "Changed", "Original"] } }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    Application.put_env(:tightbeam, :row_reaction_assign_writer, true)

    on_exit(fn ->
      Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture)
      Application.delete_env(:tightbeam, :row_reaction_assign_writer)
    end)

    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)
    worker = :persistent_term.get({Tightbeam.Recognition, GenServer.whereis(ctx.db)}, nil)
    if worker, do: :ok = :sys.suspend(worker)
    on_exit(fn -> if worker && Process.alive?(worker), do: :ok = :sys.resume(worker) end)

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='open' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, [[action_id, frozen]]} =
             DB.query(
               ctx.db,
               "SELECT id,plan FROM row_reaction_actions WHERE family='capture-frozen'"
             )

    assert JSON.decode!(frozen)["value"]["subject"] == "Original"
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, false)

    :ok = Roles.bind(ctx.db, "capture-frozen-assignee", "dsession")

    assert_raise RuntimeError, ~r/reaction assignment action failed/, fn ->
      Tightbeam.RowReactions.Assign.run(ctx.db, action_id, 1, %{
        "actionId" => action_id,
        "org" => "carla",
        "eventId" => JSON.decode!(frozen)["source_event_id"]
      })
    end

    assert {:ok, [["pending", refusal]]} =
             DB.query(ctx.db, "SELECT status,lastError FROM row_reaction_actions WHERE id=?1", [
               action_id
             ])

    assert refusal =~ "target_unavailable"

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE pending_recognition SET attempts=5,flagged=1 WHERE id=?1", [
               action_id
             ])

    :ok = Roles.bind(ctx.db, "capture-frozen-assignee", "holder")

    assert %{deliveryOwnerSessionKey: "outside-branch"} =
             update(ctx, item.id, %{delivery_owner_session_key: "outside-branch"})

    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["pending", ^frozen, error]]} =
             DB.query(
               ctx.db,
               "SELECT status,plan,lastError FROM row_reaction_actions WHERE id=?1",
               [action_id]
             )

    assert error =~ "reaction condition must be boolean"
    assert error =~ "target_unavailable"

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT flagged FROM pending_recognition WHERE id=?1", [action_id])

    update(ctx, item.id, %{delivery_owner_session_key: "holder", title: "Rebound"})
    assert :ok = Tightbeam.RowReactions.recover(ctx.db)

    assert {:ok, [["pending", ^frozen]]} =
             DB.query(ctx.db, "SELECT status,plan FROM row_reaction_actions WHERE id=?1", [
               action_id
             ])

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT flagged FROM pending_recognition WHERE id=?1", [action_id])

    :ok = :sys.resume(worker)
    assert [[assignment_id, "holder"]] = await_item_assignments(ctx.db, item.id)
    :ok = :sys.suspend(worker)

    assert {:ok, [[^assignment_id, "Original"]]} =
             DB.query(ctx.db, "SELECT id,subject FROM assignments WHERE workItemId=?1", [item.id])

    assert :ok =
             Tightbeam.RowReactions.Assign.run(ctx.db, action_id, 1, %{
               "actionId" => action_id,
               "org" => "carla",
               "eventId" => JSON.decode!(frozen)["source_event_id"]
             })

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM assignments WHERE workItemId=?1", [item.id])
  end

  test "captured managed writes keep the available principal and request identity", ctx do
    item = create(ctx, {:user, "carla"}, %{title: "Captured source attribution"})
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)
    retain_test_captures(ctx, "work_item_state_change")

    for {context, state} <- [
          {%{request_id: "req_capture_user", principal_kind: "user", principal_ref: "user:carla"},
           "iceboxed"},
          {%{
             request_id: "req_capture_session",
             principal_kind: "session",
             principal_ref: "session:holder"
           }, "open"}
        ] do
      assert {:ok, :ok} =
               Tightbeam.RequestContext.bind(context, fn ->
                 DB.transaction(ctx.db, fn txn ->
                   Txn.q(txn, "UPDATE work_items SET state=?2 WHERE id=?1", [item.id, state])
                   :ok
                 end)
               end)
    end

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
               :ok
             end)

    assert {:ok, rows} =
             DB.query(
               ctx.db,
               "SELECT event FROM row_reaction_events WHERE json_extract(event,'$.kind')='work_item_state_change' AND json_extract(event,'$.workItemId')=?1",
               [item.id]
             )

    assert length(rows) == 3
    events = Enum.map(rows, fn [encoded] -> JSON.decode!(encoded) end)
    by_request = Map.new(events, &{get_in(&1, ["source", "requestId"]), &1})

    assert by_request["req_capture_user"]["principal"] == %{"kind" => "user", "id" => "carla"}

    assert by_request["req_capture_session"]["principal"] == %{
             "kind" => "session",
             "id" => "holder"
           }

    background =
      Enum.find(events, &(&1["principal"] == %{"kind" => "process", "id" => "tightbeam"}))

    assert is_map(background)
    assert is_binary(get_in(background, ["source", "requestId"]))
    assert events |> Enum.map(& &1["id"]) |> Enum.uniq() |> length() == 3
  end

  test "managed creates and handoffs capture only genuine inserts and preserve filing", ctx do
    enable_insert_capture(ctx)
    retain_test_captures(ctx, "work_item_state_created")
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: true})
    principal = {:session, "holder"}

    item =
      insert_request("req_insert_create", fn ->
        create(ctx, principal, %{title: "Keyed creation", idempotency_key: "managed-insert"})
      end)

    assert create(ctx, principal, %{title: "Keyed creation", idempotency_key: "managed-insert"}).id ==
             item.id

    first = create(ctx, principal, %{title: "Unkeyed creation"})
    second = create(ctx, principal, %{title: "Unkeyed creation"})
    refute first.id == second.id

    assert %{created: true, wakeScheduled: true, workItem: handed} =
             insert_request("req_insert_handoff", fn ->
               insert_handoff(ctx, %{title: "New handoff"})
             end)

    assert %{created: false, wakeScheduled: true, workItem: %{id: existing_id}} =
             insert_handoff(ctx, %{work_item_id: first.id})

    assert existing_id == first.id

    for {row, request} <- [{item, "req_insert_create"}, {handed, "req_insert_handoff"}] do
      assert [event] = insert_events(ctx.db, row.id)
      assert event["operation"] == "state_created"
      assert event["principal"] == %{"kind" => "session", "id" => "holder"}
      assert event["source"]["requestId"] == request
      assert event["source"]["kind"] == "row_capture"
      assert event["sourceAfter"] == %{"state" => "open"}
      assert event["before"]["sourceRow"] == nil
    end

    assert [event1] = insert_events(ctx.db, first.id)
    assert [event2] = insert_events(ctx.db, second.id)
    refute event1["id"] == event2["id"]

    assert {:ok, [[card, "insert-recipient"]]} =
             DB.query(ctx.db, "SELECT id,holderKey FROM assignments WHERE workItemId=?1", [
               handed.id
             ])

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE assignmentId=?1", [card])

    notices = drain_insert_notices(hub)

    assert Enum.sort(
             for %{
                   "class" => "session_record_event.created",
                   "refs" => %{"sessionKey" => "holder"},
                   "payload" => %{"eventId" => "work_item.filed:" <> id}
                 } <- notices,
                 do: id
           ) == Enum.sort([item.id, first.id, second.id, handed.id])
  end

  test "one opt-in rail follows filings and committed edits without duplicating captured filings",
       ctx do
    enable_insert_capture(ctx)
    retain_test_captures(ctx, "work_item_state_created")
    {path, rule} = install_filed_or_modified_rule(ctx)

    first = create(ctx, {:user, "carla"}, %{title: "First filing"})
    second = create(ctx, {:user, "carla"}, %{title: "Second filing"})
    assert %{title: "Edited title"} = update(ctx, first.id, %{title: "Edited title"})

    assert %{bodyUpdate: %{changed: true}} =
             update(ctx, second.id, %{body: "body-private-sentinel"})

    assert %{title: "Combined", isBug: true} =
             update(ctx, second.id, %{title: "Combined", is_bug: true})

    assert %{workItem: %{state: "closed"}} =
             ctx.handlers["work-item-close"].(
               work_item_call("work-item-close", {:user, "carla"}, %{work_item_id: first.id})
             )

    update(ctx, first.id, %{title: "Edited title"})

    assert %{bodyUpdate: %{changed: false}} =
             update(ctx, second.id, %{body: "body-private-sentinel"})

    assert %{code: "invalid_body_patch"} =
             update(ctx, second.id, %{title: "Refused", body: "must not write"})

    assert :ok =
             DB.execute(ctx.db, """
             CREATE TEMP TRIGGER refuse_filing_capture BEFORE INSERT ON main.row_reaction_events
             WHEN json_extract(NEW.event,'$.kind')='work_item_state_created'
             BEGIN SELECT RAISE(ABORT, 'test: filing capture refused'); END
             """)

    assert_raise DB.Error, ~r/filing capture refused/, fn ->
      create(ctx, {:user, "carla"}, %{title: "Rolled-back filing"})
    end

    assert :ok = DB.execute(ctx.db, "DROP TRIGGER temp.refuse_filing_capture")

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT count(*) FROM work_items WHERE title='Rolled-back filing'")

    assert [first_capture] = insert_events(ctx.db, first.id)
    assert [second_capture] = insert_events(ctx.db, second.id)
    assert is_binary(first_capture["canonicalFiling"])
    assert is_binary(second_capture["canonicalFiling"])

    occurrences = fn ->
      assert {:ok, rows} =
               DB.query(ctx.db, """
               SELECT e.event, a.status, a.result
               FROM row_reaction_events e JOIN row_reaction_actions a
                 ON a.org=e.org AND a.eventId=e.eventId
               WHERE a.family='filed-or-modified'
               """)

      Enum.map(rows, fn [encoded, status, result] ->
        refute encoded =~ "body-private-sentinel"
        assert status in ["accepted", "pending"]
        assert is_binary(JSON.decode!(result)["wake_id"])
        JSON.decode!(encoded)
      end)
    end

    observed = occurrences.()
    assert length(observed) == 6

    assert Enum.sort(for e <- observed, e["operation"] == "created", do: e["workItemId"]) ==
             Enum.sort([first.id, second.id])

    assert Enum.sort(
             for e <- observed,
                 e["operation"] == "modified",
                 do: {e["workItemId"], e["changedFields"]}
           ) ==
             Enum.sort([
               {first.id, ["title"]},
               {second.id, ["body"]},
               {second.id, ["title", "isBug"]}
             ])

    first_id = first.id

    assert [%{"workItemId" => ^first_id, "after" => %{"state" => "closed"}}] =
             Enum.filter(observed, &(&1["operation"] == "transition"))

    # The legacy canonical selector and the umbrella both match the next
    # filing; a single rail still elects only one action for that occurrence.
    File.write!(
      path,
      String.replace(
        rule,
        ~s(["work_item_filed_or_modified"]),
        ~s(["work_item_filed_or_modified", "work_item_observation"])
      )
    )

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    third = create(ctx, {:user, "carla"}, %{title: "Overlapping selectors"})

    assert [%{"operation" => "created"}] =
             Enum.filter(occurrences.(), &(&1["workItemId"] == third.id))
  end

  for capture <- [false, true] do
    @owner_edit_capture capture
    test "the filing and edit rail follows delivery-owner changes with state capture=#{capture}",
         ctx do
      if @owner_edit_capture, do: enable_insert_capture(ctx)
      assert Tightbeam.FeatureFlags.read(:row_reaction_work_item_state_capture) ==
               @owner_edit_capture

      install_filed_or_modified_rule(ctx)
      session(ctx.db, "handoff-owner", "carla")
      session(ctx.db, "custody-successor", "carla")
      item = create(ctx, {:user, "carla"}, %{title: "Delivery-owner edits"})

      handoff =
        work_item_call("work-item-handoff", {:user, "carla"}, %{
          work_item_id: item.id,
          delivery_owner_session_key: "handoff-owner",
          brief: "Coordinate this work."
        })

      assert %{created: false, workItem: %{deliveryOwnerSessionKey: "handoff-owner"}} =
               ctx.handlers["work-item-handoff"].(handoff)

      assert %{created: false, workItem: %{deliveryOwnerSessionKey: "handoff-owner"}} =
               ctx.handlers["work-item-handoff"].(handoff)

      transfer =
        work_item_call("session-custody-transfer", {:user, "carla"}, %{
          from_session_key: "handoff-owner",
          to_session_key: "custody-successor",
          idempotency_key: "transfer-owner-edit"
        })

      result = ctx.handlers["session-custody-transfer"].(transfer)
      assert %{"eventId" => transfer_id} = result
      assert ctx.handlers["session-custody-transfer"].(transfer) == result
      assert get(ctx, item.id).workItem.deliveryOwnerSessionKey == "custody-successor"

      assert %{deliveryOwnerSessionKey: "holder", title: "Renamed"} =
               update(ctx, item.id, %{delivery_owner_session_key: "holder", title: "Renamed"})

      assert {:ok, rows} =
               DB.query(
                 ctx.db,
                 """
                 SELECT e.event, a.result FROM row_reaction_events e
                 JOIN row_reaction_actions a ON a.org=e.org AND a.eventId=e.eventId
                 WHERE a.family='filed-or-modified' AND json_extract(e.event,'$.workItemId')=?1
                 """,
                 [item.id]
               )

      actions =
        Enum.map(rows, fn [encoded, result] ->
          assert Wakes.get(ctx.db, JSON.decode!(result)["wake_id"]).state == "pending"
          JSON.decode!(encoded)
        end)

      assert length(actions) == 4
      assert Enum.count(actions, &(&1["operation"] == "created")) == 1

      edits =
        for %{"kind" => "work_item_modified"} = event <- actions, into: %{} do
          {event["source"]["kind"], event}
        end

      assert %{
               "delivery_owner_handoff" => %{
                 "source" => %{"id" => handoff_id},
                 "changedFields" => ["deliveryOwnerSessionKey"],
                 "after" => %{"deliveryOwnerSessionKey" => "handoff-owner"}
               },
               "session_custody_transfer" => %{
                 "source" => %{"id" => ^transfer_id},
                 "changedFields" => ["deliveryOwnerSessionKey"],
                 "after" => %{"deliveryOwnerSessionKey" => "custody-successor"}
               },
               "work_item_update" => %{
                 "source" => %{"id" => update_version},
                 "changedFields" => ["title", "deliveryOwnerSessionKey"],
                 "after" => %{"deliveryOwnerSessionKey" => "holder"}
               }
             } = edits

      assert is_integer(update_version)

      for {source, id} <- [
            {"delivery_owner_handoff", handoff_id},
            {"session_custody_transfer", transfer_id}
          ] do
        legacy_id = "work-item:#{item.id}:coverage_changed:#{source}:#{id}"
        assert {:ok, [[^legacy_id]]} =
                 DB.query(ctx.db, "SELECT eventId FROM row_reaction_events WHERE eventId=?1", [
                   legacy_id
                 ])
      end
    end
  end

  defp install_filed_or_modified_rule(ctx) do
    path = Path.join(ctx.law_base, "identity/rules/filed-or-modified.toml")

    rule = """
    [[reaction]]
    name = "filed-or-modified"
    family = "filed-or-modified"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_filed_or_modified"]
    when = true

    [[reaction.effects]]
    slot = "notice"
    kind = "notice"
    when = true
    value = { wake_id = { op = "concat", args = ["w_filed_", { op = "sha256", args = [{ ref = "event.id" }] }] }, session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "Work item changed", due_at = 4102444800000, on_unavailable = "schedule" }
    """

    File.write!(path, rule)
    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))

    {path, rule}
  end

  test "managed insert keeps initial and final images apart from updates and savepoint rollback",
       ctx do
    enable_insert_capture(ctx)
    retain_test_captures(ctx, "work_item_state_change")

    File.write!(Path.join(ctx.law_base, "identity/rules/managed-insert-image.toml"), """
    [[reaction]]
    name = "managed-insert-final-state"
    family = "managed-insert-final-state"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["work_item_state_created"]
    when = { op = "and", args = [{ op = "eq", args = [{ ref = "event.sourceAfter.state" }, "open"] }, { op = "eq", args = [{ ref = "event.after.state" }, "iceboxed"] }] }

    [[reaction.effects]]
    slot = "notice"
    kind = "notice"
    when = true
    value = { wake_id = "w_insert_final_image", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "Final image matched", due_at = 4102444800000, on_unavailable = "schedule" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               raw_insert(txn, "wi_insert_survives")
               :ok = Txn.exec(txn, "SAVEPOINT rolled_insert")
               raw_insert(txn, "wi_insert_rolled_back")
               :ok = Txn.exec(txn, "ROLLBACK TO rolled_insert")
               :ok = Txn.exec(txn, "RELEASE rolled_insert")

               Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id='wi_insert_survives'")
               :ok
             end)

    assert insert_events(ctx.db, "wi_insert_rolled_back") == []
    assert {:ok, []} =
             DB.query(ctx.db, "SELECT id FROM work_items WHERE id='wi_insert_rolled_back'")
    assert [creation] = insert_events(ctx.db, "wi_insert_survives")
    assert creation["before"]["sourceRow"] == nil
    assert creation["sourceAfter"] == %{"state" => "open"}
    assert creation["after"]["state"] == "iceboxed"
    assert creation["principal"] == %{"kind" => "process", "id" => "tightbeam"}

    assert {:ok, [[encoded]]} =
             DB.query(ctx.db, """
             SELECT event FROM row_reaction_events
             WHERE json_extract(event,'$.kind')='work_item_state_change'
               AND json_extract(event,'$.workItemId')='wi_insert_survives'
             """)

    update = JSON.decode!(encoded)
    assert update["before"]["sourceRow"] == %{"state" => "open"}
    assert update["sourceAfter"] == %{"state" => "iceboxed"}
    refute update["id"] == creation["id"]
    assert Wakes.get(ctx.db, "w_insert_final_image").state == "pending"
  end

  test "failure to store creation rolls back the item, card and staged publications", ctx do
    enable_insert_capture(ctx)
    retain_test_captures(ctx, "work_item_state_created")
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: true})

    assert :ok =
             DB.execute(ctx.db, """
             CREATE TEMP TRIGGER refuse_managed_insert_event BEFORE INSERT ON main.row_reaction_events
             WHEN json_extract(NEW.event,'$.kind')='work_item_state_created'
             BEGIN SELECT RAISE(ABORT, 'test: creation event cannot be stored'); END
             """)

    assert {:ok, [before]} = DB.query(ctx.db, insert_publication_counts())

    assert_raise DB.Error, ~r/creation event cannot be stored/, fn ->
      insert_handoff(ctx, %{title: "Rolled back handoff"})
    end

    assert {:ok, [^before]} = DB.query(ctx.db, insert_publication_counts())
    assert drain_insert_notices(hub) == []
    assert {:ok, [[0]]} = DB.query(ctx.db, "SELECT COUNT(*) FROM temp.capture_work_item_state")
  end

  for subtree <- [false, true] do
    @insert_subtree subtree
    @tag persistent_db: true
    test "creation election and recovery with subtree_rules=#{subtree}", ctx do
      previous = Application.get_env(:tightbeam, :subtree_rules)
      Application.put_env(:tightbeam, :subtree_rules, @insert_subtree)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:tightbeam, :subtree_rules),
          else: Application.put_env(:tightbeam, :subtree_rules, previous)
      end)
      enable_insert_capture(ctx)

      File.write!(Path.join(ctx.law_base, "identity/rules/managed-insert.toml"), """
      [[reaction]]
      name = "managed-insert-cancel"
      family = "managed-insert-cancel"
      policy_context = "organization"
      archetypes = ["*"]
      events = ["work_item_state_created"]
      when = true

      [[reaction.effects]]
      slot = "cancel"
      kind = "cancel_notice"
      when = true
      value = { wake_id = "w_insert_late_target" }

      [[reaction]]
      name = "managed-insert-notice"
      family = "managed-insert-notice"
      policy_context = "organization"
      archetypes = ["*"]
      events = ["work_item_state_created"]
      when = { op = "eq", args = [{ ref = "event.after.state" }, "open"] }

      [[reaction.effects]]
      slot = "notice"
      kind = "notice"
      when = true
      value = { wake_id = "w_insert_healthy_sibling", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "An item was created", due_at = 4102444800000, on_unavailable = "schedule" }

      [[reaction]]
      name = "managed-insert-update-only"
      family = "managed-insert-update-only"
      policy_context = "organization"
      archetypes = ["*"]
      events = ["work_item_state_change"]
      when = true

      [[reaction.effects]]
      slot = "notice"
      kind = "notice"
      when = true
      value = { wake_id = "w_insert_actual_update", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "An item was updated", due_at = 4102444800000, on_unavailable = "schedule" }
      """)

      Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
      item = create(ctx, {:user, "carla"}, %{title: "Replay creation"})
      assert [_event] = insert_events(ctx.db, item.id)
      assert Wakes.get(ctx.db, "w_insert_healthy_sibling").state == "pending"
      assert Wakes.get(ctx.db, "w_insert_actual_update") == nil

      action_sql = """
      SELECT id,status,lastError FROM row_reaction_actions WHERE family='managed-insert-cancel'
      """

      assert {:ok, [[action_id, "pending", error]]} = DB.query(ctx.db, action_sql)
      assert error =~ "reaction output is missing"

      assert {:ok, :ok} =
               DB.transaction(ctx.db, fn txn ->
                 Txn.q(txn, "UPDATE work_items SET state='iceboxed' WHERE id=?1", [item.id])
                 :ok
               end)

      assert Wakes.get(ctx.db, "w_insert_actual_update").state == "pending"
      Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, false)
      stop_supervised!(DB)
      start_supervised!({DB, ctx.db_opts})
      :ok = Tightbeam.Schema.ensure_all(ctx.db)

      Wakes.schedule(ctx.db, %{
        wake_id: "w_insert_late_target",
        session_key: "holder",
        owner_user_id: "carla",
        origin: "process:tightbeam",
        prompt: "Target now available",
        due_at: 4_102_444_800_000,
        sender_scheduled: true
      })

      for _ <- 1..2 do
        assert :ok = Tightbeam.RowReactions.recover(ctx.db)
        assert {:ok, [[^action_id, "accepted", nil]]} = DB.query(ctx.db, action_sql)
        assert Wakes.get(ctx.db, "w_insert_late_target").state == "canceled"
        assert Wakes.get(ctx.db, "w_insert_healthy_sibling").state == "pending"
      end

      assert {:ok, [[1]]} =
               DB.query(ctx.db, "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1", [
                 "w_insert_late_target"
               ])

      off_item = create(ctx, {:user, "carla"}, %{title: "Ordinary create after restart"})
      assert %{created: true, workItem: off_handoff} = insert_handoff(ctx, %{title: "Off handoff"})
      assert insert_events(ctx.db, off_item.id) == []
      assert insert_events(ctx.db, off_handoff.id) == []
    end
  end

  defp retain_test_captures(ctx, kind, predicate \\ "true") do
    File.write!(Path.join(ctx.law_base, "identity/rules/retain-test-captures.toml"), """
    [[reaction]]
    name = "retain-test-captures"
    family = "retain-test-captures"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["#{kind}"]
    when = #{predicate}

    [[reaction.effects]]
    slot = "cancel"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_missing_capture_fixture" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
  end

  defp enable_insert_capture(ctx) do
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)
    session(ctx.db, "insert-recipient", "carla")
  end

  defp insert_request(request_id, fun) do
    Tightbeam.RequestContext.bind(
      %{request_id: request_id, principal_kind: "session", principal_ref: "session:holder"},
      fun
    )
  end

  defp insert_handoff(ctx, params) do
    call =
      work_item_call(
        "work-item-handoff",
        {:session, "holder"},
        Map.merge(%{delivery_owner_session_key: "insert-recipient", brief: "Take this work"}, params)
      )

    ctx.handlers["work-item-handoff"].(call)
  end

  defp raw_insert(txn, id) do
    Txn.q(
      txn,
      """
      INSERT INTO work_items(id,title,ownerUserId,state,createdByUser,createdAt)
      VALUES (?1,'Managed insert','carla','open','carla',1)
      """,
      [id]
    )
  end

  defp insert_events(db, id) do
    assert {:ok, rows} =
             DB.query(
               db,
               """
               SELECT event FROM row_reaction_events
               WHERE json_extract(event,'$.kind')='work_item_state_created'
                 AND json_extract(event,'$.workItemId')=?1
               """,
               [id]
             )

    Enum.map(rows, fn [encoded] -> JSON.decode!(encoded) end)
  end

  defp insert_publication_counts do
    """
    SELECT (SELECT count(*) FROM work_items), (SELECT count(*) FROM assignments),
           (SELECT count(*) FROM wakes), (SELECT count(*) FROM row_reaction_events)
    """
  end

  defp drain_insert_notices(hub) do
    case Tightbeam.Firehose.Hub.connection_stats(hub, self()) do
      %{in_flight: false, queued: 0} ->
        []

      _ ->
        assert_receive {:firehose_notice, notice}
        Tightbeam.Firehose.Hub.delivered(hub, self())
        [notice | drain_insert_notices(hub)]
    end
  end

  for subtree <- [false, true] do
    @assignment_capture_subtree subtree
    test "canonical completion, revocation and reopen keep one occurrence with subtree_rules=#{subtree}",
         ctx do
      previous = Application.get_env(:tightbeam, :subtree_rules)
      Application.put_env(:tightbeam, :subtree_rules, @assignment_capture_subtree)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:tightbeam, :subtree_rules),
          else: Application.put_env(:tightbeam, :subtree_rules, previous)
      end)

      enable_assignment_capture(ctx)
      item = create(ctx, {:user, "carla"}, %{title: "Capture canonical assignment close"})

      for {item_id, close_kind} <- [{item.id, "attest"}, {nil, "assignment_revocation"}] do
        {:ok, card} = disp_assign(ctx, {:user, "carla"}, "holder", "Canonical card", item_id)

        case close_kind do
          "attest" -> complete(ctx, "holder", card.id)
          "assignment_revocation" -> revoke(ctx, card.id)
        end

        assert {:ok, [["closed"]]} =
                 DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [card.id])

        assert [event_id] = terminal_assignment_events(ctx.db, card.id)
        assert String.starts_with?(event_id, "assignment:#{close_kind}:")
        assert assignment_capture_events(ctx.db, card.id) == []

        Assignments.__handle__(ctx.db, "reopen-assignment", %{
          verb: "reopen-assignment",
          origin: "user:carla",
          principal: {:user, "carla"},
          session_key: nil,
          params: %{assignment_id: card.id, reason: "Resume fixture work"}
        })

        assert {:ok, [["open", 1]]} =
                 DB.query(
                   ctx.db,
                   """
                   SELECT state,(SELECT count(*) FROM assignment_reopenings WHERE assignmentId=?1)
                   FROM assignments WHERE id=?1
                   """,
                   [card.id]
                 )

        assert terminal_assignment_events(ctx.db, card.id) == [event_id]
        assert assignment_capture_events(ctx.db, card.id) == []
      end
    end
  end

  test "assignment capture keeps savepoints, no-ops and the ordered canonical update separate",
       ctx do
    enable_assignment_capture(ctx)
    retain_test_captures(ctx, "assignment_state_change")

    {:ok, card} = disp_assign(ctx, {:user, "carla"}, "holder", "Interrupted card", nil)
    {:ok, blocked} = disp_assign(ctx, {:user, "carla"}, "holder", "Blocked card", nil)
    assert %{cannotProceed: _} = cannot_proceed(ctx, "holder", blocked.id)

    assert {:ok, :ok} =
             Tightbeam.RequestContext.bind(
               %{request_id: "req_assignment_capture", principal_kind: "user", principal_ref: "user:carla"},
               fn ->
                 DB.transaction(ctx.db, fn txn ->
                   Txn.q(txn, "UPDATE assignments SET state=state WHERE id=?1", [card.id])
                   :ok = Txn.exec(txn, "SAVEPOINT assignment_capture_rollback")
                   raw_assignment_close(txn, blocked.id)
                   :ok = Txn.exec(txn, "ROLLBACK TO assignment_capture_rollback")
                   :ok = Txn.exec(txn, "RELEASE assignment_capture_rollback")

                   raw_assignment_close(txn, card.id)
                   Txn.q(
                     txn,
                     """
                     UPDATE assignments SET state='open',outcome=NULL,closedAt=NULL,
                       closedBySession=NULL,closingAttestId=NULL
                     WHERE id=?1
                     """,
                     [card.id]
                   )

                   Assignments.interrupt_for_retire_in_txn(txn, "holder", "carla", "user:carla")
                   :ok
                 end)
               end
             )

    assert [_terminal] = terminal_assignment_events(ctx.db, card.id)
    assert terminal_assignment_events(ctx.db, blocked.id) == []
    assert assignment_capture_events(ctx.db, blocked.id) == []
    assert {:ok, [["open"]]} =
             DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [blocked.id])

    events = assignment_capture_events(ctx.db, card.id)

    assert MapSet.new(events, fn event ->
             assert event["principal"] == %{"kind" => "user", "id" => "carla"}
             assert event["source"]["requestId"] == "req_assignment_capture"
             assert event["after"]["assignment"]["state"] == "closed"
             {event["before"]["sourceRow"]["state"], event["sourceAfter"]["state"]}
           end) == MapSet.new([{"open", "closed"}, {"closed", "open"}])

    assert length(events) == 2

    assert {:error, %RuntimeError{}} =
             DB.transaction(ctx.db, fn txn ->
               raw_assignment_close(txn, blocked.id)
               raise "rollback assignment state"
             end)

    assert assignment_capture_events(ctx.db, blocked.id) == []
  end

  test "startup retired-holder repair retains the canonical assignment occurrence", ctx do
    enable_assignment_capture(ctx)
    {:ok, card} = disp_assign(ctx, {:user, "carla"}, "holder", "Repair retired holder", nil)

    assert {:ok, []} =
             DB.query(ctx.db, "UPDATE sessions SET state='retired' WHERE sessionKey='holder'")

    assert :ok = Tightbeam.Supervision.close_retired_holder_assignments(ctx.db)
    assert {:ok, [["closed", "revoked"]]} =
             DB.query(ctx.db, "SELECT state,outcome FROM assignments WHERE id=?1", [card.id])

    assert [terminal] = terminal_assignment_events(ctx.db, card.id)
    assert String.starts_with?(terminal, "assignment:assignment_revocation:")
    assert assignment_capture_events(ctx.db, card.id) == []

    assert :ok = Tightbeam.Supervision.close_retired_holder_assignments(ctx.db)
    assert terminal_assignment_events(ctx.db, card.id) == [terminal]
  end

  @tag persistent_db: true
  test "raw assignment change isolates a failed candidate and recovers with capture off", ctx do
    {:ok, card} = disp_assign(ctx, {:user, "carla"}, "holder", "Raw assignment transition", nil)

    File.write!(Path.join(ctx.law_base, "identity/rules/assignment-state-capture.toml"), """
    [[reaction]]
    name = "raw-assignment-legacy"
    family = "raw-assignment-legacy"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["assignment"]
    when = true

    [[reaction.effects]]
    slot = "notice"
    kind = "notice"
    when = true
    value = { wake_id = "w_raw_assignment_legacy", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "Legacy", due_at = 4102444800000, on_unavailable = "schedule" }

    [[reaction]]
    name = "raw-assignment-cancel"
    family = "raw-assignment-cancel"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["assignment_state_change"]
    when = true

    [[reaction.effects]]
    slot = "cancel"
    kind = "cancel_notice"
    when = true
    value = { wake_id = "w_raw_assignment_target" }

    [[reaction]]
    name = "raw-assignment-sibling"
    family = "raw-assignment-sibling"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["assignment_state_change"]
    when = { op = "eq", args = [{ ref = "event.after.assignment.state" }, "closed"] }

    [[reaction.effects]]
    slot = "notice"
    kind = "notice"
    when = true
    value = { wake_id = "w_raw_assignment_sibling", session_key = "holder", owner_user_id = "carla", origin = "process:tightbeam", prompt = "Captured", due_at = 4102444800000, on_unavailable = "schedule" }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    enable_assignment_capture(ctx)

    assert {:ok, []} = DB.transaction(ctx.db, &raw_assignment_close(&1, card.id))
    assert [event] = assignment_capture_events(ctx.db, card.id)
    assert event["principal"] == %{"kind" => "process", "id" => "tightbeam"}
    assert event["sourceAfter"] == %{"state" => "closed"}
    assert terminal_assignment_events(ctx.db, card.id) == []
    assert Wakes.get(ctx.db, "w_raw_assignment_legacy") == nil
    assert Wakes.get(ctx.db, "w_raw_assignment_sibling").state == "pending"

    action_sql =
      "SELECT id,status,lastError FROM row_reaction_actions WHERE family='raw-assignment-cancel'"

    assert {:ok, [[action_id, "pending", failure]]} = DB.query(ctx.db, action_sql)
    assert failure =~ "reaction output is missing"

    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, false)
    stop_supervised!(DB)
    start_supervised!({DB, ctx.db_opts})
    :ok = Tightbeam.Schema.ensure_all(ctx.db)

    Wakes.schedule(ctx.db, %{
      wake_id: "w_raw_assignment_target",
      session_key: "holder",
      owner_user_id: "carla",
      origin: "process:tightbeam",
      prompt: "Target now available",
      due_at: 4_102_444_800_000,
      sender_scheduled: true
    })

    for _ <- 1..2 do
      assert :ok = Tightbeam.RowReactions.recover(ctx.db)
      assert {:ok, [[^action_id, "accepted", nil]]} = DB.query(ctx.db, action_sql)
      assert Wakes.get(ctx.db, "w_raw_assignment_target").state == "canceled"
      assert Wakes.get(ctx.db, "w_raw_assignment_sibling").state == "pending"
    end

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT count(*) FROM wake_cancellations WHERE wakeId=?1", [
               "w_raw_assignment_target"
             ])

    {:ok, writer_off} = disp_assign(ctx, {:user, "carla"}, "holder", "Capture disabled", nil)
    assert {:ok, []} = DB.transaction(ctx.db, &raw_assignment_close(&1, writer_off.id))
    assert assignment_capture_events(ctx.db, writer_off.id) == []
  end

  for subtree <- [false, true] do
    @capture_scope_subtree subtree
    test "raw assignment rules use caller and record ownership with subtree_rules=#{subtree}",
         ctx do
      Application.put_env(:tightbeam, :subtree_rules, @capture_scope_subtree)
      on_exit(fn -> Application.delete_env(:tightbeam, :subtree_rules) end)

      bundle = Path.join(ctx.law_base, "identity/kungfu/capture-scope")
      File.mkdir_p!(Path.join(bundle, "archetypes"))
      File.mkdir_p!(Path.join(bundle, "rules"))
      File.write!(Path.join(bundle, "installed.toml"), """
      name = "capture-scope"
      paths = ["kungfu/capture-scope/archetypes/worker.toml", "kungfu/capture-scope/rules/change.toml"]
      """)

      File.write!(
        Path.join(bundle, "archetypes/worker.toml"),
        ~s(name = "worker"\nskills = []\nwhere = ["*"]\n)
      )

      File.write!(Path.join(bundle, "rules/change.toml"), """
      [[reaction]]
      name = "assignment-scope"
      family = "assignment-scope"
      archetypes = ["capture-scope.worker"]
      events = ["assignment_state_change"]
      when = true

      [[reaction.effects]]
      slot = "cancel"
      kind = "cancel_notice"
      when = true
      value = { wake_id = "w_capture_scope_missing" }
      """)

      Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
      assert Enum.any?(Rules.effective_snapshot().reactions, &(&1.owner == {:kungfu, "capture-scope"}))

      for key <- ["assignment-opener", "eligible-caller", "foreign-caller", "foreign-holder"],
          do: session(ctx.db, key, "carla")

      for key <- ["assignment-opener", "eligible-caller", "holder"] do
        assert {:ok, []} =
                 DB.query(ctx.db, "UPDATE sessions SET archetype='capture-scope.worker' WHERE sessionKey=?1", [key])
      end

      enable_assignment_capture(ctx)

      for {holder, principal_kind, principal_ref, expected} <- [
            {"holder", "session", "session:eligible-caller", 1},
            {"holder", "session", "session:foreign-caller", 0},
            {"holder", "user", "user:carla", 1},
            {"foreign-holder", "user", "user:carla", 0}
          ] do
        {:ok, card} =
          disp_assign(ctx, {:session, "assignment-opener"}, holder, "Scope fixture", nil)

        envelope = %{request_id: "req_assignment_scope", principal_kind: principal_kind, principal_ref: principal_ref}

        assert {:ok, []} =
                 Tightbeam.RequestContext.bind(envelope, fn ->
                   DB.transaction(ctx.db, &raw_assignment_close(&1, card.id))
                 end)

        assert {:ok, [["closed"]]} =
                 DB.query(ctx.db, "SELECT state FROM assignments WHERE id=?1", [card.id])

        events = assignment_capture_events(ctx.db, card.id)
        assert length(events) == expected

        if expected == 1 do
          [event] = events

          assert {:ok, [[1]]} =
                   DB.query(
                     ctx.db,
                     "SELECT count(*) FROM row_reaction_actions WHERE eventId=?1 AND slot='cancel'",
                     [event["id"]]
                   )
        end
      end
    end
  end

  @tag persistent_db: true
  test "writer-off retries tied assignment transitions in their durable insertion order", ctx do
    {:ok, card} = disp_assign(ctx, {:user, "carla"}, "holder", "Tied transitions", nil)

    File.write!(Path.join(ctx.law_base, "identity/rules/assignment-order.toml"), """
    [[reaction]]
    name = "assignment-order"
    family = "assignment-order"
    policy_context = "organization"
    archetypes = ["*"]
    events = ["assignment_state_change"]
    when = true

    [[reaction.effects]]
    slot = "cancel"
    kind = "cancel_notice"
    when = true
    value = { wake_id = { op = "if", args = [{ op = "eq", args = [{ ref = "event.sourceAfter.state" }, "closed"] }, "w_order_close", "w_order_reopen"] } }
    """)

    Rules.load!(ctx.law_base, Map.keys(ctx.handlers))
    refute Tightbeam.FeatureFlags.read(:row_reaction_work_item_state_capture)

    # Use fixed source IDs and one timestamp to force the old ID sort to
    # reverse the pair. The managed-trigger tests cover physical staging.
    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               raw_assignment_close(txn, card.id)
               assignment_order_event(txn, card.id, "z_first", "open", "closed")

               Txn.q(
                 txn,
                 """
                 UPDATE assignments SET state='open',outcome=NULL,closedAt=NULL,
                       closedBySession=NULL,closingAttestId=NULL
                 WHERE id=?1
                 """,
                 [card.id]
               )

               assignment_order_event(txn, card.id, "a_second", "closed", "open")
               :ok
             end)

    assert {:ok, [[2]]} =
             DB.query(ctx.db, "SELECT count(*) FROM row_reaction_actions WHERE family='assignment-order' AND status='pending'")

    stop_supervised!(DB)
    start_supervised!({DB, ctx.db_opts})
    :ok = Tightbeam.Schema.ensure_all(ctx.db)

    assert :ok =
             DB.execute(ctx.db, """
             CREATE TEMP TABLE assignment_retry_order (seq INTEGER PRIMARY KEY, eventId TEXT);
             CREATE TEMP TRIGGER assignment_retry_accepted
             AFTER UPDATE OF status ON main.row_reaction_actions
             WHEN OLD.status='pending' AND NEW.status='accepted' AND NEW.family='assignment-order'
             BEGIN INSERT INTO assignment_retry_order(eventId) VALUES(NEW.eventId); END;
             """)

    for wake_id <- ["w_order_close", "w_order_reopen"] do
      Wakes.schedule(ctx.db, %{
        wake_id: wake_id,
        session_key: "holder",
        owner_user_id: "carla",
        origin: "process:tightbeam",
        prompt: "Target now available",
        due_at: 4_102_444_800_000,
        sender_scheduled: true
      })
    end

    for _ <- 1..2, do: assert(:ok == Tightbeam.RowReactions.recover(ctx.db))

    assert {:ok, [[first], [second]]} =
             DB.transaction(ctx.db, fn txn ->
               Txn.q(txn, "SELECT eventId FROM temp.assignment_retry_order ORDER BY seq")
             end)

    assert String.ends_with?(first, ":z_first")
    assert String.ends_with?(second, ":a_second")
  end

  defp assignment_order_event(txn, id, occurrence, before_state, after_state) do
    Tightbeam.RowReactions.observe_assignment_state_in_txn(txn, id, %{
      kind: "row_capture",
      id: occurrence,
      at: 1_000,
      principal: {:process, "tightbeam"},
      before: %{"state" => before_state},
      after: %{"state" => after_state}
    })
  end

  defp enable_assignment_capture(ctx) do
    Application.put_env(:tightbeam, :row_reaction_work_item_state_capture, true)
    on_exit(fn -> Application.delete_env(:tightbeam, :row_reaction_work_item_state_capture) end)
    assert :ok = Tightbeam.RowReactions.Capture.install(ctx.db)
  end

  defp raw_assignment_close(txn, id) do
    attest_id = "att_fixture_#{id}"

    Txn.q(
      txn,
      """
      INSERT INTO attests(id,assignmentId,kind,bySession,ts)
      SELECT ?2,id,'completion',holderKey,1 FROM assignments WHERE id=?1
      """,
      [id, attest_id]
    )

    Txn.q(
      txn,
      """
      UPDATE assignments SET state='closed',outcome='completed',closedAt=1,
        closedBySession=holderKey,closingAttestId=?2
      WHERE id=?1
      """,
      [id, attest_id]
    )
  end

  defp assignment_capture_events(db, id) do
    assert {:ok, rows} =
             DB.query(
               db,
               """
               SELECT event FROM row_reaction_events
               WHERE json_extract(event,'$.kind')='assignment_state_change'
                 AND json_extract(event,'$.assignmentId')=?1
               """,
               [id]
             )

    Enum.map(rows, fn [event] -> JSON.decode!(event) end)
  end

  defp terminal_assignment_events(db, id) do
    assert {:ok, rows} =
             DB.query(
               db,
               """
               SELECT eventId FROM row_reaction_events
               WHERE json_extract(event,'$.kind')='assignment'
                 AND json_extract(event,'$.terminal.assignment_id')=?1
               """,
               [id]
             )

    List.flatten(rows)
  end

  defp create(ctx, principal, params) do
    ctx.handlers["work-item-create"].(work_item_call("work-item-create", principal, params))
  end

  defp dispose(ctx, verb, principal, id, extra \\ %{}) do
    params = Map.put(extra, :work_item_id, id)
    ctx.handlers[verb].(work_item_call(verb, principal, params))
  end

  defp get(ctx, id),
    do:
      ctx.handlers["work-item-get"].(
        work_item_call("work-item-get", {:user, "carla"}, %{work_item_id: id})
      )

  defp await_item_assignments(db, id, attempts \\ 100) do
    {:ok, rows} = DB.query(db, "SELECT id,holderKey FROM assignments WHERE workItemId=?1", [id])

    case rows do
      [] when attempts > 0 ->
        Process.sleep(20)
        await_item_assignments(db, id, attempts - 1)

      _ ->
        rows
    end
  end

  defp list(ctx),
    do: ctx.handlers["work-item-list"].(work_item_call("work-item-list", {:user, "carla"}, %{}))

  defp update(ctx, id, patch),
    do:
      ctx.handlers["work-item-update"].(
        work_item_call("work-item-update", {:user, "carla"}, Map.put(patch, :work_item_id, id))
      )

  defp work_item_call(verb, principal, params) do
    %{
      verb: verb,
      origin: origin(principal),
      principal: principal,
      session_key: nil,
      params: params
    }
  end

  defp disp_assign(ctx, principal, holder, subject, work_item_id, opts \\ []) do
    Dispatch.dispatch(
      ctx.db,
      ctx.handlers,
      assign_call(principal, holder, subject, work_item_id, opts)
    )
  end

  defp assign_call(principal, holder, subject, work_item_id, opts \\ []) do
    params =
      %{subject: subject, work_item_id: work_item_id, effect_kind: "coordination"}
      |> maybe_put(:idempotency_key, opts[:key])

    %{
      verb: "assign",
      origin: origin(principal),
      principal: principal,
      session_key: holder,
      target_role: nil,
      role_fallback: false,
      supervision_interval_ms: 1_000,
      params: params
    }
  end

  defp disp_dispatch(ctx, principal, holder, subject, work_item_id, opts \\ []) do
    params =
      %{
        subject: subject,
        brief: "Implement #{subject}.",
        work_item_id: work_item_id,
        effect_kind: "coordination"
      }
      |> maybe_put(:idempotency_key, opts[:key])

    call = %{
      verb: "dispatch",
      origin: origin(principal),
      principal: principal,
      session_key: holder,
      target_role: nil,
      role_fallback: false,
      supervision_interval_ms: 1_000,
      params: params
    }

    Dispatch.dispatch(ctx.db, ctx.handlers, call)
  end

  defp complete(ctx, holder, assignment_id), do: attest(ctx, holder, assignment_id, "completion")

  defp cannot_proceed(ctx, holder, assignment_id) do
    Assignments.__handle__(ctx.db, "attest", %{
      verb: "attest",
      origin: "agent:#{holder}",
      principal: {:session, holder},
      session_key: nil,
      params: %{
        assignment_id: assignment_id,
        kind: "cannot-proceed",
        note: "fixture requires opener disposition"
      }
    })
  end

  defp attest(ctx, holder, assignment_id, kind) do
    Assignments.__handle__(ctx.db, "attest", %{
      verb: "attest",
      origin: "agent:#{holder}",
      principal: {:session, holder},
      session_key: nil,
      params: %{assignment_id: assignment_id, kind: kind}
    })
  end

  defp revoke(ctx, assignment_id) do
    Assignments.__handle__(ctx.db, "revoke-assignment", %{
      verb: "revoke-assignment",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{assignment_id: assignment_id, reason: "test disposition"}
    })
  end

  defp deliver_bracket_wake(db, wake) do
    {:ok, result} =
      DB.transaction(db, fn txn ->
        Gateway.deliver_prompt_in_txn(txn, wake.session_key, wake.origin, wake.prompt,
          wake_id: wake.wake_id,
          sender: wake.origin,
          target_gate: wake,
          fire_wake_in_txn: true
        )
      end)

    case result do
      {:staged, %{wake_id: source_wake_id}} ->
        finish_delivery_queue(db, wake.session_key)
        _ = NoticeBatcher.recover(db, System.system_time(:millisecond) + 60_000)
        [%{delivery_wake_id: carrier_wake_id}] = NoticeBatcher.source_refs(db, source_wake_id)
        carrier = Wakes.get(db, carrier_wake_id)

        # Recovery has already committed the actual carrier turn. Replaying
        # that carrier must return its existing turn, never append again.
        assert {:ok, {:duplicate, %{wake_id: ^carrier_wake_id, turn_seq: turn_seq}}} =
                 DB.transaction(db, fn txn ->
                   Gateway.deliver_prompt_in_txn(
                     txn,
                     carrier.session_key,
                     carrier.origin,
                     carrier.prompt,
                     wake_id: carrier.wake_id,
                     sender: carrier.origin,
                     target_gate: carrier,
                     fire_wake_in_txn: true
                   )
                 end)

        assert {:ok, [[^turn_seq]]} =
                 DB.query(db, "SELECT seq FROM turns WHERE wakeId=?1", [carrier_wake_id])

        assert source_wake_id in Enum.map(Wakes.digest_members(db, carrier_wake_id), & &1.wake_id)
        assert Wakes.get(db, source_wake_id).state == "fired"
        assert Wakes.get(db, carrier_wake_id).state == "fired"
        finish_delivery_queue(db, carrier.session_key)
        :ok = Wakes.reconcile_delivered_sources(db, carrier.session_key, carrier_wake_id)
        :ok = WorkItems.reconcile_delivered_brackets(db, carrier.session_key, carrier_wake_id)

      {:appended, _, _, _} ->
        finish_delivery_queue(db, wake.session_key)
        :ok = Wakes.reconcile_delivered_sources(db, wake.session_key, wake.wake_id)
        :ok = WorkItems.reconcile_delivered_brackets(db, wake.session_key, wake.wake_id)

      other ->
        flunk("expected bracket wake delivery, got: #{inspect(other)}")
    end
  end

  defp finish_delivery_queue(db, session_key) do
    case Ledger.claim_next(db, session_key, "work-item-bracket-fixture") do
      {:ok, turn} ->
        assert :ok =
                 Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)

        finish_delivery_queue(db, session_key)

      :none ->
        :ok

      other ->
        flunk("expected an idle bracket delivery queue, got: #{inspect(other)}")
    end
  end

  defp routing_wake_id(db, id), do: column(db, id, "routingWakeId")
  defp slate_wake_id(db, id), do: column(db, id, "slateWakeId")

  defp column(db, id, name) do
    {:ok, [[value]]} = DB.query(db, "SELECT #{name} FROM work_items WHERE id = ?1", [id])
    value
  end

  defp item_wake_count(db, work_item_id) do
    {:ok, [[count]]} =
      DB.query(
        db,
        "SELECT count(*) FROM wakes WHERE work_item_id = ?1 AND state = 'pending'",
        [work_item_id]
      )

    count
  end

  defp cancellation(db, wake_id) do
    {:ok, [row]} =
      DB.query(
        db,
        """
        SELECT requesterId,reasonKind,causalSourceKind,causalSourceId,
               outcomeKind,dispositionKind,dispositionId,primaryWorkKind,
               primaryWorkId,workImpactKind,livenessTriggerKind,
               livenessTriggerId,actionNeeded
        FROM wake_cancellations WHERE wakeId=?1
        """,
        [wake_id]
      )

    row
  end

  defp work_item_count(db) do
    {:ok, [[count]]} = DB.query(db, "SELECT count(*) FROM work_items")
    count
  end

  defp doorbell_count(db, work_item_id) do
    {:ok, [[count]]} =
      DB.query(
        db,
        "SELECT count(*) FROM work_item_events WHERE workItemId = ?1 AND kind = 'metadata'",
        [work_item_id]
      )

    count
  end

  defp assignment_state(db, id) do
    {:ok, [[state]]} = DB.query(db, "SELECT state FROM assignments WHERE id = ?1", [id])
    state
  end

  defp effort_state(db, assignment_id) do
    {:ok, rows} =
      DB.query(
        db,
        "SELECT state FROM effort_checkin_generations WHERE assignmentId = ?1 ORDER BY generation DESC LIMIT 1",
        [assignment_id]
      )

    case rows do
      [[state]] -> state
      [] -> nil
    end
  end

  defp item_ids(%{items: items}), do: Enum.map(items, & &1.workItem.id)

  # Register a work-state subscriber for a user. Each subscriber is its own
  # process because attribution is the subject here — which user's board a
  # doorbell reached — and `ConnRegistry` addresses a subscriber only by pid.
  defp observe(user_id) do
    observer = start_supervised!({Observer, []}, id: {:observer, user_id})

    {:ok, _, _} =
      Tightbeam.ConnRegistry.register(Tightbeam.ConnRegistry, %{
        pid: observer,
        user_id: user_id,
        device_id: "obs-#{user_id}",
        is_admin: false,
        subscriptions: MapSet.new(["work_state"])
      })

    observer
  end

  defp load_rules(ctx, toml) do
    base = Path.join(System.tmp_dir!(), "tb-brackets-rules-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, "identity/rules"))
    File.write!(Path.join(base, "identity/rules/statute.toml"), toml)
    Tightbeam.TerminalReactionFixture.load_work_items!(base, Map.keys(ctx.handlers))
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp origin({:user, user}), do: "user:#{user}"
  defp origin({:session, session}), do: "agent:#{session}"

  defp session(db, key, owner) do
    Org.create(db, %{
      session_key: key,
      display_name: key,
      kind: if(key == Org.personal_session_key(owner), do: "main", else: "custom"),
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable"),
      host: "lab1"
    })
  end
end
