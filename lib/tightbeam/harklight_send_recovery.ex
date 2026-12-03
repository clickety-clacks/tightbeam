defmodule Tightbeam.HarklightSendRecovery do
  @moduledoc false

  use GenServer
  require Logger

  alias Tightbeam.{HarklightLifecycle, HarklightSend, SchedulerMisses}

  @initial_backoff :timer.minutes(1)
  @max_backoff :timer.minutes(5)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    {:ok, %{db: Keyword.fetch!(opts, :db), opts: opts, timer: nil, backoff: @initial_backoff},
     {:continue, :startup}}
  end

  @impl true
  def handle_continue(:startup, state) do
    state = scan(state, :startup)

    # Replay held terminals at boot even if the pending-send scan was refused.
    # A send that binds on a later retry also replays terminals in finish_send.
    case run(fn -> HarklightLifecycle.process_terminals(state.db, state.opts) end) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Harklight startup terminal replay failed: #{inspect(reason)}")
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:timeout, timer, :retry}, %{timer: timer} = state) do
    {:noreply, scan(%{state | timer: nil}, :retry)}
  end

  def handle_info({:timeout, _, :retry}, state), do: {:noreply, state}

  defp scan(state, trigger) do
    opts =
      if trigger == :retry do
        Keyword.put(
          state.opts,
          :on_recovered,
          &SchedulerMisses.record(:harklight_send_recovery, &1)
        )
      else
        state.opts
      end

    case run(fn -> HarklightSend.recover_pending_scan(state.db, opts) end) do
      {:ok, %{pending: pending, recovered: recovered}} ->
        outcome = if pending == 0, do: :empty, else: :scanned

        Logger.info(
          "Harklight send recovery #{outcome}: pending=#{pending} recovered=#{recovered}"
        )

        report(trigger, outcome, %{pending: pending, recovered: recovered})
        %{state | backoff: @initial_backoff}

      {:error, reason} ->
        timer = :erlang.start_timer(state.backoff, self(), :retry)

        Logger.warning(
          "Harklight send recovery scan failed: #{inspect(reason)} retry_ms=#{state.backoff}"
        )

        report(trigger, :failed, %{retry_ms: state.backoff})
        %{state | timer: timer, backoff: min(2 * state.backoff, @max_backoff)}
    end
  end

  defp report(trigger, outcome, measurements) do
    :telemetry.execute([:tightbeam, :harklight, :send_recovery], measurements, %{
      trigger: trigger,
      outcome: outcome
    })
  end

  # Keep a failed pass from turning into a supervisor restart loop.
  defp run(pass) do
    pass.()
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end
end
