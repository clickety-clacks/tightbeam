defmodule Tightbeam.HolderProdBlockedHolderTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{ConnRegistry, DB, HolderProd, Ledger, Model, NoticeBatcher, Org, Wakes}

  @hour 3_600_000
  @step div(@hour, 4)
  @cap 4

  defmodule LaneStub do
    use GenServer
    def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)
    def init(:ok), do: {:ok, :ok}
    def handle_call({:ensure_lane, _}, _from, state), do: {:reply, :ok, state}
  end

  # Holders whose turns do not start (a parked harness, for example) keep a
  # turn queued. Delivery holds every notice behind that turn.
  test "holders with a turn waiting are not prodded and their undeliverable prods leave the cap free" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = ensure_all_schemas(db)
    :ok = Org.put_setting(db, "holder-prod-mode", "sending")
    :ok = Org.put_setting(db, "holder-prod-hourly-cap", to_string(@cap))
    query!(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('fixture-owner',0,1)")

    start_supervised!({ConnRegistry, name: :holder_prod_blocked_registry})
    start_supervised!({LaneStub, :holder_prod_blocked_lane})
    opts = [conn_registry: :holder_prod_blocked_registry, lane_manager: :holder_prod_blocked_lane]
    start = System.system_time(:millisecond) - 20 * @hour

    # Prodded while idle; a message then queues a turn before the prod is delivered.
    raced = for n <- 1..@cap, do: "raced-#{n}"
    # A turn was already waiting when the holder went quiet.
    blocked = for n <- 1..(@cap + 2), do: "blocked-#{n}"
    reachable = ["idle-1", "idle-2", "noticed"]

    for holder <- raced ++ blocked ++ reachable ++ ["waiting"] do
      Org.create(db, %{
        session_key: holder,
        display_name: holder,
        owner_user_id: "fixture-owner",
        origin: "user:fixture-owner",
        archetype: "default",
        harness: "codex",
        provider: "openai",
        model: Model.new("fixture"),
        host: "fixture-ready"
      })

      opened = if holder in raced, do: start - 2 * @hour, else: start - @hour

      query!(
        db,
        """
        INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
        VALUES (?1,'Fixture work',?2,?2,?3,'open')
        """,
        ["fixture-work-#{holder}", holder, opened]
      )
    end

    for holder <- blocked, do: queue_turn(db, holder, start - @hour)

    # The holder filed its own wait before it went quiet, so only that
    # pending wait keeps it from being prodded.
    assert %{wake_id: own_wait} =
             Wakes.schedule(db, %{
               session_key: "waiting",
               creator_session_key: "waiting",
               origin: "session:waiting",
               prompt: "Waiting for an external event",
               due_at: start + 30 * @hour
             })

    query!(db, "UPDATE wakes SET createdAt=?2 WHERE wakeId=?1", [own_wait, start - @hour])

    # A pending wake the system created for the holder is not a wait it filed.
    assert %{wake_id: _} =
             Wakes.schedule(db, %{
               session_key: "noticed",
               origin: "process:tightbeam",
               prompt: "System reminder",
               due_at: start + 30 * @hour
             })

    assert {:ok, {"sending", @cap}} = HolderProd.sweep(db, start)
    assert Enum.sort(raced) == db |> attempts() |> Enum.map(&hd/1) |> Enum.sort()

    for holder <- raced, do: queue_turn(db, holder, start)
    NoticeBatcher.recover(db, start, opts)

    assert List.duplicate(["pending", nil], @cap) ==
             db |> attempts() |> Enum.map(fn [_, state, seq, _] -> [state, seq] end)

    for step <- 1..12 do
      at = start + step * @step
      assert {:ok, {"sending", _}} = HolderProd.sweep(db, at)
      NoticeBatcher.recover(db, at, opts)

      for [holder, seq] <-
            query!(
              db,
              """
              SELECT t.sessionKey,t.seq FROM turns t
              JOIN wakes w ON w.deliveredTurnSeq=t.seq
              WHERE t.status='queued' AND w.firedAt=?1
                AND w.origin='process:tightbeam'
                AND w.obligationRef LIKE 'assignment-holder-prod-v1:%'
              """,
              [at]
            ) do
        assert {:ok, %{seq: ^seq} = turn} = Ledger.claim_next(db, holder, "blocked-holder-test")
        assert :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: turn.owner_lease)
      end
    end

    by_holder = db |> attempts() |> Enum.group_by(&hd/1)

    # Reachable quiet holders keep getting prods, first and repeat.
    for holder <- reachable do
      delivered = for [_, "fired", seq, sent] when is_integer(seq) <- by_holder[holder], do: sent
      assert length(delivered) >= 2
      assert hd(delivered) == start + @step
    end

    refute Map.has_key?(by_holder, "waiting")
    refute HolderProd.evidence(db, "fixture-work-waiting", "waiting")
    assert %{quietSince: _} = HolderProd.evidence(db, "fixture-work-idle-1", "idle-1")
    for holder <- blocked, do: refute(Map.has_key?(by_holder, holder))
    for holder <- raced, do: assert([[_, "pending", nil, nil]] = by_holder[holder])

    assert peak_hour(db) == @cap

    # When the waiting turns finally run, the stale prods are judged again at
    # delivery and withdrawn. They do not arrive as a burst.
    last = start + 12 * @step

    for holder <- raced ++ blocked do
      assert {:ok, turn} = Ledger.claim_next(db, holder, "blocked-holder-test")
      assert :ok = Ledger.finish(db, turn.seq, "delivered", nil, owner_lease: turn.owner_lease)
    end

    NoticeBatcher.recover(db, last, opts)
    by_holder = db |> attempts() |> Enum.group_by(&hd/1)
    for holder <- raced, do: assert([[_, "canceled", nil, _]] = by_holder[holder])
    assert peak_hour(db) == @cap
  end

  defp queue_turn(db, holder, at) do
    query!(
      db,
      """
      INSERT INTO turns(sessionKey,messageId,origin,prompt,status,createdAt)
      VALUES (?1,?2,'user:fixture-owner','Queued work','queued',?3)
      """,
      [holder, "queued-#{holder}", at]
    )
  end

  defp attempts(db) do
    query!(db, """
    SELECT n.holderKey,w.state,w.deliveredTurnSeq,w.firedAt
    FROM assignment_holder_prod_attempts n JOIN wakes w ON w.wakeId=n.wakeId
    ORDER BY n.id
    """)
  end

  defp peak_hour(db) do
    sent =
      for [_, _, seq, sent] when is_integer(seq) <- attempts(db), do: sent

    sent
    |> Enum.map(fn at -> Enum.count(sent, &(at - @hour < &1 and &1 <= at)) end)
    |> Enum.max()
  end

  defp query!(db, sql, params \\ []) do
    {:ok, rows} = DB.query(db, sql, params)
    rows
  end
end
