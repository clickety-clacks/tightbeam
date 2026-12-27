defmodule Tightbeam.E2E.TurnTriggerSourceStartupTest do
  # Installations from before turn trigger sources were constrained still have
  # an unconstrained `turns.triggerSource` column, so every packaged start
  # checks the stored values: one historical value on user turns becomes
  # `human`, and any other unrecognized value refuses the start. That check
  # reads through a partial index of unrecognized values, which the first
  # start builds and later starts reuse.
  #
  # Each test stops the packaged gateway, gives its stopped store the older
  # unconstrained table with synthetic history, and starts the same package on
  # it the way an upgrade does. Timings are printed for the record, never
  # asserted.
  use Tightbeam.E2E.Case, area: "restart-recovery", harnesses: ["claude"]

  alias Exqlite.Sqlite3
  alias Tightbeam.ClientE2E.SimClient
  alias Tightbeam.E2E.Sandbox

  @index "turns_unrecognized_trigger_source"
  @legacy "e2e-legacy-human-source"
  @history_rows 200_000
  @legacy_rows 25

  # The exact statement the start runs to find unrecognized values.
  @validation_select """
  SELECT DISTINCT triggerSource FROM turns
  WHERE triggerSource IS NOT NULL
    AND triggerSource NOT IN ('batch','human','agent','process','other')
  ORDER BY triggerSource
  """

  @constraint ~r/triggerSource\s+TEXT\s+CHECK\s*\(\s*triggerSource\s+IS\s+NULL\s+OR\s+triggerSource\s+IN\s*\([^)]*\)\s*\)/i

  test "an older store's start builds the unrecognized-source index once, converts the historical value and reuses the index",
       context do
    ctx = journey_ctx(context)
    {ctx, rows} = walk(ctx, ["J0"])
    db = Path.join(ctx.base_dir, "state.db")
    client = SimClient.disconnect(ctx.client)

    build_copy = Path.join(ctx.sandbox.tmp, "index-build-copy.db")

    while_stopped = fn ->
      with_db(db, fn conn ->
        install_unconstrained_turns!(conn)
        insert_history!(conn, [{@legacy, @legacy_rows}])
        assert index_sql(conn) == nil, "the older store already has #{@index}"
        assert unrecognized(conn) == [@legacy]
      end)

      # The index build alone, on a copy of the same stopped store.
      File.cp!(db, build_copy)

      build_ms =
        with_db(build_copy, fn conn ->
          timed(fn -> :ok = Sqlite3.execute(conn, index_ddl()) end)
        end)

      File.rm!(build_copy)
      report("index build alone on a copy of the store", build_ms)
      :ok
    end

    {first_ms, {:ok, sandbox}} = timed_restart(ctx.sandbox, while_stopped)
    report("first start (builds the index), packaged start to ready", first_ms)
    report("first start, trigger-source migration step", migration_ms(sandbox))
    ctx = reconnect(ctx, client, sandbox)

    with_db(db, fn conn ->
      sql = index_sql(conn)
      assert is_binary(sql), "the first start did not create #{@index}"
      assert sql =~ ~r/WHERE\s+triggerSource IS NOT NULL/
      assert sql =~ "NOT IN ('batch','human','agent','process','other')"

      plan = query_plan(conn)
      IO.puts("TRIGGER_SOURCE_INDEX_QUERY_PLAN #{inspect(plan)}")

      assert Enum.any?(plan, &(&1 =~ "USING COVERING INDEX #{@index}")),
             "the start's validation SELECT does not read through #{@index}: #{inspect(plan)}"

      refute Enum.any?(plan, &(&1 =~ ~r/^SCAN turns$/)),
             "the start's validation SELECT scans every turn: #{inspect(plan)}"

      # The historical value on user turns now reads as human; the rest of the
      # history is untouched.
      assert unrecognized(conn) == []

      assert [[@legacy_rows]] =
               q(
                 conn,
                 "SELECT COUNT(*) FROM turns WHERE prompt LIKE 'e2e legacy %' AND triggerSource='human'"
               )

      assert history_counts(conn) == expected_history_counts()
    end)

    client = SimClient.disconnect(ctx.client)
    {second_ms, {:ok, sandbox}} = timed_restart(ctx.sandbox, fn -> :ok end)
    report("second start (index exists), packaged start to ready", second_ms)
    report("second start, trigger-source migration step", migration_ms(sandbox))
    ctx = reconnect(ctx, client, sandbox)

    with_db(db, fn conn ->
      assert [[1]] = q(conn, "SELECT COUNT(*) FROM sqlite_master WHERE name=?1", [@index])
      assert Enum.any?(query_plan(conn), &(&1 =~ "USING COVERING INDEX #{@index}"))
      assert history_counts(conn) == expected_history_counts()
    end)

    _ = create_stream!(ctx, "After indexed trigger-source starts")
    assert_rows(ctx, rows)
  end

  test "an older store with more than one unrecognized source is refused and left unchanged",
       context do
    ctx = journey_ctx(context)
    {_ctx, _rows} = walk(ctx, ["J0"])
    db = Path.join(ctx.base_dir, "state.db")
    _client = SimClient.disconnect(ctx.client)

    while_stopped = fn ->
      with_db(db, fn conn ->
        install_unconstrained_turns!(conn)
        insert_history!(conn, [{"e2e-unknown-a", 3}, {"e2e-unknown-b", 2}], 1_000)
      end)

      :ok
    end

    before_log = log_size(ctx.sandbox.gateway.log_path)

    assert {:error, {:restart_boot_failed, _reason}} =
             Sandbox.restart(ctx.sandbox, while_stopped)

    log =
      File.read!(ctx.sandbox.gateway.log_path)
      |> binary_part(before_log, log_size(ctx.sandbox.gateway.log_path) - before_log)

    assert log =~ "neutral_turn_trigger_source_unrecognized_rows",
           "the refused start did not name the unrecognized rows: #{String.slice(log, -2_000, 2_000)}"

    with_db(db, fn conn ->
      assert unrecognized(conn) == ["e2e-unknown-a", "e2e-unknown-b"]

      assert index_sql(conn) == nil,
             "the refused start left #{@index} behind"
    end)
  end

  # The older table: the same columns and objects with no constraint on
  # triggerSource, as `ALTER TABLE turns ADD COLUMN triggerSource TEXT` left it.
  defp install_unconstrained_turns!(conn) do
    [[table_sql]] = q(conn, "SELECT sql FROM sqlite_master WHERE type='table' AND name='turns'")
    assert table_sql =~ @constraint, "turns has no triggerSource constraint to remove"

    old_sql =
      table_sql
      |> String.replace(@constraint, "triggerSource TEXT", global: false)
      |> String.replace(
        ~r/^\s*CREATE TABLE\s+(?:IF NOT EXISTS\s+)?"?turns"?/i,
        "CREATE TABLE turns_e2e_old",
        global: false
      )

    objects =
      q(conn, """
      SELECT sql FROM sqlite_master
      WHERE tbl_name='turns' AND sql IS NOT NULL AND type IN ('index','trigger') AND name<>'#{@index}'
      """)
      |> Enum.map(&hd/1)

    columns =
      conn
      |> q("SELECT name FROM pragma_table_info('turns')")
      |> Enum.map(&("\"" <> hd(&1) <> "\""))

    list = Enum.join(columns, ",")

    :ok = Sqlite3.execute(conn, "PRAGMA foreign_keys=OFF")
    :ok = Sqlite3.execute(conn, "PRAGMA legacy_alter_table=ON")
    :ok = Sqlite3.execute(conn, "BEGIN IMMEDIATE")
    :ok = Sqlite3.execute(conn, old_sql)
    :ok = Sqlite3.execute(conn, "INSERT INTO turns_e2e_old (#{list}) SELECT #{list} FROM turns")
    :ok = Sqlite3.execute(conn, "DROP TABLE turns")
    :ok = Sqlite3.execute(conn, "ALTER TABLE turns_e2e_old RENAME TO turns")
    Enum.each(objects, &(:ok = Sqlite3.execute(conn, &1)))
    :ok = Sqlite3.execute(conn, "COMMIT")
    :ok = Sqlite3.execute(conn, "PRAGMA legacy_alter_table=OFF")

    [[new_sql]] = q(conn, "SELECT sql FROM sqlite_master WHERE type='table' AND name='turns'")
    refute new_sql =~ ~r/CHECK\s*\([^)]*\btriggerSource\b/is
  end

  # Settled, already published synthetic history: `history` rows spread over
  # the neutral values and NULL, plus `extra` rows of each given value on user
  # turns.
  defp insert_history!(conn, extra, history \\ @history_rows) do
    :ok = Sqlite3.execute(conn, "BEGIN IMMEDIATE")

    :ok =
      Sqlite3.execute(conn, """
      WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<#{history})
      INSERT INTO turns
        (sessionKey, messageId, origin, prompt, status, createdAt, endedAt, publishedAt,
         triggerSource)
      SELECT 'e2e-synthetic-history', 'e2e-history-' || i,
             CASE WHEN i % 6 IN (0, 4) THEN 'user:e2e-fixture' ELSE 'agent:e2e-fixture' END,
             'e2e history ' || i, 'delivered', 1, 2, 2,
             CASE i % 6 WHEN 0 THEN 'human' WHEN 1 THEN 'agent' WHEN 2 THEN 'process'
                        WHEN 3 THEN 'other' WHEN 4 THEN 'batch' ELSE NULL END
      FROM n
      """)

    for {value, count} <- extra, i <- 1..count do
      q(
        conn,
        """
        INSERT INTO turns
          (sessionKey, messageId, origin, prompt, status, createdAt, endedAt, publishedAt,
           triggerSource)
        VALUES ('e2e-synthetic-history', ?1, 'user:e2e-fixture', ?2, 'delivered', 1, 2, 2, ?3)
        """,
        ["e2e-legacy-#{value}-#{i}", "e2e legacy #{value} #{i}", value]
      )
    end

    :ok = Sqlite3.execute(conn, "COMMIT")
  end

  defp history_counts(conn) do
    q(conn, """
    SELECT COALESCE(triggerSource, 'NULL'), COUNT(*) FROM turns
    WHERE prompt LIKE 'e2e history %' GROUP BY 1 ORDER BY 1
    """)
  end

  defp expected_history_counts do
    sixth = div(@history_rows, 6)
    rest = rem(@history_rows, 6)
    # i runs 1..n; residue r occurs sixth times plus once if 1 <= r <= rest
    # (residue 0 occurs once more only when rest == 6, which cannot happen).
    count = fn r -> sixth + if(r >= 1 and r <= rest, do: 1, else: 0) end

    [
      ["NULL", count.(5)],
      ["agent", count.(1)],
      ["batch", count.(4)],
      ["human", count.(0)],
      ["other", count.(3)],
      ["process", count.(2)]
    ]
  end

  defp index_ddl do
    """
    CREATE INDEX IF NOT EXISTS #{@index} ON turns(triggerSource)
    WHERE triggerSource IS NOT NULL
      AND triggerSource NOT IN ('batch','human','agent','process','other')
    """
  end

  defp index_sql(conn) do
    case q(conn, "SELECT sql FROM sqlite_master WHERE type='index' AND name=?1", [@index]) do
      [[sql]] -> sql
      [] -> nil
    end
  end

  defp unrecognized(conn), do: conn |> q(@validation_select) |> Enum.map(&hd/1)

  defp query_plan(conn),
    do: conn |> q("EXPLAIN QUERY PLAN " <> @validation_select) |> Enum.map(&List.last/1)

  defp q(conn, sql, params \\ []) do
    {:ok, stmt} = Sqlite3.prepare(conn, sql)

    try do
      :ok = Sqlite3.bind(stmt, params)
      {:ok, rows} = Sqlite3.fetch_all(conn, stmt)
      rows
    after
      :ok = Sqlite3.release(conn, stmt)
    end
  end

  defp with_db(path, fun) do
    {:ok, conn} = Sqlite3.open(path)

    try do
      fun.(conn)
    after
      :ok = Sqlite3.close(conn)
    end
  end

  # From the end of the stopped-store change to the restarted gateway answering.
  defp timed_restart(sandbox, while_stopped) do
    parent = self()

    result =
      Sandbox.restart(sandbox, fn ->
        result = while_stopped.()
        send(parent, {:started_at, System.monotonic_time(:millisecond)})
        result
      end)

    started_at =
      receive do
        {:started_at, at} -> at
      after
        0 -> System.monotonic_time(:millisecond)
      end

    {System.monotonic_time(:millisecond) - started_at, result}
  end

  # The last trigger-source migration's duration in the gateway log, from its
  # begin and end lines' timestamps.
  defp migration_ms(sandbox) do
    lines =
      sandbox.gateway.log_path
      |> File.read!()
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ "database migration neutral_turn_trigger_source:"))

    with begin when is_binary(begin) <-
           lines |> Enum.filter(&(&1 =~ ": begin")) |> List.last(),
         finish when is_binary(finish) <-
           lines |> Enum.filter(&(&1 =~ ": committed")) |> List.last(),
         {:ok, b} <- log_time(begin),
         {:ok, f} <- log_time(finish) do
      f - b
    else
      _ -> nil
    end
  end

  defp log_time(line) do
    case Regex.run(~r/(\d\d):(\d\d):(\d\d)\.(\d{3})/, line, capture: :all_but_first) do
      [h, m, s, ms] ->
        [h, m, s, ms] = Enum.map([h, m, s, ms], &String.to_integer/1)
        {:ok, ((h * 60 + m) * 60 + s) * 1000 + ms}

      _ ->
        :error
    end
  end

  defp report(what, ms) do
    value = if ms, do: "#{ms} ms", else: "unavailable"
    IO.puts("TRIGGER_SOURCE_INDEX_TIMING #{what}: #{value}")
  end

  defp timed(fun) do
    started = System.monotonic_time(:microsecond)
    fun.()
    div(System.monotonic_time(:microsecond) - started, 1000)
  end

  defp log_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      {:error, :enoent} -> 0
    end
  end

  defp create_stream!(ctx, name) do
    {status, created} =
      SimClient.post_json(ctx.client, "/api/streams", %{
        "displayName" => name,
        "idempotencyKey" => "e2e-trigger-source-#{System.unique_integer([:positive])}"
      })

    target = get_in(created, ["stream", "sessionKey"]) || created["sessionKey"]

    assert status in [200, 201] and is_binary(target),
           "stream create: #{status} #{inspect(created)}"

    target
  end

  defp reconnect(ctx, client, sandbox) do
    {:ok, client} =
      SimClient.connect(ctx.host, ctx.port, client.token,
        device_id: client.device_id,
        timeout: 30_000
      )

    %{ctx | client: client, gateway: sandbox.gateway, sandbox: sandbox}
  end
end
