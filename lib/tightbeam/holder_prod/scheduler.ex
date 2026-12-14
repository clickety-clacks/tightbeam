defmodule Tightbeam.HolderProd.Scheduler do
  @moduledoc false
  use GenServer

  require Logger

  alias Tightbeam.{DB, FeatureFlags, HolderProd}
  alias Tightbeam.DB.Txn
  alias Tightbeam.HolderProd.TurnFinishMetrics

  @prune_interval :timer.hours(1)
  @max_timer_ms 4_294_967_295

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def changed_in_txn(txn, "holder-prod-scan-interval-seconds", seconds),
    do: Txn.handoff(txn, __MODULE__, {:scan_interval_changed, seconds})

  def changed_in_txn(txn, _setting, _value),
    do: Txn.handoff(txn, __MODULE__, :settings_changed)

  @impl true
  def init(opts) do
    TurnFinishMetrics.start()
    Process.send_after(self(), :prune_latency, @prune_interval)

    state = %{
      db: Keyword.fetch!(opts, :db),
      timer: nil,
      interval_seconds: FeatureFlags.read(:holder_prod_scan_interval_seconds)
    }

    {:ok, state, {:continue, :scan}}
  end

  @impl true
  def handle_continue(:scan, state), do: {:noreply, scan_and_schedule(state)}

  @impl true
  def handle_cast({:scan_interval_changed, seconds}, state) do
    # Keep the committed cadence even when the activation scan defers.
    {:noreply, scan_and_schedule(%{state | interval_seconds: seconds})}
  end

  def handle_cast(:settings_changed, state), do: {:noreply, scan_and_schedule(state)}

  @impl true
  def handle_info({:timeout, timer, {:scan, due_at}}, %{timer: timer} = state) do
    if due_at <= System.monotonic_time(:millisecond) do
      {:noreply, scan_and_schedule(%{state | timer: nil})}
    else
      {:noreply, %{state | timer: schedule_at(due_at)}}
    end
  end

  def handle_info({:timeout, _stale, {:scan, _due_at}}, state), do: {:noreply, state}

  def handle_info(:prune_latency, state) do
    TurnFinishMetrics.prune()
    Process.send_after(self(), :prune_latency, @prune_interval)
    {:noreply, state}
  end

  defp scan_and_schedule(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    case DB.background_pass(fn -> HolderProd.scan(state.db, System.system_time(:millisecond)) end) do
      {:ok, {%{mode: mode, scan_interval_seconds: seconds}, count}} ->
        if mode == "report-only" and count > 0 do
          Logger.info("holder_prod_would_send count=#{count}")
        end

        timer = if mode == "off", do: nil, else: schedule(seconds)
        %{state | timer: timer, interval_seconds: seconds}

      {:error, error} ->
        Logger.warning("holder prod sweep deferred: #{inspect(error)}")
        %{state | timer: schedule(state.interval_seconds)}

      :ok ->
        %{state | timer: schedule(state.interval_seconds)}
    end
  end

  # Eligibility depends on cross-record activity; reconciling on a slow
  # independent timer avoids running the global query on every turn end.
  defp schedule(seconds), do: schedule_at(System.monotonic_time(:millisecond) + seconds * 1_000)

  # Long configured intervals can outlast a single runtime timer.
  defp schedule_at(due_at) do
    delay = min(@max_timer_ms, max(0, due_at - System.monotonic_time(:millisecond)))
    :erlang.start_timer(delay, self(), {:scan, due_at})
  end
end
