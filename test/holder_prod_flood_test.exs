defmodule Tightbeam.HolderProdFloodTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{ConnRegistry, DB, HolderProd, Ledger, Model, NoticeBatcher, Org}
  alias Tightbeam.DB.Txn

  @hour 3_600_000
  @cap 16
  @holders 240

  defmodule LaneStub do
    use GenServer
    def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)
    def init(:ok), do: {:ok, :ok}
    def handle_call({:ensure_lane, _}, _from, state), do: {:reply, :ok, state}
  end

  @tag timeout: 180_000
  test "a large scratch org meters first and repeat agent prods while waits and running turns suppress" do
    db = start_supervised!({DB, path: ":memory:", name: nil})
    :ok = ensure_all_schemas(db)
    :ok = Org.put_setting(db, "holder-prod-mode", "sending")
    :ok = Org.put_setting(db, "holder-prod-hourly-cap", to_string(@cap))
    query!(db, "INSERT INTO users(userId,isAdmin,createdAt) VALUES ('fixture-owner',0,1)")

    start_supervised!({ConnRegistry, name: :holder_prod_flood_registry})
    start_supervised!({LaneStub, :holder_prod_flood_lane})
    opts = [conn_registry: :holder_prod_flood_registry, lane_manager: :holder_prod_flood_lane]
    start = System.system_time(:millisecond) - 20 * @hour

    for n <- 1..@holders do
      holder = "fixture-holder-#{n}"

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

      for item <- 1..5 do
        query!(
          db,
          """
          INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
          VALUES (?1,?2,?3,?3,?4,'open')
          """,
          ["fixture-work-#{n}-#{item}", "Work #{item}", holder, start - @hour]
        )
      end

      case rem(n, 3) do
        1 ->
          query!(
            db,
            """
            INSERT INTO wakes(wakeId,sessionKey,creatorSessionKey,origin,prompt,dueAt,createdAt)
            VALUES (?1,?2,?2,'session:' || ?2,'Waiting',?3,?4)
            """,
            ["fixture-wait-#{n}", holder, start + 30 * @hour, start - @hour]
          )

        2 ->
          query!(
            db,
            """
            INSERT INTO turns(sessionKey,messageId,origin,prompt,status,createdAt,startedAt)
            VALUES (?1,?2,'user:fixture-owner','Running work','running',?3,?3)
            """,
            [holder, "running-#{n}", start - @hour]
          )

        0 ->
          :ok
      end
    end

    assert [[@holders * 5]] == query!(db, "SELECT COUNT(*) FROM assignments")

    peak =
      0..56
      |> Enum.map(fn step ->
        at = start + div(step * @hour, 4)
        assert {:ok, {"sending", _}} = HolderProd.sweep(db, at)
        reserved = max_outstanding(db)
        NoticeBatcher.recover(db, at, opts)
        assert {:ok, {"sending", _}} = HolderProd.sweep(db, at)
        queued = max_outstanding(db)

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
          assert {:ok, %{seq: ^seq} = turn} = Ledger.claim_next(db, holder, "flood-test")
          assert :ok = Ledger.finish(db, seq, "delivered", nil, owner_lease: turn.owner_lease)
        end

        max(reserved, queued)
      end)
      |> Enum.max()

    assert peak == 1

    rows =
      query!(db, """
      SELECT n.holderKey,n.repeatNumber,w.firedAt
      FROM assignment_holder_prod_attempts n JOIN wakes w ON w.wakeId=n.wakeId
      WHERE w.deliveredTurnSeq IS NOT NULL ORDER BY w.firedAt,n.id
      """)

    assert rows != []

    assert Enum.all?(rows, fn [holder, _, _] ->
             holder
             |> String.replace_prefix("fixture-holder-", "")
             |> String.to_integer()
             |> rem(3) == 0
           end)

    peak_hour =
      rows
      |> Enum.map(fn [_, _, sent] ->
        Enum.count(rows, fn [_, _, other] -> sent - @hour < other and other <= sent end)
      end)
      |> Enum.max()

    assert peak_hour == @cap

    {first, repeats} = Enum.split_with(rows, &match?([_, 0, _], &1))
    assert length(first) == div(@holders, 3)
    assert repeats != []

    for {_holder, attempts} <- Enum.group_by(rows, &hd/1),
        [[_, previous, before], [_, current, after_at]] <-
          Enum.chunk_every(attempts, 2, 1, :discard) do
      assert current == previous + 1
      assert after_at - before >= div(@hour, 2)
    end

    assert [[0]] ==
             query!(db, """
             SELECT COUNT(*) FROM assignment_holder_prod_attempts
             WHERE episodeId NOT LIKE 'assignment-holder-prod-v1:agent:%'
             """)
  end

  defp max_outstanding(db) do
    [[count]] =
      query!(db, """
      SELECT COALESCE(MAX(count),0) FROM (
        SELECT COUNT(*) AS count FROM assignment_holder_prod_attempts n
        JOIN wakes w ON w.wakeId=n.wakeId
        LEFT JOIN turns t ON t.seq=w.deliveredTurnSeq
        WHERE w.state='pending' OR t.status='queued' GROUP BY n.holderKey
      )
      """)

    count
  end

  defp query!(db, sql, params \\ []) do
    {:ok, rows} = DB.query(db, sql, params)
    rows
  end
end
