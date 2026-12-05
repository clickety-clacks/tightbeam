defmodule Tightbeam.HolderProdWriterScaleTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, HolderProd, Model, Org}
  alias Tightbeam.DB.Txn

  @holders 600
  @per_holder 8
  @assignments @holders * @per_holder
  @past_wakes 240_000
  @hour :timer.hours(1)
  @samples 8

  @tag timeout: 180_000
  test "a file-backed holder prod sweep admits a bounded batch under concurrent writes" do
    root = Path.join(System.tmp_dir!(), "holder-prod-scale-#{System.unique_integer([:positive])}")
    fixture = Tightbeam.GuardRuntimeFixture.prepare!(root, "schema_shape_runtime.exs")
    on_exit(fn -> File.rm_rf!(root) end)

    db =
      start_supervised!(
        {DB,
         path: Path.join(fixture.base, "state.db"),
         name: nil,
         guard_inputs: [],
         payload_root: fixture.payload}
      )

    :ok = ensure_all_schemas(db)
    at = System.system_time(:millisecond)
    seed(db, at)

    assert {:ok, [[@assignments]]} =
             DB.query(db, "SELECT COUNT(*) FROM assignments WHERE state='open'")

    exercise(db, at)

    probes = for sample <- 1..@samples, do: exercise(db, at + sample * @hour)

    assert {:ok, timings} =
             DB.query(db, """
             SELECT readerUs,writerUs FROM holder_prod_scan_metrics
             WHERE planned=16 AND admitted=16 ORDER BY scannedAt
             """)

    assert length(timings) == @samples + 1
    assert {:ok, [[count]]} = DB.query(db, "SELECT n FROM holder_prod_writer_probe")
    assert count == @samples + 1

    IO.puts(
      "HolderProd scale " <>
        JSON.encode!(%{
          holders: @holders,
          open_assignments: @assignments,
          past_wakes: @past_wakes,
          past_turns: @holders * 20,
          recorded_waits: @holders * 2,
          samples: @samples,
          concurrent_writer_round_trip_us: summary(probes),
          reader_round_trip_us: summary(Enum.map(tl(timings), &hd/1)),
          writer_admission_us: summary(Enum.map(tl(timings), &List.last/1))
        })
    )
  end

  defp exercise(db, at) do
    caller = self()

    sweep =
      Task.async(fn ->
        send(caller, {:scan_reader, DB.reader(db, "SELECT 1")})
        receive do: (:scan -> HolderProd.sweep(db, at))
      end)

    assert_receive {:scan_reader, reader}, 1_000
    assert is_pid(reader) and reader != db
    :erlang.trace(reader, true, [:receive])
    send(sweep.pid, :scan)

    assert_receive {:trace, ^reader, :receive, {:"$gen_call", _, {:read_transaction, _, _}}},
                   1_000

    {writer_us, {:ok, :ok}} =
      :timer.tc(fn ->
        DB.transaction(db, &Txn.exec(&1, "UPDATE holder_prod_writer_probe SET n=n+1"))
      end)

    assert {:ok, {"report-only", 16}} = Task.await(sweep, 20_000)
    :erlang.trace(reader, false, [:receive])
    writer_us
  end

  defp summary(samples) do
    sorted = Enum.sort(samples)
    %{p50: Enum.at(sorted, div(length(sorted), 2)), max: List.last(sorted)}
  end

  defp seed(db, at) do
    :ok =
      DB.execute(
        db,
        """
        INSERT INTO users(userId,isAdmin,createdAt) VALUES ('fixture-owner',1,1);
        CREATE TABLE holder_prod_writer_probe(n INTEGER);
        INSERT INTO holder_prod_writer_probe VALUES (0);
        """
      )

    :ok = Org.put_setting(db, "holder-prod-mode", "report-only")

    for n <- 1..@holders do
      Org.create(db, %{
        session_key: "scale-holder-#{n}",
        display_name: "Synthetic holder #{n}",
        owner_user_id: "fixture-owner",
        origin: "user:fixture-owner",
        archetype: "default",
        harness: "codex",
        provider: "openai",
        model: Model.new("fixture"),
        host: "fixture-host"
      })
    end

    assert {:ok, :ok} =
             DB.transaction(db, fn txn ->
               Txn.q(
                 txn,
                 """
                 WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<?1)
                 INSERT INTO assignments(id,subject,holderKey,openedBySession,openedAt,state)
                 SELECT 'asg_scale_'||n,'Synthetic assignment',
                        'scale-holder-'||((n-1)%?2+1),'scale-holder-'||((n-1)%?2+1),?3,'open'
                 FROM seq
                 """,
                 [@assignments, @holders, at - 8 * @hour]
               )

               Txn.q(
                 txn,
                 """
                 INSERT INTO wakes(wakeId,sessionKey,creatorSessionKey,origin,prompt,dueAt,createdAt,assignmentId)
                 SELECT 'wait-'||id,holderKey,holderKey,'session:'||holderKey,'Synthetic wait',?1,openedAt,id
                 FROM assignments WHERE rowid<=?2 AND (rowid-1)%?3<?3/2;
                 """,
                 [at + 48 * @hour, 4 * @holders, @holders]
               )

               Txn.q(
                 txn,
                 """
                 INSERT INTO wake_wait_reasons(wakeId,reason)
                 SELECT wakeId,'Waiting for a synthetic dependency' FROM wakes;
                 """
               )

               Txn.q(
                 txn,
                 """
                 WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<?1)
                 INSERT INTO turns(sessionKey,messageId,origin,prompt,status,createdAt,startedAt,endedAt)
                 SELECT 'scale-holder-'||((n-1)%?2+1),'history-turn-'||n,'user:fixture-owner',
                        'Synthetic activity','delivered',?3+n,?3+n,?3+n
                 FROM seq
                 """,
                 [@holders * 20, @holders, at - 4 * @hour]
               )

               :ok
             end)

    for offset <- 0..(@past_wakes - 1)//20_000 do
      assert {:ok, []} =
               DB.transaction(db, fn txn ->
                 Txn.q(
                   txn,
                   """
                   WITH RECURSIVE seq(n) AS (SELECT ?1+1 UNION ALL SELECT n+1 FROM seq WHERE n<?1+20000)
                   INSERT INTO wakes(wakeId,sessionKey,origin,prompt,dueAt,createdAt,state,firedAt)
                   SELECT 'history-wake-'||n,'scale-holder-'||((n-1)%?2+1),'process:fixture',
                          'Synthetic historical prompt',?3+n,?3+n,'fired',?3+n
                   FROM seq
                   """,
                   [offset, @holders, at - 72 * @hour]
                 )
               end)
    end
  end
end
