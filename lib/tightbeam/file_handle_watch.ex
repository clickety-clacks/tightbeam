defmodule Tightbeam.FileHandleWatch do
  @moduledoc """
  Warns when the gateway's own open file handles pass 80% of its soft
  open-file limit, before the gateway runs out and starts refusing
  connections.

  Nothing announces a change in the handle count, so this is a slow periodic
  check. Each check lists `/proc/self/fd` and reads the soft limit from
  `/proc/self/limits`. Where those do not exist, as on macOS, the watch does
  not start. If listing fails because the process or system is out of file
  handles, the check counts as above the threshold with the count unknown,
  using the last limit read.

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
      send(self(), :check)

      {:ok,
       %{
         db: Keyword.fetch!(opts, :db),
         interval: Application.get_env(:tightbeam, :file_handle_check_ms, @interval_ms),
         limit: nil,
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
    limit = soft_limit() || state.limit

    case {File.ls(@fd_dir), limit} do
      {_, nil} ->
        state

      {{:ok, entries}, limit} ->
        open = length(entries)
        above? = open * 100 > limit * @threshold_percent
        if above? and not state.above?, do: report(state, open, limit)
        %{state | limit: limit, above?: above?}

      {{:error, reason}, limit} when reason in [:emfile, :enfile] ->
        if not state.above?, do: report(state, "unknown (#{reason})", limit)
        %{state | limit: limit, above?: true}

      {{:error, _reason}, limit} ->
        %{state | limit: limit}
    end
  end

  defp report(state, open, limit) do
    Logger.warning(
      "gateway open file handles at #{open} of soft limit #{limit} " <>
        "(above #{@threshold_percent}%)"
    )

    try do
      case ConditionFacts.file(state.db, Tightbeam.WakeScheduler, %{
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

  defp soft_limit do
    with {:ok, limits} <- File.read(@limits),
         [_, soft] <- Regex.run(~r/^Max open files\s+(\d+)\s/m, limits) do
      String.to_integer(soft)
    else
      _ -> nil
    end
  end
end
