defmodule Tightbeam.HolderProdScaleTest do
  use Tightbeam.TestCase, async: false

  alias Tightbeam.{DB, HolderProd, Schema}
  alias Tightbeam.DB.Txn

  @support Path.expand("support/holder_prod", __DIR__)
  @previous_sql File.read!(Path.join(@support, "previous_candidates.sql"))
  @external_resource Path.join(@support, "previous_candidates.sql")
  @marker "assignment-holder-prod-v1:"
  @settings %{cap: 16, report_only: false}
  @tag timeout: 180_000
  test "holder prods preserve candidates and seek through bounded wake rows at scale" do
    dir = Path.join(System.tmp_dir!(), "holder-prod-#{System.unique_integer([:positive])}")
    prepared = Tightbeam.GuardRuntimeFixture.prepare!(dir, "schema_shape_runtime.exs")
    on_exit(fn -> File.rm_rf!(dir) end)

    path = Path.join(prepared.base, "state.db")

    db =
      start_supervised!(
        {DB, path: path, name: nil, guard_inputs: [], payload_root: prepared.payload}
      )

    :ok = Schema.ensure_all(db)
    at = System.system_time(:millisecond)

    seed!(db, "scale.sql", at)

    assert {:ok, [[294, 118]]} =
             DB.query(db, "SELECT COUNT(*), COUNT(DISTINCT holderKey) FROM assignments")

    assert {:ok, [[810_739, 1_065, 86_842]]} =
             DB.query(db, """
             WITH history AS (
               SELECT sessionKey, COUNT(*) AS all_wakes, SUM(state='pending') AS pending
               FROM wakes GROUP BY sessionKey
             )
             SELECT SUM(all_wakes), SUM(pending), MAX(all_wakes)
             FROM assignments a JOIN history h ON h.sessionKey=a.holderKey
             """)

    seed!(db, "variants.sql", at)

    candidate_queries =
      for {time, report_only} <- [{at, false}, {at + 1, false}, {at, true}] do
        {sql, params} = candidate_query(db, time, report_only)
        assert params == [nil, @marker, time, if(report_only, do: 1, else: 0)]

        {:ok, {previous, current}} =
          DB.read_transaction(db, fn txn ->
            {Txn.q(txn, @previous_sql, params), Txn.q(txn, sql, params)}
          end)

        assert length(current) == 294
        assert Enum.sort(current) == Enum.sort(previous)

        by_id = Map.new(current, fn [id | _] = row -> {id, row} end)
        assert Enum.at(by_id["assignment-0"], 4) == at - 20
        assert Enum.at(by_id["assignment-118"], 4) == at - 30
        assert Enum.at(by_id["assignment-236"], 4) == at - 40
        assert Enum.at(by_id["assignment-4"], 4) == at - 10
        assert Enum.at(by_id["assignment-6"], 4) == at - 7_200_000

        for assignment <- [2, 5, 7, 9, 10, 11, 13, 14] do
          assert List.last(by_id["assignment-#{assignment}"]) == 0
        end

        assert List.last(by_id["assignment-8"]) ==
                 if(time == at and not report_only, do: 1, else: 0)

        {sql, params}
      end

    deadline_queries = capture(db, at, @settings)
    assert_seek_bounds(path, dir, deadline_queries ++ [List.last(candidate_queries)])

    {reader_us, _} =
      :timer.tc(fn ->
        DB.read_transaction!(db, &HolderProd.next_deadline_in_txn(&1, at, @settings))
      end)

    {caller_us, {:ok, {writer_us, :ok}}} =
      :timer.tc(fn ->
        DB.transaction(db, fn txn ->
          :timer.tc(fn -> HolderProd.admit_due_in_txn(txn, at, 100, @settings) end)
        end)
      end)

    assert {:ok, [[16, 16]]} =
             DB.query(db, """
             SELECT COUNT(*), COUNT(DISTINCT holderKey) FROM assignment_holder_prod_attempts
             WHERE wakeId IS NOT NULL
             """)

    IO.puts(
      "HolderProd scale: deadline reader #{reader_us} us, admission writer #{writer_us} us " <>
        "(#{caller_us} us including transaction and commit)"
    )
  end

  defp seed!(db, fixture, at) do
    sql =
      @support
      |> Path.join(fixture)
      |> File.read!()
      |> String.replace("FIXTURE_AT", Integer.to_string(at))

    deadline = System.monotonic_time(:millisecond) + 90_000
    assert {:ok, :ok} = DB.transaction_until(db, &Txn.exec(&1, sql), deadline)
  end

  defp candidate_query(db, at, report_only) do
    db
    |> capture(at, %{@settings | report_only: report_only})
    |> Enum.find(fn {sql, _params} -> String.starts_with?(sql, "WITH assignment_starts") end)
  end

  defp capture(db, at, settings) do
    test = self()

    DB.read_transaction!(db, fn txn ->
      HolderProd.next_deadline_in_txn(Txn.observe_queries(txn, test), at, settings)
    end)

    receive_queries([])
  end

  defp receive_queries(queries) do
    receive do
      {:core_detail_trace, {:sql_query, sql, params}} ->
        receive_queries([{sql, params} | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end

  defp assert_seek_bounds(path, dir, queries) do
    # Exqlite's ordinary build does not expose scan stats. Replay the captured
    # production SELECTs using the same SQLite source with scan stats enabled.
    library = Path.join(dir, "libscan.so")
    source = Path.expand("deps/exqlite/c_src/sqlite3.c")

    {output, status} =
      System.cmd(
        "cc",
        [
          "-shared",
          "-fPIC",
          "-DSQLITE_ENABLE_STMT_SCANSTATUS",
          source,
          "-o",
          library,
          "-lm",
          "-lpthread"
        ],
        stderr_to_stdout: true
      )

    assert status == 0, output

    capture = Path.join(dir, "queries.json")
    File.write!(capture, JSON.encode!(Enum.map(queries, fn {sql, params} -> [sql, params] end)))

    {output, status} =
      System.cmd("python3", ["-I", Path.join(@support, "scan.py"), library, path, capture],
        stderr_to_stdout: true
      )

    assert status == 0, output
    IO.write(output)
  end
end
