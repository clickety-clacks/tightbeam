Code.require_file("../test/support/load_client_e2e.exs", __DIR__)

e2e = Path.expand("../e2e", __DIR__)

{:ok, _, _} =
  Kernel.ParallelCompiler.compile(
    Path.wildcard(Path.join(e2e, "support/*.ex")) ++
      Path.wildcard(Path.join(e2e, "sandbox/*.ex")),
    return_diagnostics: true
  )

defmodule Tightbeam.Perf do
  alias Tightbeam.ClientE2E.{LegGateway, SimClient, Substrate}
  alias Tightbeam.E2E.{Harnesses, Package, Scripted}

  @host "e2e"
  @lanes 4
  @rounds 16
  @interval_ms 1_000
  @history 20_000
  @fact "perf.fixture.ready"
  @prompt "Reply with exactly PERF OK."

  def run(out) do
    root = System.fetch_env!("PERF_RUN_ROOT")
    package = Package.resolve!(System.fetch_env!("PERF_PACKAGE"), root, File.cwd!(), out)
    harness = Enum.find(Harnesses.resolve(), &(&1.name == "claude"))
    true = harness.available == :ok

    write(out, "inputs.json", %{
      commit: package.commit,
      package_sha256: package.sha256,
      checksum_verified: package.sums_verified,
      model: harness.model,
      lanes: @lanes,
      rounds: @rounds,
      interval_ms: @interval_ms,
      history_messages: @history
    })

    {:ok, template} =
      Scripted.prepare(%{
        package_dir: package.dir,
        machine: @host,
        run_root: root,
        npm_cache: Path.join(root, "npm-cache"),
        harnesses: ["claude"]
      })

    true = template.netns
    dir = Path.join(root, "workload")
    base = Path.join(dir, "base")
    for sub <- ["home", "tmp"], do: File.mkdir_p!(Path.join(dir, sub))
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    {:ok, handle, prepared} =
      Scripted.start(template, %{dir: dir, base: base, port: port, test: "performance"})

    token = "tbc_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    File.write!(Path.join(base, "gateway.json"), JSON.encode!(%{"cliToken" => token}))
    File.chmod!(Path.join(base, "gateway.json"), 0o600)
    File.mkdir_p!(Path.join(base, "bin"))
    File.cp!(Path.join(package.dir, "bin/tightbeam"), Path.join(base, "bin/tightbeam"))

    opts = [
      package_dir: package.dir,
      repo_root: dir,
      wrap: prepared.wrap,
      boot_timeout_ms: 180_000,
      env:
        [
          {"HOME", Path.join(dir, "home")},
          {"TMPDIR", Path.join(dir, "tmp")},
          {"ERL_FLAGS", "+S 2:2 +SDcpu 1 +SDio 1"},
          {"TIGHTBEAM_LOCAL_HOST_NAME", @host},
          {"TIGHTBEAM_DEFAULT_HARNESS", "claude"},
          {"TIGHTBEAM_DEFAULT_MODEL", harness.model},
          {"TIGHTBEAM_DEFAULT_EFFORT", harness.effort}
        ] ++ prepared.env
    ]

    try do
      {paired, lanes, history} =
        with_gateway(base, port, opts, out, "fixture", fn _ ->
          {:ok, pair} = SimClient.pair("127.0.0.1", port, device_id: "perf", claimed_name: "perf")
          {:ok, client} = SimClient.connect("127.0.0.1", port, pair.token, device_id: "perf")

          try do
            keys = for index <- 0..@lanes, do: stream!(client, index)
            [history | lanes] = keys
            {pair, lanes, history}
          after
            SimClient.disconnect(client)
          end
        end)

      seed!(base, history)

      write(out, "fixture.json", %{
        history_messages: @history,
        sqlite_bytes: File.stat!(Path.join(base, "state.db")).size
      })

      File.rm_rf!(Path.join(base, "diagnostics"))
      File.rm(Path.join(base, "gateway.log"))
      File.mkdir_p!(Path.join(base, "diagnostics"))
      File.touch!(Path.join(root, "capture-start"))
      await_capture!(root, now() + 10_000)
      start = now()

      with_gateway(base, port, opts, out, "populated", fn gateway ->
        sample(out, "startup", "populated_ready", "ms", now() - start)
        client = %SimClient{host: "127.0.0.1", port: port, token: paired.token}
        actor = {client, token, paired.user_id}
        item = call!(actor, "work-item-create", %{"title" => "Synthetic benchmark"})
        work = item["workItemId"] || get_in(item, ["workItem", "id"]) || item["id"]
        if not is_binary(work), do: raise("fixture work item has no ID")
        burst(out, gateway, actor, lanes, work)
      end)
    after
      Scripted.stop(handle)

      for path <- prepared.logs, File.regular?(path) do
        File.cp!(path, Path.join(out, Path.basename(path)))
      end

      requests = Scripted.requests(handle)

      write(out, "scripted-model.json", %{
        model_posts: Enum.count(requests, &(&1["method"] == "POST")),
        blocked_attempts: length(Scripted.attempts(handle))
      })
    end
  end

  defp await_capture!(root, deadline) do
    cond do
      File.exists?(Path.join(root, "capture-ready")) ->
        :ok

      now() >= deadline ->
        raise "diagnostic capture did not arm before populated startup"

      true ->
        Process.sleep(20)
        await_capture!(root, deadline)
    end
  end

  defp with_gateway(base, port, opts, out, phase, fun) do
    result = LegGateway.boot(base, port, opts)
    gateway = elem(result, tuple_size(result) - 1)

    try do
      case result do
        {:ok, _} ->
          :ok = LegGateway.await_runnable(gateway, "claude", @host)
          fun.(gateway)

        {:error, reason, _} ->
          raise "packaged gateway failed to boot: #{inspect(reason)}"
      end
    after
      cleanup = LegGateway.teardown(gateway, remove: false)
      write(out, "#{phase}-teardown.json", %{status: inspect(cleanup)})

      if File.regular?(gateway.log_path),
        do: File.cp!(gateway.log_path, Path.join(out, "#{phase}-gateway.log"))

      if phase == "populated" do
        copy_diagnostics(base, out)
      end

      if cleanup != :ok, do: raise("packaged gateway teardown failed")
    end
  end

  defp stream!(client, index) do
    {status, result} =
      SimClient.post_json(client, "/api/streams", %{
        "displayName" => "Perf lane #{index}",
        "idempotencyKey" => "perf-lane-#{index}"
      })

    true = status in [200, 201]
    key = get_in(result, ["stream", "sessionKey"]) || result["sessionKey"]
    true = is_binary(key)
    key
  end

  defp seed!(base, session) do
    # The stream key came from this gateway. Quote it as a SQLite literal.
    key = "'" <> String.replace(session, "'", "''") <> "'"

    sql = """
    BEGIN IMMEDIATE;
    WITH RECURSIVE rows(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM rows WHERE n < #{@history})
    INSERT INTO messages (id, sessionKey, role, content, timestamp, llmVisibleMessageId)
    SELECT 'perf-history-' || n, #{key},
      CASE n % 2 WHEN 0 THEN 'assistant' ELSE 'user' END,
      'Synthetic historical message ' || n, 1700000000000+n, 'perf-visible-' || n
    FROM rows;
    COMMIT;
    """

    {_, 0} = System.cmd("sqlite3", [Path.join(base, "state.db"), sql], stderr_to_stdout: true)
  end

  defp burst(out, gateway, actor, lanes, work) do
    since = System.system_time(:millisecond)
    start = now()

    write(out, "burst-window.json", %{since_ms: since})

    frames =
      Enum.map(1..@rounds, fn round ->
        Process.sleep(max(0, start + (round - 1) * @interval_ms - now()))

        events =
          lanes
          |> Enum.with_index()
          |> Task.async_stream(
            fn {lane, index} ->
              try do
                {:ok, stimulus(actor, lane, work, round, index)}
              rescue
                error -> {:error, Exception.message(error)}
              end
            end,
            max_concurrency: @lanes,
            timeout: 60_000
          )
          |> Enum.map(fn
            {:ok, {:ok, event}} -> event
            {:ok, {:error, error}} -> raise error
            {:exit, reason} -> raise "stimulus worker stopped: #{inspect(reason)}"
          end)

        sample_process(out, gateway)
        events
      end)
      |> List.flatten()

    {rows, delivery} = await_deliveries(gateway, frames)

    until = System.system_time(:millisecond) + 1
    write(out, "burst-window.json", %{since_ms: since, until_ms: until})

    write(out, "delivery.json", rows)
    write(out, "delivery-coverage.json", delivery)

    unless delivery.missing == [] and delivery.duplicates == [],
      do: raise("drain has missing or duplicate source deliveries; see delivery-coverage.json")

    report = call!(actor, "holder-prod-report", %{"since" => since, "until" => until})
    write(out, "holder-prod-report.json", report)
    {client, _, _} = actor
    {200, version} = SimClient.get(client, "/version")
    write(out, "diagnostics-health.json", version["diagnostics"])

    for row <- rows do
      if row["stimulus"] == "fact" and row["firedBy"] == "condition" and is_integer(row["factAt"]) do
        sample(out, "burst", "condition_fact_to_delivery", "ms", row["startedAt"] - row["factAt"])
      end

      if is_integer(row["firedAt"]) do
        sample(
          out,
          "burst",
          "#{row["stimulus"]}_to_wake_fired",
          "ms",
          row["firedAt"] - row["createdAt"]
        )
      end

      sample(
        out,
        "burst",
        "#{row["stimulus"]}_to_delivery",
        "ms",
        row["startedAt"] - row["createdAt"]
      )

      sample(
        out,
        "burst",
        "#{row["stimulus"]}_to_turn_end",
        "ms",
        row["endedAt"] - row["createdAt"]
      )
    end

    sample(out, "burst", "delivered_sources", "count", length(rows))

    sample(
      out,
      "burst",
      "terminal_turns",
      "count",
      rows |> Enum.uniq_by(& &1["turnSeq"]) |> length()
    )

    if Enum.any?(rows, &(&1["status"] != "delivered")), do: raise("some turns failed")

    if Enum.any?(rows, &(&1["stimulus"] == "fact" and &1["firedBy"] != "condition")),
      do: raise("a conditional wake was not recognized by its fact")

    case get_in(report, ["cost", "turnFinish"]) do
      %{"since" => ^since, "until" => ^until, "count" => count}
      when is_integer(count) and count > 0 ->
        :ok

      _ ->
        raise "TurnFinishMetrics returned no observations for the measured burst window"
    end
  end

  defp stimulus(actor, lane, work, round, index) do
    id = "perf-#{round}-#{index}"

    case rem(round + index, 3) do
      0 ->
        wake = call!(actor, "wake", %{"prompt" => @prompt}, lane)
        {"wake", "w.wakeId", wake["wakeId"]}

      1 ->
        wake =
          call!(
            actor,
            "wake",
            %{
              "prompt" => @prompt,
              "conditionKind" => @fact,
              "conditionScope" => id,
              "afterMs" => 180_000,
              "waitReason" => "Synthetic fact recognition"
            },
            lane
          )

        call!(actor, "condition", %{"kind" => @fact, "scope" => id})
        {"fact", "w.wakeId", wake["wakeId"]}

      2 ->
        dispatch =
          call!(
            actor,
            "dispatch",
            %{
              "workItemId" => work,
              "subject" => id,
              "effectKind" => "evidence",
              "brief" => @prompt
            },
            lane
          )

        {"dispatch", "w.assignmentId",
         dispatch["assignmentId"] || get_in(dispatch, ["assignment", "id"]) || dispatch["id"]}
    end
  end

  defp await_deliveries(gateway, events) do
    if Enum.any?(events, fn {_, _, id} -> not is_binary(id) end),
      do: raise("stimulus had no recorded identifier")

    by_id = Map.new(events, fn {kind, _column, id} -> {id, kind} end)
    if map_size(by_id) != length(events), do: raise("stimuli reused a source identifier")
    {wake_ids, assignment_ids} = Enum.split_with(events, &(elem(&1, 1) == "w.wakeId"))
    wakes = sql_ids(wake_ids)
    assignments = sql_ids(assignment_ids)

    sql = """
    SELECT CASE WHEN w.wakeId IN (#{wakes}) THEN w.wakeId ELSE w.assignmentId END AS source,
           w.createdAt, w.firedAt, w.firedBy, t.startedAt, t.endedAt,
           t.status, t.seq AS turnSeq,
           (SELECT MIN(f.ts) FROM condition_facts f
            WHERE f.kind=w.conditionKind AND f.scope=w.conditionScope) AS factAt
    FROM wakes w JOIN turns t ON t.seq=w.deliveredTurnSeq
    WHERE (w.wakeId IN (#{wakes}) OR w.assignmentId IN (#{assignments}))
      AND w.digest=0 AND t.endedAt IS NOT NULL
    UNION ALL
    SELECT a.id, a.openedAt, NULL, NULL, t.startedAt, t.endedAt, t.status, t.seq, NULL
    FROM assignments a JOIN turns t ON t.assignmentId=a.id
    WHERE a.id IN (#{assignments}) AND t.wakeId IS NULL AND t.endedAt IS NOT NULL
    """

    {rows, delivery} =
      collect(
        gateway.base_dir,
        sql,
        Map.keys(by_id),
        now() + 180_000
      )

    {Enum.map(rows, &Map.put(&1, "stimulus", Map.fetch!(by_id, &1["source"]))), delivery}
  end

  defp sql_ids(events) do
    Enum.map_join(events, ",", fn {_, _, id} ->
      "'" <> String.replace(id, "'", "''") <> "'"
    end)
  end

  defp collect(base, sql, expected, deadline) do
    rows = Substrate.query(base, sql)
    frequencies = Enum.frequencies_by(rows, & &1["source"])
    missing = Enum.reject(expected, &Map.has_key?(frequencies, &1))
    duplicates = for {id, count} <- frequencies, count > 1, do: id

    coverage = %{
      expected: length(expected),
      missing: Enum.sort(missing),
      duplicates: Enum.sort(duplicates)
    }

    if missing == [] or duplicates != [] or now() >= deadline do
      {rows, coverage}
    else
      Process.sleep(1_000)
      collect(base, sql, expected, deadline)
    end
  end

  defp call!(actor, verb, params, target \\ nil) do
    {client, token, user} = actor
    body = %{"verb" => verb, "params" => params, "asUser" => user}
    body = if target, do: Map.put(body, "sessionKey", target), else: body

    case SimClient.post_json_as(client, token, "/agent/dispatch", body) do
      {200, %{"result" => result}} when is_map(result) -> result
      {status, reply} -> raise "#{verb} returned #{status}: #{inspect(reply)}"
    end
  end

  defp sample_process(out, gateway) do
    pids = [to_string(gateway.os_pid) | LegGateway.descendant_pids(gateway.os_pid)]
    beam = Enum.find(pids, &(File.read("/proc/#{&1}/comm") == {:ok, "beam.smp\n"}))

    if beam do
      {:ok, status} = File.read("/proc/#{beam}/status")
      [_, kb] = Regex.run(~r/^VmRSS:\s+(\d+)\s+kB/m, status)
      {:ok, fds} = File.ls("/proc/#{beam}/fd")
      sample(out, "burst", "gateway_rss", "bytes", String.to_integer(kb) * 1_024)
      sample(out, "burst", "gateway_open_fds", "count", length(fds))
    end
  end

  defp copy_diagnostics(base, out) do
    paths = Path.wildcard(Path.join(base, "diagnostics/db-gateway-v1.log*"))
    dest = Path.join(out, "diagnostics")
    File.mkdir_p!(dest)
    for path <- paths, do: File.cp!(path, Path.join(dest, Path.basename(path)))
  end

  defp sample(out, journey, metric, unit, value) when is_number(value) do
    File.write!(Path.join(out, "samples.tsv"), "#{journey}\t#{metric}\t#{unit}\t#{value}\n", [
      :append
    ])
  end

  defp write(out, name, value), do: File.write!(Path.join(out, name), JSON.encode!(value) <> "\n")
  defp now, do: System.monotonic_time(:millisecond)
end

[out] = System.argv()
Tightbeam.Perf.run(out)
