defmodule Tightbeam.CustodyTerminalIntegrityTest do
  use Tightbeam.TestCase, async: false
  alias Tightbeam.Model

  alias Tightbeam.{
    ConnRegistry,
    DB,
    Devices,
    Escalation,
    Gateway,
    Ledger,
    NoticeBatcher,
    Org,
    Projection,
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

  # Operator asks must name their product and the work they serve; tests that
  # are not about attribution file against this fixture work item.
  @fixture_work_item "wi-escalation-fixture"
  @fixture_project "Fixture product"

  setup do
    db = :"escalation_db_#{System.unique_integer([:positive])}"
    scheduler = :"escalation_scheduler_#{System.unique_integer([:positive])}"
    start_supervised!({DB, path: ":memory:", name: db})

    :ok = ensure_all_schemas(db)

    raiser = session(db, "raiser", "carla")
    insert_work_item!(db, @fixture_work_item, "carla")

    _admin_device =
      Devices.pair(db, %{
        device_id: "admin-device",
        claimed_name: "carla",
        platform: nil,
        model: nil
      })

    start_supervised!({ConnRegistry, name: Tightbeam.ConnRegistry})
    start_supervised!({LaneDoorbell, self()})

    start_supervised!(
      {Wakes, db: db, name: scheduler, tick_ms: 60_000, deliver: fn _wake -> :ok end}
    )

    %{db: db, scheduler: scheduler, raiser: raiser}
  end

  for expected <- ["pending", "fired"], caller <- [:user, :session] do
    @caller_kind caller
    @expected_notice expected
    test "custody preserves terminal proof with #{@expected_notice} notice via #{caller}", ctx do
      db = ctx.db
      source = ctx.raiser.session_key
      dest = session(db, "new-custodian", "carla").session_key

      request =
        Escalation.operator_ask(
          db,
          operator_call(ctx.raiser, %{question: "Synthetic custody choice?"})
        )

      id = request.id

      if @expected_notice == "pending" do
        {:appended, message} =
          Projection.append(db, %{
            session_key: source,
            role: "user",
            content: "synthetic busy lane",
            sender: "session:raiser"
          })

        {:ok, _} =
          Ledger.enqueue(db, %{
            session_key: source,
            message_id: message.id,
            origin: "session:raiser",
            prompt: "synthetic busy lane"
          })
      end

      assert %{status: "ruled"} =
               Escalation.operator_rule(db, owner_operator_rule(id, %{decision: "accept"}),
                 scheduler: ctx.scheduler
               )

      _ = NoticeBatcher.recover(db)
      assert %{status: "ruled"} = operator_request(ctx, id)

      query =
        "SELECT state, sessionKey, targetGate, firedBy FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1"

      expected = @expected_notice
      assert {:ok, [[^expected, ^source, 0, "condition"]]} = DB.query(db, query, [id])
      principal = if @caller_kind == :user, do: {:user, "carla"}, else: {:session, source}

      call = %{
        principal: principal,
        params: %{
          from_session_key: source,
          to_session_key: dest,
          idempotency_key: "synthetic-custody"
        }
      }

      # Keep the positive delivery/transfer boundaries distinct; ties are tested below.
      Process.sleep(2)

      assert %{"eventId" => event} =
               Gateway.handlers(%{db: db})["session-custody-transfer"].(call)

      assert is_binary(event)

      assert {:ok, [[^source, ^dest, "ruled"]]} =
               DB.query(
                 db,
                 "SELECT raiserSessionKey,currentRaiserSessionKey,status FROM decision_requests WHERE id=?1",
                 [id]
               )

      expected_post =
        if expected == "pending",
          do: [expected, dest, 0, "condition"],
          else: [expected, source, 0, "condition"]

      assert {:ok, [^expected_post]} = DB.query(db, query, [id])
      assert %{status: "ruled"} = operator_request(ctx, id)

      assert {:ok, [[0]]} =
               DB.query(
                 db,
                 "SELECT COUNT(*) FROM decision_request_integrity_evidence WHERE requestId=?1",
                 [id]
               )

      # Deliver after the first move, then move again: the notice must remain
      # proof of its actual recipient, including a non-original custodian.
      _ = NoticeBatcher.recover(db)
      recipient = if expected == "pending", do: dest, else: source
      assert {:ok, [["fired", ^recipient, 0, "condition"]]} = DB.query(db, query, [id])
      final = session(db, "final-custodian", "carla").session_key
      next_principal = if @caller_kind == :user, do: {:user, "carla"}, else: {:session, dest}

      Process.sleep(2)

      assert %{"eventId" => second_event} =
               Gateway.handlers(%{db: db})["session-custody-transfer"].(%{
                 principal: next_principal,
                 params: %{
                   from_session_key: dest,
                   to_session_key: final,
                   idempotency_key: "second-custody"
                 }
               })

      assert %{status: "ruled"} = operator_request(ctx, id)
      assert {:ok, [["fired", ^recipient, 0, "condition"]]} = DB.query(db, query, [id])

      if expected == "fired" do
        # An intermediate custodian was not the recipient at delivery. Even a
        # turn at that session cannot replace the complete post-delivery chain.
        assert {:ok, [[wake_id, delivered_seq]]} =
                 DB.query(
                   db,
                   "SELECT wakeId,deliveredTurnSeq FROM wakes WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
                   [id]
                 )

        assert {:ok, _} =
                 DB.query(db, "UPDATE wakes SET sessionKey=?2 WHERE wakeId=?1", [wake_id, dest])

        assert {:ok, _} =
                 DB.query(db, "UPDATE turns SET sessionKey=?2 WHERE seq=?1", [delivered_seq, dest])

        assert %{code: "decision_request_integrity_invalid"} = operator_request(ctx, id)

        assert {:ok, _} =
                 DB.query(db, "UPDATE wakes SET sessionKey=?2 WHERE wakeId=?1", [wake_id, source])

        assert {:ok, _} =
                 DB.query(db, "UPDATE turns SET sessionKey=?2 WHERE seq=?1", [
                   delivered_seq,
                   source
                 ])

        assert %{status: "ruled"} = operator_request(ctx, id)
      end

      # No durable relative order is available for a delivery/transfer timestamp
      # tie. Refuse it rather than admitting an intermediate historical recipient.
      assert {:ok, [[delivered_at]]} =
               DB.query(
                 db,
                 "SELECT t.createdAt FROM wakes w JOIN turns t ON t.seq=w.deliveredTurnSeq WHERE w.conditionKind='escalation-ruled' AND w.conditionScope=?1",
                 [id]
               )

      assert {:ok, [[move_at]]} =
               DB.query(
                 db,
                 "SELECT ts FROM lifecycle_events WHERE kind='session_custody_transferred' AND subject=?1",
                 [second_event]
               )

      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE lifecycle_events SET ts=?2 WHERE kind='session_custody_transferred' AND subject=?1",
                 [second_event, delivered_at]
               )

      assert %{code: "decision_request_integrity_invalid"} = operator_request(ctx, id)

      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE lifecycle_events SET ts=?2 WHERE kind='session_custody_transferred' AND subject=?1",
                 [second_event, move_at]
               )

      assert %{status: "ruled"} = operator_request(ctx, id)

      unrelated = session(db, "unrelated", "carla").session_key

      # Current custody without its recorded transition is not historical proof.
      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE decision_requests SET currentRaiserSessionKey=?2 WHERE id=?1",
                 [id, unrelated]
               )

      assert %{code: "decision_request_integrity_invalid"} = operator_request(ctx, id)

      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE decision_requests SET currentRaiserSessionKey=?2 WHERE id=?1",
                 [id, final]
               )

      assert %{status: "ruled"} = operator_request(ctx, id)
      # A successful custody read must not authorize unrelated gate corruption.
      assert {:ok, _} =
               DB.query(
                 db,
                 "UPDATE wakes SET targetGate=1 WHERE conditionKind='escalation-ruled' AND conditionScope=?1",
                 [id]
               )

      assert %{code: "decision_request_integrity_invalid"} = operator_request(ctx, id)

      assert {:ok, [[encoded]]} =
               DB.query(
                 db,
                 "SELECT failingFields FROM decision_request_integrity_evidence WHERE requestId=?1",
                 [id]
               )

      assert JSON.decode!(encoded) == ["raiserNotificationWake"]
    end
  end

  defp session(db, name, owner) do
    Org.create(db, %{
      session_key: "agent:#{name}:app",
      display_name: name,
      owner_user_id: owner,
      origin: "user:#{owner}",
      archetype: "default",
      host: "testhost",
      harness: "claude",
      provider: "anthropic",
      model: Model.new("fable")
    })
  end

  defp operator_call(session, params) do
    linked? =
      Enum.any?(
        [:assignment, :assignment_id, :work_item, :work_item_id],
        &Map.has_key?(params, &1)
      )

    params =
      params
      |> Map.put_new(:project, @fixture_project)
      |> then(&if(linked?, do: &1, else: Map.put(&1, :work_item_id, @fixture_work_item)))

    bare_operator_call(session, params)
  end

  defp bare_operator_call(session, params) do
    %{
      verb: "operator-ask",
      origin: "agent:raiser",
      principal: {:session, session.session_key},
      transport_session_key: session.session_key,
      params: params
    }
  end

  defp insert_work_item!(db, id, owner_user_id) do
    {:ok, _} =
      DB.query(
        db,
        "INSERT INTO work_items (id,title,ownerUserId,createdByUser,createdAt) VALUES (?1,'fixture work',?2,?2,1)",
        [id, owner_user_id]
      )
  end

  defp owner_operator_rule(id, params) do
    %{
      verb: "operator-rule",
      origin: "user:carla",
      principal: {:user, "carla"},
      transport_session_key: nil,
      params: Map.put(params, :request, id)
    }
  end

  defp operator_request(ctx, id) do
    Escalation.get(ctx.db, owner_operator_rule(id, %{}), id)
  end
end
