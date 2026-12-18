defmodule Tightbeam.InspectMeasurement do
  @moduledoc false

  def seed_history(db) do
    # Synthetic terminal history matching observed table cardinalities; no live data.
    :ok =
      Tightbeam.DB.execute(db, """
      WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<7964)
      INSERT INTO sessions
        (sessionKey,displayName,ownerUserId,origin,archetype,harness,provider,model,host,state,createdAt,updatedAt)
      SELECT 'history-session-'||x,'fixture','carla','process:fixture','default','claude',
        'anthropic','fable','testhost','retired',0,0 FROM n;
      INSERT INTO notice_batches
        (batchId,recipientAddress,sessionKey,visibilityScope,policyRevision,state,dueAt,openedAt)
      VALUES ('history-batch','session:k1','k1','fixture','fixture','canceled',0,0);
      """)

    seed_rows(db, 1_749_000, """
      INSERT INTO wakes (wakeId, sessionKey, origin, prompt, dueAt, state, createdAt, firedAt)
      SELECT 'history-wake-'||x, 'k1', 'process:fixture', 'fixture history', 0, 'fired', 0, 1 FROM n;
    """)

    seed_rows(db, 521_400, """
      INSERT INTO notice_batch_members
        (memberId,batchId,sourceWakeId,policyRef,recipientAddress,visibilityScope,publicationSeq,
         policyRevision,senderPrincipal,cause,class,payload,renderedBytes,state,addedAt,
         canceledAt,cancellationRef)
      SELECT 'history-member-'||x,'history-batch','history-wake-'||x,'fixture','session:k1',
         'fixture',x,'fixture','process:fixture','fixture','fyi','{}',2,'canceled',0,1,'fixture'
      FROM n;
    """)
  end

  defp seed_rows(db, count, insert) do
    for first <- 1..count//50_000 do
      last = min(first + 49_999, count)

      :ok =
        Tightbeam.DB.execute(db, """
        WITH RECURSIVE n(x) AS (VALUES(#{first}) UNION ALL SELECT x+1 FROM n WHERE x<#{last})
        #{insert}
        """)
    end
  end

  # Trace only the inspect caller: background work and fixture writes are excluded.
  # Record function names, timings and counts, never arguments or response contents.
  def run(fun) do
    targets = [
      {Tightbeam.DB, :query, 3},
      {Tightbeam.Org, :list_for_user, 3},
      {Tightbeam.Wakes, :list_pending, 1},
      {Tightbeam.NoticeBatcher, :source_refs, 2},
      {Tightbeam.NoticeBatcher, :source_refs_many, 2},
      {Tightbeam.SessionPoAssociations, :get, 2},
      {Tightbeam.SessionPoAssociations, :get_many, 2},
      {Tightbeam.RecordFyis, :list_many, 3},
      {Tightbeam.Gateway, :inspect_session, 2},
      {Tightbeam.Gateway, :inspect_session, 3},
      {Tightbeam.Gateway, :picker_catalog, 2}
    ]

    for {module, _, _} <- targets, do: Code.ensure_loaded!(module)

    for target <- targets do
      :erlang.trace_pattern(target, [{:_, [], [{:return_trace}]}], [:local])
    end

    parent = self()

    task =
      Task.async(fn ->
        :erlang.trace(self(), true, [:call, :monotonic_timestamp, {:tracer, parent}])
        result = :timer.tc(fun)
        :erlang.trace(self(), false, [:call])
        result
      end)

    {elapsed, result} = Task.await(task, :infinity)
    ref = :erlang.trace_delivered(task.pid)

    receive do
      {:trace_delivered, _, ^ref} -> :ok
    end

    stats = drain(%{}, %{})
    for target <- targets, do: :erlang.trace_pattern(target, false, [:local])
    {result, %{elapsed_us: elapsed, stages: stats}}
  end

  defp drain(starts, stats) do
    receive do
      {:trace_ts, _pid, :call, {module, function, args}, time} ->
        key = {module, function, length(args)}
        drain(Map.put(starts, key, time), stats)

      {:trace_ts, _pid, :return_from, key, _value, time} ->
        duration = System.convert_time_unit(time - Map.fetch!(starts, key), :native, :microsecond)
        stats = Map.update(stats, key, {1, duration}, fn {n, us} -> {n + 1, us + duration} end)
        drain(Map.delete(starts, key), stats)
    after
      0 -> stats
    end
  end
end
