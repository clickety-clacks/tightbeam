defmodule Tightbeam.DBOwnerWatchdog do
  @moduledoc false
  # Observation only. The completed-statement report in DBObservation cannot
  # name a statement that never finishes, so while the database owner has been
  # inside one statement longer than the threshold, this process logs that
  # statement, the code that issued it and the elapsed time on every interval.
  #
  # The owner records only its in-flight statement in a table it owns: one
  # insert when a statement starts and one delete when it ends. The watchdog
  # reads that table and never calls into the owner, so it keeps reporting
  # while the owner is busy inside SQLite.
  require Logger

  alias Tightbeam.DBObservation

  @doc false
  def start(owner) do
    table = :ets.new(__MODULE__, [:set, :public, read_concurrency: true])
    :persistent_term.put({__MODULE__, owner}, table)
    spawn(fn -> watch(owner, table) end)
    :ok
  end

  @doc false
  def stop(owner), do: :persistent_term.erase({__MODULE__, owner})

  @doc false
  # Called by the owner when one of its statements starts. Other processes,
  # such as reader connections, are not watched.
  def started(sql, envelope) do
    case :persistent_term.get({__MODULE__, self()}, nil) do
      nil ->
        nil

      table ->
        envelope = envelope || %{}
        callback = Map.get(envelope, :callback)
        operation = Map.get(envelope, :operation)

        :ets.insert(
          table,
          {:inflight, System.monotonic_time(:millisecond), sql, callback, operation}
        )

        table
    end
  end

  @doc false
  def finished(nil), do: :ok

  def finished(table) do
    :ets.delete(table, :inflight)
    :ok
  end

  defp watch(owner, table) do
    monitor = Process.monitor(owner)
    loop(owner, table, monitor)
  end

  defp loop(owner, table, monitor) do
    receive do
      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        stop(owner)
    after
      setting(:db_owner_watchdog_interval_ms, 5_000) ->
        report(table)
        loop(owner, table, monitor)
    end
  end

  defp report(table) do
    case :ets.lookup(table, :inflight) do
      [{:inflight, started, sql, callback, operation}] ->
        elapsed = System.monotonic_time(:millisecond) - started

        if elapsed >= setting(:db_owner_watchdog_threshold_ms, 5_000) do
          Logger.warning(
            "database owner statement still running after #{elapsed}ms; " <>
              "caller=#{DBObservation.owner_caller(%{callback: callback})} " <>
              "operation=#{operation || "unknown"} sql=#{DBObservation.loggable_sql(sql)}"
          )
        end

      [] ->
        :ok
    end
  rescue
    # The owner's table ends with the owner; the DOWN message follows.
    ArgumentError -> :ok
  end

  defp setting(key, default), do: Application.get_env(:tightbeam, key, default)
end
