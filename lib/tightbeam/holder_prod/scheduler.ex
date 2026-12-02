defmodule Tightbeam.HolderProd.Scheduler do
  @moduledoc false
  use GenServer

  require Logger

  alias Tightbeam.{DB, HolderProd}
  alias Tightbeam.DB.Txn
  alias Tightbeam.HolderProd.TurnFinishMetrics

  @scan_interval :timer.minutes(1)
  @prune_interval :timer.hours(1)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def changed_in_txn(txn), do: Txn.handoff(txn, __MODULE__, :settings_changed)

  @impl true
  def init(opts) do
    TurnFinishMetrics.start()
    Process.send_after(self(), :prune_latency, @prune_interval)

    {:ok, %{db: Keyword.fetch!(opts, :db), timer: nil}, {:continue, :scan}}
  end

  @impl true
  def handle_continue(:scan, state), do: {:noreply, scan_and_schedule(state)}

  @impl true
  def handle_cast(:settings_changed, state), do: {:noreply, scan_and_schedule(state)}

  @impl true
  def handle_info({:timeout, timer, :scan}, %{timer: timer} = state),
    do: {:noreply, scan_and_schedule(%{state | timer: nil})}

  def handle_info({:timeout, _stale, :scan}, state), do: {:noreply, state}

  def handle_info(:prune_latency, state) do
    TurnFinishMetrics.prune()
    Process.send_after(self(), :prune_latency, @prune_interval)
    {:noreply, state}
  end

  defp scan_and_schedule(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    result = DB.background_pass(fn -> HolderProd.sweep(state.db, System.system_time(:millisecond)) end)

    timer =
      case result do
        {:ok, {"off", 0}} ->
          nil

        {:ok, {"report-only", count}} when count > 0 ->
          Logger.info("holder_prod_would_send count=#{count}")
          schedule()

        {:error, error} ->
          Logger.warning("holder prod sweep deferred: #{inspect(error)}")
          schedule()

        _ ->
          schedule()
      end

    %{state | timer: timer}
  end

  # Eligibility depends on cross-record activity; reconciling on a slow
  # independent timer avoids running the global query on every turn end.
  defp schedule, do: :erlang.start_timer(@scan_interval, self(), :scan)
end
