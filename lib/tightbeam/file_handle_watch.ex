defmodule Tightbeam.FileHandleWatch do
  @moduledoc """
  Warns when the gateway's own open file handles pass 80% of its soft
  open-file limit, before the gateway runs out and starts refusing
  connections.

  Nothing announces a change in the handle count, so this is a slow periodic
  check. Each check lists `/proc/self/fd` and reads the soft limit from
  `/proc/self/limits`. Where those do not exist, as on macOS, the watch does
  not start.

  Each crossing logs one warning naming the count and the limit, and files one
  `gateway.file-handles-high` condition fact (scope `gateway`). The watch
  re-arms only after the count drops back below the threshold. The fact gates
  nothing; sessions may wait on it.
  """

  use GenServer
  require Logger

  alias Tightbeam.ConditionFacts

  @interval_ms 60_000
  @threshold_percent 80
  @fd_dir "/proc/self/fd"
  @limits "/proc/self/limits"
  @fact_kind "gateway.file-handles-high"
  @fact_scope "gateway"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    if File.exists?(@limits) and File.dir?(@fd_dir) do
      interval =
        Keyword.get_lazy(opts, :interval_ms, fn ->
          Application.get_env(:tightbeam, :file_handle_check_ms, @interval_ms)
        end)

      send(self(), :check)

      {:ok,
       %{
         db: Keyword.fetch!(opts, :db),
         scheduler: Keyword.get(opts, :scheduler, Tightbeam.WakeScheduler),
         interval: interval,
         above?: false
       }}
    else
      :ignore
    end
  end

  @impl true
  def handle_info(:check, state) do
    Process.send_after(self(), :check, state.interval)
    {:noreply, check(state)}
  end

  defp check(state) do
    case sample() do
      {:ok, open, limit} ->
        above? = open * 100 > limit * @threshold_percent
        if above? and not state.above?, do: report(state, open, limit)
        %{state | above?: above?}

      :unavailable ->
        state
    end
  end

  defp report(state, open, limit) do
    Logger.warning(
      "gateway open file handles at #{open} of soft limit #{limit} " <>
        "(above #{@threshold_percent}%)"
    )

    try do
      case ConditionFacts.file(state.db, state.scheduler, %{
             kind: @fact_kind,
             scope: @fact_scope,
             origin: "process:tightbeam"
           }) do
        {:error, error} -> Logger.warning("#{@fact_kind} fact not filed: #{inspect(error)}")
        _fact -> :ok
      end
    rescue
      error ->
        Logger.warning("#{@fact_kind} fact not filed: #{Exception.message(error)}")
    end
  end

  @doc false
  def sample do
    with {:ok, entries} <- File.ls(@fd_dir),
         {:ok, limits} <- File.read(@limits),
         [_, soft] <- Regex.run(~r/^Max open files\s+(\d+)\s/m, limits) do
      {:ok, length(entries), String.to_integer(soft)}
    else
      _ -> :unavailable
    end
  end
end
