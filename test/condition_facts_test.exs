defmodule Tightbeam.ConditionFactsTest do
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
    ConditionFacts,
    ConnRegistry,
    DB,
    EventLog,
    Gateway,
    Ledger,
    Org,
    Projection,
    Rules,
    Wakes
  }

  defmodule LaneDoorbell do
    use GenServer

    def start_link(parent),
      do: GenServer.start_link(__MODULE__, parent, name: Tightbeam.LaneManager)

    def init(parent), do: {:ok, parent}

    def handle_call({:ensure_lane, session_key}, _from, parent) do
      send(parent, {:lane_nudged, session_key})
      {:reply, :ok, parent}
    end
  end

  defmodule FactNudgeSpy do
    use GenServer

    def start_link(parent), do: GenServer.start_link(__MODULE__, parent)

    def init(parent), do: {:ok, parent}

    def handle_call({:fire_matching, fact_id}, _from, parent) do
      send(parent, {:fire_matching, fact_id})
      {:reply, :ok, parent}
    end
  end

  setup do
    db = :"condition_db_#{System.unique_integer([:positive])}"
    scheduler = :"condition_scheduler_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = Tightbeam.Schema.ensure_all(db)

    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('carla', 0, 1)"
      )

    Rules.load!(
      Path.join(System.tmp_dir!(), "condition-rules-#{System.unique_integer([:positive])}"),
      []
    )

    session =
      Org.create(db, %{
        session_key: "agent:condition:app",
        display_name: "Condition target",
        owner_user_id: "carla",
        origin: "user:carla",
        archetype: "default",
        host: "testhost",
        harness: "claude",
        provider: "anthropic",
        model: Model.new("fable")
      })

    start_supervised!({ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({LaneDoorbell, self()})

    deliver = fn wake ->
      Gateway.deliver_prompt(wake.session_key, wake.origin, wake.prompt,
        db: db,
        wake_id: wake.wake_id,
        sender: wake.origin,
        target_gate: if(wake.target_gate == 0, do: nil, else: wake),
        fire_wake_in_txn: wake.origin == "process:tightbeam",
        conn_registry: ConnRegistry,
        lane_manager: Tightbeam.LaneManager,
        wake_scheduler: scheduler
      )
    end

    start_supervised!(
      {Wakes, db: db, name: scheduler, tick_ms: 60_000, batch: 2, deliver: deliver}
    )

    %{db: db, scheduler: scheduler, session: session}
  end

  test "one malformed wake does not roll back recognition of another wake for the same fact",
       ctx do
    attrs = %{
      session_key: ctx.session.session_key,
      origin: "user:carla",
      prompt: "ready",
      due_at: System.system_time(:millisecond) + 60_000,
      condition_kind: "isolation-ready",
      condition_after_id: 0
    }

    bad = Wakes.schedule(ctx.db, attrs)
    good = Wakes.schedule(ctx.db, attrs)

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE wakes SET recognitionTransition='{' WHERE wakeId=?1", [
               bad.wake_id
             ])

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} =
                 DB.transaction(ctx.db, fn txn ->
                   [[id]] =
                     DB.Txn.q(
                       txn,
                       "INSERT INTO condition_facts(ts,kind,origin) VALUES (1,'isolation-ready','user:carla') RETURNING id"
                     )

                   Wakes.recognize_condition_fact_in_txn(txn, id)
                 end)
      end)

    assert log =~ bad.wake_id
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert Wakes.get(ctx.db, good.wake_id).fired_at != nil

    assert {:ok, [["pending", nil, "{"]]} =
             DB.query(
               ctx.db,
               "SELECT state,firedAt,recognitionTransition FROM wakes WHERE wakeId=?1",
               [bad.wake_id]
             )

    assert {:ok, [[count]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE sessionKey=?1", [
               ctx.session.session_key
             ])

    assert count > 0
  end

  test "Firehose condition Dispatch files once and replays observation only", ctx do
    alias Tightbeam.{Dispatch, Firehose.Hub}
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})
    handlers = Gateway.handlers(%{db: ctx.db, wake_scheduler: ctx.scheduler})

    call = %{
      verb: "condition",
      origin: "user:carla",
      principal: {:user, "carla"},
      session_key: nil,
      params: %{
        kind: "fixture-ready",
        scope: "synthetic",
        idempotency_key: "condition-publication"
      }
    }

    assert {:ok, fact} = Dispatch.dispatch(ctx.db, handlers, call)
    assert fact.kind == "fixture-ready"
    assert fact.scope == "synthetic"
    sync_firehose(ctx, hub)
    assert_received {:firehose_notice, %{"class" => "verb.accepted"}}

    assert_received {:firehose_notice,
                     %{
                       "class" => "condition_fact.filed",
                       "refs" => %{"factId" => fact_id},
                       "payload" => payload
                     }}

    assert fact_id == fact.fact_id
    assert payload["id"] == fact.fact_id
    refute Map.has_key?(payload, "factId")
    assert payload["rowVersion"] == fact.fact_id
    assert {:ok, ^fact} = Dispatch.dispatch(ctx.db, handlers, call)
    sync_firehose(ctx, hub)
    assert_received {:firehose_notice, %{"class" => "verb.accepted"}}
    refute_received {:firehose_notice, _}

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM condition_facts WHERE kind='fixture-ready'")

    assert {:ok, [["carla"]]} =
             DB.query(ctx.db, "SELECT ownerUserId FROM condition_facts WHERE id=?1", [
               fact.fact_id
             ])

    assert {:ok, []} = DB.query(ctx.db, "PRAGMA foreign_key_check")
  end

  test "Firehose cancellation emits once and preserves rollback and authorization", ctx do
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: ctx.session.session_key,
        origin: "user:carla",
        prompt: "Cancel fixture",
        due_at: System.system_time(:millisecond) + 60_000
      })

    command = %{
      wake_id: wake.wake_id,
      expected_origin: "user:carla",
      requester: %{kind: "user", id: "carla"},
      reason_kind: "requester_withdrew",
      causal_source: %{
        kind: "verb_call",
        accepted_event: %{origin: "user:carla", session_key: nil, principal: {:user, "carla"}}
      },
      outcome: %{kind: "no_replacement"}
    }

    assert {:ok, false} =
             DB.transaction(ctx.db, fn txn ->
               Wakes.cancel_in_txn(txn, %{command | expected_origin: "user:other"})
             end)

    sync_firehose(ctx, hub)
    refute_received {:firehose_notice, _}

    assert {:error, %RuntimeError{message: "rollback cancel"}} =
             DB.transaction(ctx.db, fn txn ->
               assert {:accepted_in_txn, _, %{canceled: true}} = Wakes.cancel_in_txn(txn, command)
               raise "rollback cancel"
             end)

    assert Wakes.get(ctx.db, wake.wake_id).state == "pending"

    assert {:ok, [[0]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1", [
               wake.wake_id
             ])

    sync_firehose(ctx, hub)
    refute_received {:firehose_notice, _}

    assert {:ok, {:accepted_in_txn, event_id, %{canceled: true}}} =
             DB.transaction(ctx.db, fn txn -> Wakes.cancel_in_txn(txn, command) end)

    assert event_id > 0
    sync_firehose(ctx, hub)
    assert_received {:firehose_notice, %{"class" => "wake.canceled", "payload" => payload}}
    assert payload["wakeId"] == wake.wake_id
    assert payload["state"] == "canceled"
    assert {:ok, false} = DB.transaction(ctx.db, fn txn -> Wakes.cancel_in_txn(txn, command) end)
    sync_firehose(ctx, hub)
    refute_received {:firehose_notice, _}

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wake_cancellations WHERE wakeId=?1", [
               wake.wake_id
             ])

    assert turn_count(ctx.db, wake.wake_id) == 0
    assert {:ok, []} = DB.query(ctx.db, "PRAGMA foreign_key_check")
  end

  test "Firehose condition publication keeps tenant matching and one queued delivery", ctx do
    alias Tightbeam.Firehose.Hub
    hub = start_supervised!({Hub, name: Hub})
    :ok = Hub.register(hub, self(), %{mode: :all, db: ctx.db, user_id: "carla", is_admin: false})

    assert {:ok, _} =
             DB.query(ctx.db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES('other',0,1)")

    wake = condition_wake(ctx, "deployment-ready", "fixture")

    wrong =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "deployment-ready",
        scope: "fixture",
        origin: "user:other",
        owner_user_id: "other"
      })

    assert is_integer(wrong.fact_id)
    assert Wakes.get(ctx.db, wake.wake_id).state == "pending"
    assert turn_count(ctx.db, wake.wake_id) == 0
    sync_firehose(ctx, hub)
    refute_received {:firehose_notice, _}

    matched =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "deployment-ready",
        scope: "fixture",
        origin: "user:carla",
        owner_user_id: "carla"
      })

    assert is_integer(matched.fact_id)
    sync_firehose(ctx, hub)

    assert_received {:firehose_notice, %{"class" => "wake.fired", "payload" => fired_payload}}
    assert fired_payload["wakeId"] == wake.wake_id
    assert fired_payload["state"] == "pending"
    assert fired_payload["firedBy"] == "condition"

    assert_received {:firehose_notice,
                     %{"class" => "session.updated", "payload" => session_payload}}

    assert session_payload["sessionKey"] == ctx.session.session_key
    assert session_payload["mechanicalStatus"] == "running"

    assert_received {:firehose_notice, %{"class" => "wake.fired", "payload" => carrier_payload}}
    assert carrier_payload["digest"] == true
    assert carrier_payload["deliveryStatus"] == "queued"

    assert_received {:firehose_notice,
                     %{"class" => "message.created", "payload" => message_payload}}

    assert message_payload["sessionKey"] == ctx.session.session_key
    assert message_payload["sender"] == "process:tightbeam"
    assert message_payload["content"] =~ "re-adjudicate"
    assert message_payload["content"] =~ "sender=agent:owner"

    # Carrier admission publishes its turn and message before completing the source.
    assert_received {:firehose_notice, %{"class" => "wake.fired", "payload" => payload}}
    assert payload["wakeId"] == wake.wake_id
    assert payload["state"] == "fired"
    assert payload["firedBy"] == "condition"
    assert_received {:lane_nudged, key}
    assert key == ctx.session.session_key

    assert [
             %{
               member_state: "included",
               batch_state: "delivered",
               delivery_wake_id: carrier_id
             }
           ] = Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id)

    assert turn_count(ctx.db, wake.wake_id) == 0

    assert {:ok, [[seq, "queued", ^key]]} =
             DB.query(ctx.db, "SELECT seq,status,sessionKey FROM turns WHERE wakeId=?1", [
               carrier_id
             ])

    assert :ok = Wakes.fire_matching(ctx.scheduler, matched.fact_id)
    sync_firehose(ctx, hub)
    refute_received {:firehose_notice, _}
    refute_received {:lane_nudged, _}

    assert [
             %{
               member_state: "included",
               batch_state: "delivered",
               delivery_wake_id: ^carrier_id
             }
           ] = Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id)

    assert turn_count(ctx.db, wake.wake_id) == 0

    assert {:ok, [[^seq, "queued", ^key]]} =
             DB.query(ctx.db, "SELECT seq,status,sessionKey FROM turns WHERE wakeId=?1", [
               carrier_id
             ])

    assert {:ok, []} = DB.query(ctx.db, "PRAGMA foreign_key_check")
  end

  # A filing's follow-up recognizes the fact it filed; the durable turn
  # commits with that, and the delivery (publication and lane nudge) follows.
  # Stored as data and stopped after commit, it replays under a later build:
  # the waiting wake fires and its delivery is made. The closure row from the
  # same site is refused by that build.
  test "a filing stopped after commit recognizes its fact and delivers under a later build",
       ctx do
    import ExUnit.CaptureLog
    alias Tightbeam.FollowUpReplay
    alias Tightbeam.Recognition.{ConditionFactRecognition, TransitionCodec}

    # The caller's scheduler nudge is observed, not acted on, so only the
    # follow-up fires the wake.
    nudges = start_supervised!({FactNudgeSpy, self()}, id: :nudges)

    file = fn server, scope ->
      ConditionFacts.file(server, nudges, %{
        kind: "deploy-succeeded",
        scope: scope,
        origin: "process:ci",
        owner_user_id: ctx.session.owner_user_id
      })
    end

    data_wake = direct_condition_wake(ctx, "deploy-succeeded", "prod")
    closure_wake = direct_condition_wake(ctx, "deploy-succeeded", "canary")
    {:ok, _} = DB.query(ctx.db, "DELETE FROM pending_recognition")

    FollowUpReplay.data_rows!(true)
    proxy = start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: :data_filing)
    {%{fact_id: data_fact}, _log} = with_log(fn -> file.(proxy, "prod") end)

    FollowUpReplay.data_rows!(false)
    closure_proxy = start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: :closure_filing)
    {%{fact_id: closure_fact}, _log} = with_log(fn -> file.(closure_proxy, "canary") end)

    # Both are owed; neither wake has fired or been delivered.
    assert [[2, payload, 0, 0], [1, closure_payload, 0, 0]] =
             owed = FollowUpReplay.pending(ctx.db)

    refute payload =~ "Elixir."

    assert %{
             "kind" => "condition-fact-recognition",
             "source" => source,
             "facts" => %{"factIds" => [^data_fact], "transitions" => encoded}
           } = JSON.decode!(payload)

    assert source =~ "condition_fact:#{data_fact}"

    assert [%{domain: "condition_fact", row_id: ^data_fact}] =
             TransitionCodec.decode!(encoded)

    md5 = ConditionFacts.module_info(:md5)

    assert {ConditionFacts, ^md5, callback, %{fact_id: ^closure_fact}, [transition], true} =
             :erlang.binary_to_term(closure_payload)

    assert :erlang.fun_info(callback, :module) == {:module, ConditionFacts}
    assert %{domain: "condition_fact", row_id: ^closure_fact} = transition
    drain_lane_nudges()

    FollowUpReplay.later_build!(
      ConditionFacts,
      FollowUpReplay.source_path("lib/tightbeam/condition_facts.ex")
    )

    FollowUpReplay.later_build!(
      ConditionFactRecognition,
      FollowUpReplay.source_path("lib/tightbeam/recognition/condition_fact_recognition.ex")
    )

    # Untouched through the rebuild.
    assert FollowUpReplay.pending(ctx.db) == owed
    assert Wakes.get(ctx.db, data_wake.wake_id).state == "pending"
    assert Wakes.get(ctx.db, closure_wake.wake_id).state == "pending"

    # Both due once, then one worker pass per row.
    :ok = DB.execute(ctx.db, "UPDATE pending_recognition SET nextAt=0")
    retry = :sys.get_state(GenServer.whereis(ctx.db)).retry

    capture_log(fn ->
      for _row <- 1..2 do
        send(retry, :retry)
        :sys.get_state(retry, 30_000)
      end
    end)

    # The data row fired its wake and made its delivery, once.
    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, data_wake.wake_id)
    session_key = ctx.session.session_key
    assert_received {:lane_nudged, ^session_key}
    refute_received {:lane_nudged, _}
    assert turn_count(ctx.db, data_wake.wake_id) == 1

    # The closure row is refused by the later build; its wake still waits.
    assert [[1, ^closure_payload, 1, 0]] = FollowUpReplay.pending(ctx.db)

    assert {:ok, [["recognition", "build-changed"]]} =
             DB.query(ctx.db, "SELECT errorClass,errorCode FROM pending_recognition_failures")

    assert Wakes.get(ctx.db, closure_wake.wake_id).state == "pending"
  end

  # A filing whose inline delivery fails exits to its caller before the
  # scheduler is nudged, under either setting: the caller makes the delivery,
  # as it always has.
  test "an inline delivery that fails reaches the caller before its nudge, under either setting",
       ctx do
    alias Tightbeam.FollowUpReplay

    refuse_publication!()

    for setting <- [false, true] do
      scope = "inline-#{setting}"
      wake = direct_condition_wake(ctx, "deploy-succeeded", scope)
      FollowUpReplay.data_rows!(setting)
      spy = start_supervised!({FactNudgeSpy, self()}, id: {:spy, setting})

      assert {_reason, _} =
               catch_exit(
                 ConditionFacts.file(ctx.db, spy, %{
                   kind: "deploy-succeeded",
                   scope: scope,
                   origin: "process:ci",
                   owner_user_id: ctx.session.owner_user_id
                 })
               )

      # The durable turn is committed and the row settled; the nudge never ran.
      assert %{state: "fired"} = Wakes.get(ctx.db, wake.wake_id)
      assert turn_count(ctx.db, wake.wake_id) == 1
      assert {:ok, []} = DB.query(ctx.db, "SELECT id FROM pending_recognition")
      refute_received {:fire_matching, _}
    end
  end

  # The guarantee: the direct turn, its receipt and the wake's firedAt commit
  # together, once. Publishing and nudging the lane follow that commit and are
  # best effort. Interrupted between the two, a replay finds the wake fired,
  # recognizes nothing and settles the row: one turn, no duplicate.
  test "a delivery interrupted after its turn commits leaves one turn and no duplicate, under either setting",
       ctx do
    alias Tightbeam.FollowUpReplay
    nudges = start_supervised!({FactNudgeSpy, self()}, id: :interrupt_nudges)

    for setting <- [false, true] do
      scope = "interrupted-#{setting}"
      wake = direct_condition_wake(ctx, "deploy-succeeded", scope)
      {:ok, _} = DB.query(ctx.db, "DELETE FROM pending_recognition")
      FollowUpReplay.data_rows!(setting)
      proxy = start_supervised!({FollowUpReplay.EffectRefusal, ctx.db}, id: {:interrupt, setting})

      {_filed, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          ConditionFacts.file(proxy, nudges, %{
            kind: "deploy-succeeded",
            scope: scope,
            origin: "process:ci",
            owner_user_id: ctx.session.owner_user_id
          })
        end)

      assert [[_version, _payload, 0, 0]] = FollowUpReplay.pending(ctx.db)
      assert Wakes.get(ctx.db, wake.wake_id).state == "pending"

      # The replay commits the turn; its delivery is then interrupted.
      registry = refuse_publication!()
      drain_lane_nudges()
      replay_pass(ctx.db)

      assert {:ok, [[seq, "queued"]]} =
               DB.query(ctx.db, "SELECT seq,status FROM turns WHERE wakeId=?1", [wake.wake_id])

      fired = Wakes.get(ctx.db, wake.wake_id)
      assert %{state: "fired", delivered_turn_seq: ^seq, fired_at: fired_at} = fired
      assert is_integer(fired_at)
      assert [[_, _, 1, 0]] = FollowUpReplay.pending(ctx.db)
      refute_received {:lane_nudged, _}

      # Recovered: nothing is recognized again, no delivery is made and the
      # row settles. The wake and its single turn are unchanged.
      restore_publication!(registry)
      replay_pass(ctx.db)
      assert FollowUpReplay.pending(ctx.db) == []

      assert %{state: "fired", delivered_turn_seq: ^seq, fired_at: ^fired_at} =
               Wakes.get(ctx.db, wake.wake_id)

      assert {:ok, [[^seq, "queued"]]} =
               DB.query(ctx.db, "SELECT seq,status FROM turns WHERE wakeId=?1", [wake.wake_id])

      refute_received {:lane_nudged, _}

      # The lane's recovery discovers that same turn and claims it once.
      session_key = ctx.session.session_key

      assert {:ok, %{seq: ^seq} = claimed} =
               Ledger.claim_next(ctx.db, session_key, "interrupt-recovery")

      refute match?({:ok, %{seq: ^seq}}, Ledger.claim_next(ctx.db, session_key, "again"))
      :ok = Ledger.finish(ctx.db, seq, "delivered", nil, owner_lease: claimed.owner_lease)
      assert turn_count(ctx.db, wake.wake_id) == 1
    end
  end

  for data_rows <- [false, true] do
    @generic_notice_data_rows data_rows

    test "interrupted condition delivery preserves generic notice retry multiplicity with data rows #{data_rows}",
         ctx do
      alias Tightbeam.FollowUpReplay
      FollowUpReplay.data_rows!(@generic_notice_data_rows)

      base_dir =
        Path.join(System.tmp_dir!(), "condition-notices-#{System.unique_integer([:positive])}")

      rules_dir = Path.join(base_dir, "identity/rules")
      File.mkdir_p!(rules_dir)

      on_exit(fn ->
        Rules.load!(Path.join(base_dir, "unloaded"), [])
        File.rm_rf!(base_dir)
      end)

      target = ctx.session.session_key

      toml =
        for {name, key} <- [
              {"condition-observe", ""},
              {"condition-keyed", ~s(idempotency_key = "deploy")}
            ],
            into: "" do
          """
          [[rule]]
          name = "#{name}"
          verb = "condition"
          edges = ["row-commit"]
          effect = "notice"
          text = "Observe a deploy fact"
          archetypes = ["*"]
          deny_when = [{ fact = "condition_fact.kind", op = "eq", value = "deploy-succeeded" }]

          [rule.notice]
          target_session = "#{target}"
          prompt = "Deploy observed."
          #{key}
          """
        end

      File.write!(Path.join(rules_dir, "notice.toml"), toml)
      assert [_, _] = Rules.load!(base_dir, ["condition"])
      :ok = Wakes.activate_wait_recognition(ctx.db)

      scope = "generic-notice-retry"
      waiting = direct_condition_wake(ctx, "deploy-succeeded", scope)
      nudges = start_supervised!({FactNudgeSpy, self()}, id: :notice_nudges)
      proxy = start_supervised!({FollowUpReplay.EffectRefusal, ctx.db})

      {%{fact_id: _}, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          ConditionFacts.file(proxy, nudges, %{
            kind: "deploy-succeeded",
            scope: scope,
            origin: "process:ci",
            owner_user_id: ctx.session.owner_user_id
          })
        end)

      query =
        "SELECT wakeId FROM wakes WHERE origin IN ('remedy:condition-observe','remedy:condition-keyed')"

      assert {:ok, []} = DB.query(ctx.db, query)
      assert [[_, _, 0, 0]] = FollowUpReplay.pending(ctx.db)

      registry = refuse_publication!()
      replay_pass(ctx.db)
      assert [[_, _, 1, 0]] = FollowUpReplay.pending(ctx.db)
      assert {:ok, [[_], [_]]} = DB.query(ctx.db, query)
      restore_publication!(registry)

      assert {:ok, [[unkeyed_id]]} =
               DB.query(
                 ctx.db,
                 "SELECT wakeId FROM wakes WHERE origin='remedy:condition-observe'"
               )

      assert {:ok, [[keyed_id]]} =
               DB.query(ctx.db, "SELECT wakeId FROM wakes WHERE origin='remedy:condition-keyed'")

      assert keyed_id ==
               "w_rule_" <>
                 Base.encode16(
                   :crypto.hash(:sha256, ["condition-keyed", <<0>>, target, <<0>>, "deploy"]),
                   case: :lower
                 )

      keyed = Wakes.get(ctx.db, keyed_id)
      first = Wakes.get(ctx.db, unkeyed_id)
      replay_pass(ctx.db)
      assert FollowUpReplay.pending(ctx.db) == []
      assert Wakes.get(ctx.db, keyed_id) == keyed
      assert Wakes.get(ctx.db, unkeyed_id) == first

      assert {:ok, [[second_id, ^target, "Deploy observed.", second_due]]} =
               DB.query(
                 ctx.db,
                 """
                 SELECT wakeId,sessionKey,prompt,dueAt FROM wakes
                 WHERE origin='remedy:condition-observe' AND wakeId<>?1
                 """,
                 [unkeyed_id]
               )

      assert second_id != unkeyed_id
      assert second_due >= first.due_at
      assert {:ok, [[_], [_], [_]]} = DB.query(ctx.db, query)
      assert turn_count(ctx.db, waiting.wake_id) == 1
    end
  end

  defp replay_pass(db) do
    retry = :sys.get_state(GenServer.whereis(db)).retry
    :ok = DB.execute(db, "UPDATE pending_recognition SET nextAt=0 WHERE flagged=0")

    ExUnit.CaptureLog.capture_log(fn ->
      send(retry, :retry)
      :sys.get_state(retry, 30_000)
    end)
  end

  defp restore_publication!(registry) do
    :ok = stop_supervised(registry)
    start_supervised!({ConnRegistry, name: Tightbeam.ConnRegistry})
  end

  # Publication through the connection registry fails for every call.
  defmodule RefusingRegistry do
    use GenServer
    def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)
    def init(:ok), do: {:ok, :ok}
    def handle_call(_request, _from, state), do: {:stop, :publication_refused, state}
    def handle_cast(_request, state), do: {:noreply, state}
  end

  defp refuse_publication! do
    :ok = stop_supervised(ConnRegistry)
    start_supervised!({RefusingRegistry, Tightbeam.ConnRegistry})
    RefusingRegistry
  end

  defp drain_lane_nudges do
    receive do
      {:lane_nudged, _} -> drain_lane_nudges()
    after
      0 -> :ok
    end
  end

  # A condition wake delivered straight to its session rather than through
  # the notice batch: completing it publishes the message and nudges the lane.
  defp direct_condition_wake(ctx, kind, scope) do
    Wakes.schedule(ctx.db, %{
      session_key: ctx.session.session_key,
      origin: "agent:owner",
      prompt: "re-adjudicate",
      due_at: System.system_time(:millisecond) + 60_000,
      condition_kind: kind,
      condition_scope: scope,
      creator_session_key: "agent:owner:app",
      digest: true,
      class: "fyi"
    })
  end

  test "condition wake uses an id cursor, fires once on a literal fact, and stays count-visible",
       ctx do
    preexisting =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "deploy-succeeded",
        scope: "prod",
        origin: "process:ci",
        owner_user_id: "carla"
      })

    wake = condition_wake(ctx, "deploy-succeeded", "prod")
    assert wake.condition_after_id == preexisting.fact_id
    assert Wakes.pending_count(ctx.db, ctx.session.session_key) == 1
    assert Wakes.get(ctx.db, wake.wake_id).state == "pending"

    mismatch =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "deploy-succeeded",
        scope: "staging",
        origin: "process:ci",
        owner_user_id: "carla"
      })

    assert mismatch.fact_id > preexisting.fact_id
    assert Wakes.get(ctx.db, wake.wake_id).state == "pending"
    assert turn_count(ctx.db, wake.wake_id) == 0

    matching =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "deploy-succeeded",
        scope: "prod",
        origin: "process:ci",
        owner_user_id: "carla"
      })

    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, wake.wake_id)

    assert [
             %{
               member_state: "included",
               batch_id: batch_id,
               batch_state: "delivered",
               delivery_wake_id: carrier_id
             }
           ] = Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id)

    assert %{state: "delivered", delivery_wake_id: ^carrier_id} =
             Tightbeam.NoticeBatcher.batch(ctx.db, batch_id)

    assert turn_count(ctx.db, wake.wake_id) == 0

    ConditionFacts.file(ctx.db, ctx.scheduler, %{
      kind: "deploy-succeeded",
      scope: "prod",
      origin: "process:ci",
      owner_user_id: "carla"
    })

    assert [
             %{
               member_state: "included",
               batch_id: ^batch_id,
               batch_state: "delivered",
               delivery_wake_id: ^carrier_id
             }
           ] = Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id)

    assert turn_count(ctx.db, wake.wake_id) == 0

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "wake_condition_fired" and event.subject == wake.wake_id and
               String.contains?(event.detail, "matchedFactId=#{matching.fact_id}")
           end)
  end

  test "each filer eagerly evaluates the specific fact it committed", ctx do
    {:ok, nudge_spy} = FactNudgeSpy.start_link(self())

    filed =
      ConditionFacts.file(ctx.db, nudge_spy, %{
        kind: "first-kind",
        scope: "prod",
        origin: "process:ci"
      })

    assert_receive {:fire_matching, fact_id}
    assert fact_id == filed.fact_id

    idempotent =
      ConditionFacts.file_idempotent(ctx.db, nudge_spy, %{
        kind: "second-kind",
        scope: "prod",
        origin: "process:ci",
        idempotency_key: "specific-fact"
      })

    assert_receive {:fire_matching, idempotent_fact_id}
    assert idempotent_fact_id == idempotent.fact_id

    assert idempotent ==
             ConditionFacts.file_idempotent(ctx.db, nudge_spy, %{
               kind: "second-kind",
               scope: "prod",
               origin: "process:ci",
               idempotency_key: "specific-fact"
             })

    refute_receive {:fire_matching, _}
  end

  test "a busy scheduler does not turn a committed fact into an error", ctx do
    test_pid = self()

    # Accepts the post-commit nudge and never answers, like a scheduler stuck
    # in a long tick.
    busy =
      spawn_link(fn ->
        send(test_pid, :busy_ready)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :busy_ready
    on_exit(fn -> send(busy, :stop) end)

    {filed, log} =
      ExUnit.CaptureLog.with_log(fn ->
        ConditionFacts.file(ctx.db, busy, %{
          kind: "busy-kind",
          scope: "prod",
          origin: "process:ci"
        })
      end)

    assert %{fact_id: fact_id} = filed
    assert is_integer(fact_id)

    assert {:ok, [["busy-kind", "prod"]]} =
             DB.query(ctx.db, "SELECT kind, scope FROM condition_facts WHERE id=?1", [fact_id])

    assert log =~ "condition nudge after a committed fact did not complete"
  end

  test "eager evaluation cannot skip an older committed fact when a newer fact exists", ctx do
    older_wake = condition_wake(ctx, "older-kind", "prod")
    newer_wake = condition_wake(ctx, "newer-kind", "prod")

    {:ok, {older_fact, newer_fact}} =
      DB.transaction(ctx.db, fn txn ->
        older =
          ConditionFacts.file_in_txn(txn, %{
            kind: "older-kind",
            scope: "prod",
            origin: "process:ci",
            owner_user_id: "carla"
          })

        newer =
          ConditionFacts.file_in_txn(txn, %{
            kind: "newer-kind",
            scope: "prod",
            origin: "process:ci",
            owner_user_id: "carla"
          })

        {older, newer}
      end)

    assert older_fact.fact_id < newer_fact.fact_id
    assert :ok = Wakes.fire_matching(ctx.scheduler, older_fact.fact_id)
    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(ctx.scheduler)
    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, older_wake.wake_id)

    assert %{state: "fired", fired_by: "condition"} =
             Wakes.get(ctx.db, newer_wake.wake_id)

    [older_ref] = Tightbeam.NoticeBatcher.source_refs(ctx.db, older_wake.wake_id)
    [newer_ref] = Tightbeam.NoticeBatcher.source_refs(ctx.db, newer_wake.wake_id)
    assert older_ref.batch_id == newer_ref.batch_id

    assert Enum.map(
             Tightbeam.NoticeBatcher.members(ctx.db, older_ref.batch_id),
             & &1.source_wake_id
           ) ==
             [older_wake.wake_id, newer_wake.wake_id]

    assert :ok = Wakes.fire_matching(ctx.scheduler, newer_fact.fact_id)
    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(ctx.scheduler)
    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, newer_wake.wake_id)
  end

  test "fallback consumes a condition wake and an unresolved fire records its cause", ctx do
    fallback = condition_wake(ctx, "build-green", nil, 0)
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert %{state: "fired", fired_by: "fallback"} = Wakes.get(ctx.db, fallback.wake_id)
    assert Wakes.get(ctx.db, fallback.wake_id).prompt == fallback.prompt

    assert {:ok, [[fallback_envelope]]} =
             DB.query(
               ctx.db,
               "SELECT t.prompt FROM turns t JOIN notice_batches b ON b.deliveryWakeId=t.wakeId JOIN notice_batch_members m ON m.batchId=b.batchId WHERE m.sourceWakeId=?1",
               [fallback.wake_id]
             )

    assert fallback_envelope =~ "[woke: fallback deadline]\n\n" <> fallback.prompt
    assert delivery_turn_count(ctx.db, fallback.wake_id) == 1

    unresolved =
      Wakes.schedule(ctx.db, %{
        session_key: "agent:retired:app",
        origin: "agent:owner",
        prompt: "recheck",
        due_at: System.system_time(:millisecond) + 60_000,
        condition_kind: "deploy-succeeded",
        condition_scope: "prod"
      })

    fact =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "deploy-succeeded",
        scope: "prod",
        origin: "process:ci"
      })

    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, unresolved.wake_id)
    assert turn_count(ctx.db, unresolved.wake_id) == 0

    assert Enum.any?(EventLog.lifecycle_events(ctx.db), fn event ->
             event.kind == "wake_unresolved" and event.subject == unresolved.wake_id and
               String.contains?(event.detail, "firedBy=condition") and
               String.contains?(event.detail, "matchedFactId=#{fact.fact_id}")
           end)
  end

  test "reserved kinds are substrate-only and condition filing is idempotent", ctx do
    assert {:error, %{code: "reserved_kind"}} =
             ConditionFacts.file(ctx.db, ctx.scheduler, %{
               kind: "quota-recovered",
               scope: "codex:sol",
               origin: "process:ci"
             })

    for kind <- ["assignment-landed", "assignment-reviewed", "assignment-blocked"] do
      assert {:error, %{code: "reserved_kind"}} =
               ConditionFacts.file(ctx.db, ctx.scheduler, %{
                 kind: kind,
                 scope: "asg_fixture",
                 origin: "user:carla"
               })
    end

    allowed =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "quota-recovered",
        scope: "codex:sol",
        origin: "process:tightbeam"
      })

    assert allowed.kind == "quota-recovered"

    input = %{
      kind: "deploy-succeeded",
      scope: "prod",
      origin: "process:ci",
      idempotency_key: "deploy-1"
    }

    first = ConditionFacts.file_idempotent(ctx.db, ctx.scheduler, input)
    assert first == ConditionFacts.file_idempotent(ctx.db, ctx.scheduler, input)

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM condition_facts WHERE id = ?1", [
               first.fact_id
             ])

    condition_handler =
      Gateway.handlers(%{db: ctx.db, wake_scheduler: ctx.scheduler})["condition"]

    call = %{
      origin: "process:deploy",
      params: %{kind: "release-ready", scope: "prod", idempotency_key: "release-1"}
    }

    filed = condition_handler.(call)
    assert filed == condition_handler.(call)
    assert filed.condition_wake_hint.kind == filed.kind
    assert filed.condition_wake_hint.scope == filed.scope
    assert filed.condition_wake_hint.fallback_after == "2h"
    assert filed.condition_wake_hint.example =~ "--when-fact release-ready"
    assert filed.condition_wake_hint.example =~ "--when-scope 'prod'"

    scoped_hint = ConditionFacts.wake_hint("release-ready", "prod east")
    assert scoped_hint.example =~ "--when-scope 'prod east'"

    assert condition_handler.(%{
             origin: "user:carla",
             params: %{kind: "escalation-ruled"}
           }).code == "reserved_kind"
  end

  test "credential-present is a substrate-only transition fact scoped host:provider (O4/I5)",
       ctx do
    # It marks the credential-commit transition, so only the substrate may file
    # it — an agent forging it would fake a re-derivation trigger.
    assert {:error, %{code: "reserved_kind"}} =
             ConditionFacts.file(ctx.db, ctx.scheduler, %{
               kind: "credential-present",
               scope: "node-a:anthropic",
               origin: "agent:someone"
             })

    filed =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "credential-present",
        scope: "node-a:anthropic",
        origin: "process:tightbeam"
      })

    assert filed.kind == "credential-present"
    assert filed.scope == "node-a:anthropic"

    # It is an occurrence, not a standing pair: asking standing?/3 of it is a
    # category error, so it must not have been mistaken for a retractable flag.
    assert_raise KeyError, fn ->
      ConditionFacts.standing?(ctx.db, "credential-present", "node-a:anthropic")
    end
  end

  @tag :landing_seek
  test "observed merge payloads persist once and associate by exact merge or head commit", ctx do
    merge_commit = String.duplicate("a", 40)
    head_commit = String.duplicate("b", 40)

    prior_settlement =
      ConditionFacts.file_idempotent(ctx.db, ctx.scheduler, %{
        kind: "landing.settled",
        scope: "Example/Repo#7",
        origin: "process:landing-watch",
        idempotency_key: "landing-fact:Example/Repo#7:merged:#{merge_commit}"
      })

    assert prior_settlement.kind == "landing.settled"
    assert ConditionFacts.landings_for_commits(ctx.db, [merge_commit]) == []

    assert {:error, %{code: "invalid"}} =
             ConditionFacts.file_idempotent(ctx.db, ctx.scheduler, %{
               kind: "landing.observed-merge",
               scope: "Example/Repo#7",
               origin: "process:landing-watch",
               idempotency_key: "landing-record-without-payload"
             })

    input = %{
      kind: "landing.observed-merge",
      scope: "Example/Repo#7",
      origin: "process:landing-watch",
      payload: %{
        "branch" => "release/1.2",
        "commit" => merge_commit,
        "headCommit" => head_commit
      },
      idempotency_key: "landing-record:Example/Repo#7:merged:#{merge_commit}"
    }

    first = ConditionFacts.file_idempotent(ctx.db, ctx.scheduler, input)

    replay =
      ConditionFacts.file_idempotent(ctx.db, ctx.scheduler, %{
        input
        | idempotency_key: "landing-record-replay:Example/Repo#7:merged:#{merge_commit}"
      })

    assert replay == first

    assert ConditionFacts.landings_for_commits(ctx.db, [merge_commit]) == [
             %{
               "repository" => "Example/Repo",
               "branch" => "release/1.2",
               "commit" => merge_commit,
               "headCommit" => head_commit,
               "pullRequest" => 7,
               "observedAt" => first.ts
             }
           ]

    observer = self()

    assert {:ok, [_landing]} =
             DB.read_transaction(ctx.db, fn txn ->
               trace = fn {:sql_query, sql, _count} ->
                 send(observer, {:landing_lookup_sql, sql})
               end

               ConditionFacts.landings_for_commits(Tightbeam.DB.Txn.observe_queries(txn, trace), [
                 merge_commit
               ])
             end)

    assert_receive {:landing_lookup_sql, sql}

    assert {:ok, plan} =
             DB.query(ctx.db, "EXPLAIN QUERY PLAN " <> sql, [JSON.encode!([merge_commit])])

    details = Enum.map(plan, &List.last/1)

    assert Enum.any?(
             details,
             &String.contains?(
               &1,
               "SEARCH condition_facts USING INDEX condition_facts_landing_commit"
             )
           )

    assert Enum.any?(
             details,
             &String.contains?(
               &1,
               "SEARCH condition_facts USING INDEX condition_facts_landing_head"
             )
           )

    refute Enum.any?(details, &String.contains?(&1, "SCAN condition_facts"))

    assert ConditionFacts.landings_for_commits(ctx.db, [head_commit]) ==
             ConditionFacts.landings_for_commits(ctx.db, [merge_commit])

    assert ConditionFacts.landings_for_commits(ctx.db, [String.duplicate("c", 40)]) == []
    assert ConditionFacts.landings_for_commits(ctx.db, []) == []

    other_merge_commit = String.duplicate("e", 40)
    other_head_commit = String.duplicate("f", 40)

    earlier_pull =
      ConditionFacts.file_idempotent(ctx.db, ctx.scheduler, %{
        kind: "landing.observed-merge",
        scope: "example/repo#3",
        origin: "process:landing-watch",
        payload: %{
          "branch" => "main",
          "commit" => other_merge_commit,
          "headCommit" => other_head_commit
        },
        idempotency_key: "landing-record:example/repo#3:merged:#{other_merge_commit}"
      })

    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE condition_facts SET ts=?1 WHERE id=?2", [
               first.ts,
               earlier_pull.fact_id
             ])

    assert [earlier_landing, later_landing] =
             ConditionFacts.landings_for_commits(ctx.db, [merge_commit, other_head_commit])

    assert earlier_landing["pullRequest"] == 3
    assert later_landing["pullRequest"] == 7

    assert {:error, %{code: "conflict"}} =
             ConditionFacts.file_idempotent(ctx.db, ctx.scheduler, %{
               input
               | payload: %{input.payload | "headCommit" => String.duplicate("d", 40)},
                 idempotency_key: "landing-conflict-7"
             })

    settlement =
      ConditionFacts.file_idempotent(ctx.db, ctx.scheduler, %{
        kind: "landing.settled",
        scope: "Example/Repo#8",
        origin: "process:landing-watch",
        idempotency_key: "landing-closed-8"
      })

    assert settlement.kind == "landing.settled"

    assert ConditionFacts.landings_for_commits(ctx.db, [head_commit]) ==
             ConditionFacts.landings_for_commits(ctx.db, [merge_commit])

    assert {:ok, [[2]]} =
             DB.query(
               ctx.db,
               "SELECT COUNT(*) FROM condition_facts WHERE kind='landing.observed-merge' AND payload IS NOT NULL"
             )
  end

  test "facts-read returns the latest fact by kind and optional scope", ctx do
    first =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "tour-given",
        scope: "agent:first:app",
        origin: "user:carla"
      })

    second =
      ConditionFacts.file(ctx.db, ctx.scheduler, %{
        kind: "tour-given",
        scope: ctx.session.session_key,
        origin: "agent:guide"
      })

    facts_read = Gateway.handlers(%{db: ctx.db})["facts-read"]

    assert facts_read.(%{params: %{kind: "tour-given", scope: "agent:first:app"}}) == %{
             exists: true,
             fact: %{
               id: first.fact_id,
               ts: first.ts,
               kind: "tour-given",
               scope: "agent:first:app",
               origin: "user:carla",
               payload: nil
             }
           }

    assert facts_read.(%{params: %{kind: "tour-given"}}).fact.id == second.fact_id

    assert facts_read.(%{params: %{kind: "missing", scope: ctx.session.session_key}}) == %{
             exists: false,
             fact: nil
           }

    assert facts_read.(%{params: %{kind: ""}}).code == "invalid"
    assert facts_read.(%{params: %{kind: "tour-given", scope: 42}}).code == "invalid"
  end

  test "a wildcard subscription matches a scoped fact", ctx do
    wake = condition_wake(ctx, "build-green", nil)

    ConditionFacts.file(ctx.db, ctx.scheduler, %{
      kind: "build-green",
      scope: "staging",
      origin: "user:carla"
    })

    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(ctx.scheduler)

    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, wake.wake_id)
    assert delivery_turn_count(ctx.db, wake.wake_id) == 1
  end

  test "one fact fires independent waiters and cancellation wins before firing", ctx do
    first = condition_wake(ctx, "release-ready", "prod")
    second = condition_wake(ctx, "release-ready", "prod")
    canceled = condition_wake(ctx, "release-ready", "prod")
    assert {:accepted_in_txn, _event_id, %{canceled: true}} = cancel_wake(ctx.db, canceled)

    ConditionFacts.file(ctx.db, ctx.scheduler, %{
      kind: "release-ready",
      scope: "prod",
      origin: "user:carla"
    })

    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(ctx.scheduler)

    assert Wakes.get(ctx.db, first.wake_id).state == "fired"
    assert Wakes.get(ctx.db, second.wake_id).state == "fired"
    assert Wakes.get(ctx.db, canceled.wake_id).state == "canceled"
    assert delivery_turn_count(ctx.db, first.wake_id) == 1
    assert delivery_turn_count(ctx.db, second.wake_id) == 1
    assert turn_count(ctx.db, canceled.wake_id) == 0
  end

  test "gateway validates the condition form and schedules idempotently in one transaction",
       ctx do
    wake_handler = Gateway.handlers(%{db: ctx.db, wake_scheduler: ctx.scheduler})["wake"]

    base_call = %{
      origin: "process:owner",
      principal: {:session, ctx.session.session_key},
      session_key: ctx.session.session_key,
      params: %{
        prompt: "re-adjudicate",
        wait_reason: "Waiting for deployment confirmation",
        after_ms: 60_000,
        condition_kind: "deploy-succeeded",
        condition_scope: "prod",
        idempotency_key: "wake-1"
      }
    }

    first = wake_handler.(base_call)
    assert [%{code: "no-live-producer", kind: "deploy-succeeded"}] = first.warnings
    assert %{wake_id: wake_id} = wake_handler.(base_call)
    assert wake_id == first.wake_id
    assert Wakes.get(ctx.db, first.wake_id).creator_session_key == ctx.session.session_key

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE wakeId = ?1", [first.wake_id])

    assert wake_handler.(put_in(base_call, [:params], %{prompt: "x", condition_scope: "prod"})) ==
             %{
               code: "invalid",
               message: "--when-scope requires --when-fact"
             }

    assert wake_handler.(
             put_in(base_call, [:params], %{prompt: "x", condition_kind: "deploy-succeeded"})
           ) == %{
             code: "invalid",
             message: "a condition wake requires a fallback (--fallback-after / --at)"
           }
  end

  test "ordered multi-fact eager nudge: a later fact never overtakes an unserved earlier fact",
       ctx do
    # Fan-out (5) > 2×batch (2) forces at least two saturation continuations
    # for fact A — the window where a separately-queued fact-B call could
    # overtake A's remaining fan-out under per-fact nudging. Recognition order
    # is durable even when the recipient queue holds later sources editable.
    a_wakes = for _ <- 1..5, do: condition_wake(ctx, "seq-kind", "a").wake_id
    b_wake = condition_wake(ctx, "seq-kind", "b").wake_id

    {:ok, fact_a} =
      DB.transaction(ctx.db, fn txn ->
        ConditionFacts.file_in_txn(txn, %{
          kind: "seq-kind",
          scope: "a",
          origin: "process:ci",
          owner_user_id: "carla"
        })
      end)

    {:ok, fact_b} =
      DB.transaction(ctx.db, fn txn ->
        ConditionFacts.file_in_txn(txn, %{
          kind: "seq-kind",
          scope: "b",
          origin: "process:ci",
          owner_user_id: "carla"
        })
      end)

    :ok = Wakes.fire_matching(ctx.scheduler, [fact_a.fact_id, fact_b.fact_id])
    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(ctx.scheduler)

    all = MapSet.new([b_wake | a_wakes])

    fired_order =
      EventLog.lifecycle_events(ctx.db)
      |> Enum.filter(&(&1.kind == "wake_condition_fired" and MapSet.member?(all, &1.subject)))
      |> Enum.map(& &1.subject)

    assert length(fired_order) == 6, "expected all 6 wakes to fire, got #{inspect(fired_order)}"

    assert Enum.sort(Enum.take(fired_order, 5)) == Enum.sort(a_wakes),
           "all of fact A's fan-out must be served before fact B's"

    assert List.last(fired_order) == b_wake
    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, b_wake)

    [first_ref] = Tightbeam.NoticeBatcher.source_refs(ctx.db, hd(a_wakes))

    assert Enum.all?(a_wakes ++ [b_wake], fn wake_id ->
             case Tightbeam.NoticeBatcher.source_refs(ctx.db, wake_id) do
               [%{batch_id: batch_id}] -> batch_id == first_ref.batch_id
               _ -> false
             end
           end)

    assert Enum.map(
             Tightbeam.NoticeBatcher.members(ctx.db, first_ref.batch_id),
             & &1.source_wake_id
           ) ==
             a_wakes ++ [b_wake]

    assert Wakes.get(ctx.db, b_wake).fired_by == "condition"
  end

  test "scope nonmatches cannot starve a later matching wake at the batch boundary", ctx do
    nonmatches =
      for scope <- ["older-a", "older-b"] do
        condition_wake(ctx, "batch-scope", scope).wake_id
      end

    matching = condition_wake(ctx, "batch-scope", "wanted").wake_id

    ConditionFacts.file(ctx.db, ctx.scheduler, %{
      kind: "batch-scope",
      scope: "wanted",
      origin: "process:ci",
      owner_user_id: "carla"
    })

    # Wait for the delivery pass the condition nudge queued.
    :sys.get_state(ctx.scheduler)

    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, matching)
    assert Enum.all?(nonmatches, &(Wakes.get(ctx.db, &1).state == "pending"))
  end

  test "an identical fact from another owner cannot satisfy a legacy condition wake", ctx do
    assert :ok =
             DB.execute(
               ctx.db,
               "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('other-owner', 0, 1)"
             )

    wake = condition_wake(ctx, "tenant-scoped", "same-scope")

    ConditionFacts.file(ctx.db, ctx.scheduler, %{
      kind: "tenant-scoped",
      scope: "same-scope",
      origin: "user:other-owner"
    })

    assert %{state: "pending"} = Wakes.get(ctx.db, wake.wake_id)

    ConditionFacts.file(ctx.db, ctx.scheduler, %{
      kind: "tenant-scoped",
      scope: "same-scope",
      origin: "user:carla"
    })

    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, wake.wake_id)
  end

  for path <- [:eager, :scheduler, :dependency] do
    @tag matching_path: path
    test "nullable fact ownership preserves recipient and kind/scope matching via #{path}", ctx do
      assert :ok =
               DB.execute(
                 ctx.db,
                 "INSERT INTO users (userId, isAdmin, createdAt) VALUES ('fixture-owner-b', 0, 1)"
               )

      other =
        Org.create(
          ctx.db,
          ctx.session
          |> Map.take([:archetype, :host, :harness, :provider, :model])
          |> Map.merge(%{
            session_key: "agent:condition:other",
            display_name: "Other condition target",
            owner_user_id: "fixture-owner-b",
            origin: "user:fixture-owner-b"
          })
        )

      other_ctx = %{ctx | session: other}
      spy = start_supervised!({FactNudgeSpy, self()})

      arm =
        if ctx.matching_path == :dependency do
          base =
            Path.join(
              System.tmp_dir!(),
              "nullable-fact-rules-#{System.unique_integer([:positive])}"
            )

          File.mkdir_p!(Path.join(base, "identity/rules"))

          File.write!(Path.join(base, "identity/rules/verification.toml"), """
          [[policy]]
          archetypes = ["*"]
          name = "synthetic-condition-verification"
          purpose = "wait-verification-admission"
          when = [
            { fact = "verifier.open", op = "eq", value = true },
            { fact = "verifier.holder_is_other", op = "eq", value = true },
          ]
          verification = { trigger = "registration", terminal = "bound-verdict-or-obligation-terminal", fallback = "wake-due-at" }
          """)

          Rules.load!(base, [])

          for target <- [ctx.session, other] do
            verifier_key = target.session_key <> ":verifier"

            Org.create(
              ctx.db,
              target
              |> Map.take([:archetype, :host, :harness, :provider, :model, :owner_user_id])
              |> Map.merge(%{
                session_key: verifier_key,
                display_name: "Condition verifier for #{target.session_key}",
                origin: "user:" <> target.owner_user_id
              })
            )

            for holder <- [target.session_key, verifier_key] do
              assert {:ok, _} =
                       DB.query(
                         ctx.db,
                         "INSERT INTO assignments(id,subject,holderKey,openedByUser,openedAt) VALUES(?1,?1,?1,?2,1)",
                         [holder, target.owner_user_id]
                       )

              assert {:ok, _} =
                       DB.query(
                         ctx.db,
                         "INSERT INTO assignment_effects(assignmentId,effectKind) VALUES(?1,'coordination')",
                         [holder]
                       )
            end
          end

          fn target_ctx, kind, scope ->
            target = target_ctx.session
            verifier_id = target.session_key <> ":verifier"

            assert {:ok, %{wake_id: _} = wake} =
                     DB.transaction(ctx.db, fn txn ->
                       Wakes.register_wait_in_txn(txn, %{
                         session_key: target.session_key,
                         origin: "session:" <> target.session_key,
                         prompt: "Continue from the synthetic condition.",
                         due_at: System.system_time(:millisecond) + 60_000,
                         assignment_id: target.session_key,
                         wait_reason: "Waiting on the fixture resolver",
                         registrant_session_key: target.session_key,
                         owner_user_id: target.owner_user_id,
                         predicate: %{
                           "conditions" => [
                             %{"fact" => "condition_fact.matches", "op" => "eq", "value" => true}
                           ],
                           "bindings" => %{
                             "conditionKind" => kind,
                             "conditionScope" => scope,
                             "conditionAfterId" => 0
                           },
                           "resolverRef" => %{"kind" => "assignment", "id" => verifier_id},
                           "verificationRef" => %{"kind" => "assignment", "id" => verifier_id},
                           "necessity" => "The synthetic fact is required."
                         }
                       })
                     end)

            wake
          end
        else
          &condition_wake/3
        end

      file = fn input ->
        case ctx.matching_path do
          :eager ->
            # The spy cannot deliver: this proves transactional eager recognition.
            ConditionFacts.file(ctx.db, spy, input)

          :scheduler ->
            {:ok, fact} = DB.transaction(ctx.db, &ConditionFacts.file_in_txn(&1, input))
            assert :ok = Wakes.fire_due(ctx.scheduler)
            fact

          :dependency ->
            fact = ConditionFacts.file(ctx.db, ctx.scheduler, input)
            # Row commits recognize dependency waits; the due pass delivers them.
            assert :ok = Wakes.fire_due(ctx.scheduler)
            fact
        end
      end

      owned_a = arm.(ctx, "fixture-nullable-owner", "owned")
      owned_b = arm.(other_ctx, "fixture-nullable-owner", "owned")

      owned_fact =
        file.(%{
          kind: "fixture-nullable-owner",
          scope: "owned",
          origin: "user:carla"
        })

      assert {:ok, [["carla", "user:carla"]]} =
               DB.query(ctx.db, "SELECT ownerUserId, origin FROM condition_facts WHERE id=?1", [
                 owned_fact.fact_id
               ])

      process_a = arm.(ctx, "fixture-nullable-owner", "process")
      process_b = arm.(other_ctx, "fixture-nullable-owner", "process")
      wrong_kind = arm.(ctx, "fixture-other-kind", "process")
      wrong_scope = arm.(other_ctx, "fixture-nullable-owner", "other-scope")

      process_fact =
        file.(%{
          kind: "fixture-nullable-owner",
          scope: "process",
          origin: "process:fixture"
        })

      assert {:ok, [[nil, "process:fixture"]]} =
               DB.query(ctx.db, "SELECT ownerUserId, origin FROM condition_facts WHERE id=?1", [
                 process_fact.fact_id
               ])

      if ctx.matching_path != :eager, do: finish_source_turns(ctx.db, owned_a.wake_id)

      for {wake, target} <- [
            {owned_a, ctx.session.session_key},
            {process_a, ctx.session.session_key},
            {process_b, other.session_key}
          ] do
        recognized = Wakes.get(ctx.db, wake.wake_id)

        if ctx.matching_path == :dependency do
          assert recognized.recognition_path == "success"
          assert recognized.recognition_evidence["label"] == "row-transition"
          expected_fact = if wake.wake_id == owned_a.wake_id, do: owned_fact, else: process_fact
          assert recognized.recognition_transition["row_id"] == expected_fact.fact_id
        else
          assert recognized.fired_by == "condition"
        end

        case recognized.state do
          "fired" ->
            assert [[^target, status]] = turn_rows_for_source(ctx.db, wake.wake_id)
            assert status in ["queued", "delivered"]

          "pending" ->
            assert Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id) == []
            assert turn_rows_for_source(ctx.db, wake.wake_id) == []
        end
      end

      for wake <- [owned_b, wrong_kind, wrong_scope] do
        assert %{state: "pending"} = Wakes.get(ctx.db, wake.wake_id)
        assert Wakes.get(ctx.db, wake.wake_id).recognition_path == nil
        assert turn_count(ctx.db, wake.wake_id) == 0
      end
    end
  end

  test "recovery advances its fact watermark after a full batch of scope nonmatches", ctx do
    for scope <- ["older-a", "older-b"] do
      condition_wake(ctx, "recovery-scope", scope)
    end

    matching = condition_wake(ctx, "recovery-scope", "wanted").wake_id

    {:ok, fact} =
      DB.transaction(ctx.db, fn txn ->
        ConditionFacts.file_in_txn(txn, %{
          kind: "recovery-scope",
          scope: "wanted",
          origin: "process:ci",
          owner_user_id: "carla"
        })
      end)

    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert %{state: "fired", fired_by: "condition"} = Wakes.get(ctx.db, matching)
    assert {:ok, [[after_fact]]} = DB.query(ctx.db, "SELECT afterFact FROM scheduler_state")
    assert after_fact >= fact.fact_id
  end

  test "shared harness health keeps auth and rate-limit standing states distinct", ctx do
    scope = ConditionFacts.harness_scope("claude", "node-a")
    assert scope == JSON.encode!(["claude", "node-a"])

    assert {:ok, %{kind: "harness-auth-dead", scope: ^scope}} =
             DB.transaction(ctx.db, fn txn ->
               ConditionFacts.file_harness_health_in_txn(
                 txn,
                 "claude",
                 "node-a",
                 "auth-dead",
                 :assert
               )
             end)

    assert ConditionFacts.harness_unavailable?(ctx.db, "claude", "node-a")
    assert ConditionFacts.harness_failure_standing?(ctx.db, "claude", "node-a", "auth-dead")

    refute ConditionFacts.harness_failure_standing?(
             ctx.db,
             "claude",
             "node-a",
             "rate-limit-dead"
           )

    assert {:ok, %{kind: "harness-rate-limit-dead"}} =
             DB.transaction(ctx.db, fn txn ->
               ConditionFacts.file_harness_health_in_txn(
                 txn,
                 "claude",
                 "node-a",
                 "rate-limit-dead",
                 :assert
               )
             end)

    assert {:ok, %{kind: "harness-auth-restored"}} =
             DB.transaction(ctx.db, fn txn ->
               ConditionFacts.file_harness_health_in_txn(
                 txn,
                 "claude",
                 "node-a",
                 "auth-dead",
                 :retract
               )
             end)

    refute ConditionFacts.harness_failure_standing?(ctx.db, "claude", "node-a", "auth-dead")
    assert ConditionFacts.harness_unavailable?(ctx.db, "claude", "node-a")
  end

  test "only the substrate may file reserved harness health facts", ctx do
    assert {:error, %{code: "reserved_kind"}} =
             ConditionFacts.file(ctx.db, ctx.scheduler, %{
               kind: "harness-auth-dead",
               scope: ConditionFacts.harness_scope("claude", "node-a"),
               origin: "agent:observer"
             })
  end

  defp sync_firehose(ctx, hub) do
    # Filing queues a scheduler delivery pass after eager recognition. Drain
    # that pass before marking the database's committed publications. A call from this
    # test directly to the Hub would have a different sender and could overtake
    # those publications; delivered/2 is a no-op, not a barrier.
    :sys.get_state(ctx.scheduler, 30_000)
    token = make_ref()
    marker = %{"class" => "verb.accepted", "refs" => %{"testBarrier" => token}}

    assert {:ok, :ok} =
             DB.transaction(ctx.db, fn txn ->
               DB.Txn.handoff(txn, hub, {:publish, marker})
             end)

    # The Hub sends this after all earlier DB publications. The timeout is a
    # deadlock guard; every behavior assertion below checks the completed batch.
    assert_receive {:firehose_notice, ^marker}, 30_000
  end

  defp condition_wake(ctx, kind, scope, due_at \\ nil) do
    Wakes.schedule(ctx.db, %{
      session_key: ctx.session.session_key,
      origin: "agent:owner",
      prompt: "re-adjudicate",
      due_at: due_at || System.system_time(:millisecond) + 60_000,
      condition_kind: kind,
      condition_scope: scope,
      creator_session_key: "agent:owner:app"
    })
  end

  defp cancel_wake(db, wake) do
    {:ok, result} =
      DB.transaction(db, fn txn ->
        Wakes.cancel_in_txn(txn, %{
          wake_id: wake.wake_id,
          expected_origin: wake.origin,
          requester: %{kind: "session", id: "agent:owner:app"},
          reason_kind: "requester_withdrew",
          causal_source: %{
            kind: "verb_call",
            accepted_event: %{
              origin: wake.origin,
              session_key: "agent:owner:app",
              principal: {:session, "agent:owner:app"}
            }
          },
          outcome: %{kind: "no_replacement"}
        })
      end)

    result
  end

  defp turn_count(db, wake_id) do
    {:ok, [[count]]} =
      DB.query(db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [wake_id])

    count
  end

  defp delivery_turn_count(db, wake_id) do
    {:ok, [[count]]} =
      DB.query(
        db,
        """
        SELECT COUNT(*) FROM turns t
        WHERE t.wakeId=?1 OR t.wakeId IN (
          SELECT b.deliveryWakeId
          FROM notice_batch_members m
          JOIN notice_batches b ON b.batchId=m.batchId
          WHERE m.sourceWakeId=?1 AND b.deliveryWakeId IS NOT NULL
        )
        """,
        [wake_id]
      )

    count
  end

  defp turn_rows_for_source(db, wake_id) do
    {:ok, rows} =
      DB.query(
        db,
        """
        SELECT sessionKey, status FROM turns WHERE wakeId=?1
        UNION ALL
        SELECT t.sessionKey, t.status
        FROM notice_batch_members m
        JOIN notice_batches b ON b.batchId=m.batchId
        JOIN turns t ON t.wakeId=b.deliveryWakeId
        WHERE m.sourceWakeId=?1
        """,
        [wake_id]
      )

    rows
  end

  defp finish_source_turns(db, wake_id) do
    carrier_ids =
      case Tightbeam.NoticeBatcher.source_refs(db, wake_id) do
        [] -> [wake_id]
        refs -> refs |> Enum.map(& &1.delivery_wake_id) |> Enum.reject(&is_nil/1)
      end

    ended_at = System.system_time(:millisecond)

    Enum.each(carrier_ids, fn carrier_id ->
      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE turns SET status='delivered',endedAt=?2 WHERE wakeId=?1 AND status IN ('queued','running')",
                 [carrier_id, ended_at]
               )
    end)
  end

  test "a fired immediate condition source joins the existing busy recipient batch once", ctx do
    {:appended, current_message} =
      Projection.append(ctx.db, %{
        session_key: ctx.session.session_key,
        role: "user",
        content: "current running turn",
        sender: "session:" <> ctx.session.session_key
      })

    {:ok, current_seq} =
      Ledger.enqueue(ctx.db, %{
        session_key: ctx.session.session_key,
        message_id: current_message.id,
        origin: "session:" <> ctx.session.session_key,
        prompt: "current running turn"
      })

    assert {:ok, %{seq: ^current_seq} = current_turn} =
             Ledger.claim_next(ctx.db, ctx.session.session_key, "condition-batch-test")

    wake =
      Wakes.schedule(ctx.db, %{
        session_key: ctx.session.session_key,
        origin: "agent:owner",
        prompt: "[woke: fallback deadline]\n\nauthored literal marker; urgent condition notice",
        due_at: System.system_time(:millisecond) + 60_000,
        condition_kind: "urgent-condition",
        condition_scope: nil,
        owner_user_id: "carla",
        creator_session_key: "agent:owner:app",
        class: "algedonic"
      })

    # Represent a persisted immediate-rule condition wake from before every
    # prompt was admitted to the editable batch.
    assert {:ok, _} =
             DB.query(ctx.db, "UPDATE wakes SET deliveryRule=?2 WHERE wakeId=?1", [
               wake.wake_id,
               "algedonic-bypass r1"
             ])

    wake = Wakes.get(ctx.db, wake.wake_id)
    assert wake.delivery_rule == "algedonic-bypass r1"

    ConditionFacts.file(ctx.db, ctx.scheduler, %{
      kind: "urgent-condition",
      scope: "prod",
      origin: "process:ci",
      owner_user_id: "carla"
    })

    staged = Wakes.get(ctx.db, wake.wake_id)
    assert staged.state == "pending"
    assert staged.fired_by == "condition"
    assert is_integer(staged.fired_at)
    assert staged.delivery_rule == wake.delivery_rule
    assert staged.prompt == wake.prompt

    assert %{"condition_fact" => %{"kind" => "urgent-condition", "scope" => "prod"}} =
             staged.recognition_evidence

    # A later match must not replace the exact fact scope already recognized.
    ConditionFacts.file(ctx.db, ctx.scheduler, %{
      kind: "urgent-condition",
      scope: "later",
      origin: "process:ci",
      owner_user_id: "carla"
    })

    assert Wakes.get(ctx.db, wake.wake_id).prompt == wake.prompt
    assert Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id) == []

    assert {:ok, [["pending", "prompt", 0, raw_prompt]]} =
             DB.query(
               ctx.db,
               "SELECT state,consumer,digest,prompt FROM wakes WHERE wakeId=?1",
               [wake.wake_id]
             )

    assert raw_prompt == wake.prompt

    assert :ok =
             Ledger.finish(ctx.db, current_seq, "delivered", nil,
               owner_lease: current_turn.owner_lease
             )

    assert :ok = Wakes.fire_due(ctx.scheduler)

    assert [
             %{
               member_state: "included",
               batch_state: "delivered",
               delivery_wake_id: carrier_id
             }
           ] = Tightbeam.NoticeBatcher.source_refs(ctx.db, wake.wake_id)

    assert Wakes.get(ctx.db, wake.wake_id).state == "fired"
    assert Wakes.get(ctx.db, wake.wake_id).prompt == wake.prompt

    assert {:ok, [[raw_payload]]} =
             DB.query(ctx.db, "SELECT payload FROM notice_batch_members WHERE sourceWakeId=?1", [
               wake.wake_id
             ])

    assert raw_payload == wake.prompt

    assert {:ok, [[envelope]]} =
             DB.query(ctx.db, "SELECT prompt FROM turns WHERE wakeId=?1", [carrier_id])

    assert envelope =~ "[woke: fact urgent-condition/prod]\n\n" <> wake.prompt
    refute envelope =~ "[woke: fact urgent-condition/later]"
    assert :ok = Wakes.fire_due(ctx.scheduler)
    assert turn_count(ctx.db, wake.wake_id) == 0
    assert delivery_turn_count(ctx.db, wake.wake_id) == 1

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM wakes WHERE wakeId=?1", [wake.wake_id])

    assert {:ok, [[1]]} =
             DB.query(ctx.db, "SELECT COUNT(*) FROM turns WHERE wakeId=?1", [carrier_id])
  end
end
