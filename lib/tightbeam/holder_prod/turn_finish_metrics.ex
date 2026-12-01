defmodule Tightbeam.HolderProd.TurnFinishMetrics do
  @moduledoc false

  @retention_ms :timer.hours(24 * 7)
  @definition "Ledger.finish elapsed time for committed running-turn endings, including " <>
                "database queueing, commit, and inline recognition. Samples are held in memory " <>
                "and reset when the HolderProd scheduler restarts."

  # Owned by the scheduler. Terminal callers publish one row without using
  # the database writer or sending the scheduler another turn-end message.
  def start do
    table = :ets.new(__MODULE__, [:named_table, :public, :ordered_set, write_concurrency: true])
    :ets.insert(table, {:started_at, System.system_time(:millisecond)})
    :ok
  end

  def measure(db, finish) do
    case :ets.whereis(__MODULE__) do
      :undefined ->
        finish.()

      table ->
        {elapsed, committed} = :timer.tc(finish)
        if committed, do: record(table, db, elapsed)
        committed
    end
  end

  defp record(table, db, elapsed) do
    at = System.system_time(:millisecond)
    key = {at, System.unique_integer([:positive, :monotonic])}
    :ets.insert(table, {key, GenServer.whereis(db), elapsed})
  rescue
    # The temporary table can disappear during scheduler shutdown.
    ArgumentError -> :ok
  end

  def prune do
    cutoff = System.system_time(:millisecond) - @retention_ms
    :ets.select_delete(__MODULE__, [{{{:"$1", :_}, :_, :_}, [{:<, :"$1", cutoff}], [true]}])
  end

  def report(db, since, until) do
    {started_at, samples} =
      case :ets.whereis(__MODULE__) do
        :undefined -> {nil, []}
        table -> samples(table, GenServer.whereis(db), since, until)
      end

    samples = Enum.sort(samples)
    count = length(samples)

    %{
      definition: @definition,
      since: since,
      until: until,
      collectionStartedAt: started_at,
      count: count,
      p50Us: percentile(samples, count, 50),
      p95Us: percentile(samples, count, 95),
      maxUs: List.last(samples)
    }
  end

  defp samples(table, db, since, until) do
    started_at = :ets.lookup_element(table, :started_at, 2)

    selection =
      :ets.select(table, [
        {{{:"$1", :_}, db, :"$2"}, [{:>=, :"$1", since}, {:<, :"$1", until}], [:"$2"]}
      ])

    {started_at, selection}
  rescue
    ArgumentError -> {nil, []}
  end

  defp percentile(_samples, 0, _percent), do: nil

  defp percentile(samples, count, percent),
    do: Enum.at(samples, div(count * percent + 99, 100) - 1)
end
