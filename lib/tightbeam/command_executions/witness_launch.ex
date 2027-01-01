defmodule Tightbeam.CommandExecutions.WitnessLaunch do
  @moduledoc """
  Owns the gateway's launch channel for one witnessed execution.

  The installed supervisor reads its manifest from the channel's stdin and
  writes one JSON frame per line to its stdout. Only these frames become
  measurements. When the channel ends, whatever is not yet terminal is left
  without a trustworthy terminal result.
  """

  require Logger

  alias Tightbeam.CommandExecutions.Witness

  @max_line 65_536

  @doc """
  Start the channel after the intent has committed. `:on_change` is passed to
  every receipt write the channel makes; see `Witness`.
  """
  @spec start(Tightbeam.DB.server(), map(), keyword()) :: :ok
  def start(db, launch, opts \\ []) do
    supervisor = Keyword.get(opts, :task_supervisor, Tightbeam.TurnTaskSupervisor)
    on_change = Keyword.get(opts, :on_change)
    task = fn -> run(db, launch, on_change) end

    case Task.Supervisor.start_child(supervisor, task, restart: :temporary) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Witness.never_launched(
          db,
          launch.execution_id,
          "launch channel could not start: #{inspect(reason)}",
          on_change
        )
    end
  end

  @doc false
  def run(db, launch, on_change \\ nil)

  def run(
        db,
        %{execution_id: id, command: [program | args], manifest: manifest} = launch,
        on_change
      ) do
    # The command itself runs with exactly the caller's environment (the
    # supervisor passes it to execve), so nothing from the gateway's own
    # environment reaches it. The supervisor reads only its host pin here.
    provided =
      for {name, value} <- Map.get(launch, :env, %{}),
          do: {String.to_charlist(name), String.to_charlist(value)}

    port =
      try do
        Port.open({:spawn_executable, program}, [
          :binary,
          :exit_status,
          :use_stdio,
          {:line, @max_line},
          {:args, args},
          {:env, provided}
        ])
      rescue
        error ->
          Witness.never_launched(
            db,
            id,
            "launch channel could not open: #{Exception.message(error)}",
            on_change
          )

          nil
      end

    if port do
      try do
        Port.command(port, JSON.encode!(manifest) <> "\n")
        loop(db, id, port, "", on_change)
      rescue
        error ->
          Logger.warning(
            "witnessed execution #{id}: launch channel failed: #{Exception.message(error)}"
          )

          Witness.channel_closed(
            db,
            id,
            "launch channel failed before a terminal result",
            on_change
          )
      end
    end

    :ok
  end

  defp loop(db, id, port, partial, on_change) do
    receive do
      {^port, {:data, {:eol, chunk}}} ->
        frame(db, id, port, partial <> chunk, on_change)
        loop(db, id, port, "", on_change)

      {^port, {:data, {:noeol, chunk}}} ->
        loop(db, id, port, partial <> chunk, on_change)

      {^port, {:exit_status, status}} ->
        Witness.channel_closed(
          db,
          id,
          "launch channel closed with status #{status} before a terminal result",
          on_change
        )
    end
  end

  defp frame(db, id, port, line, on_change) do
    case JSON.decode(line) do
      {:ok, %{"executionId" => ^id} = frame} ->
        :ok = Witness.apply_frame(db, id, frame, on_change)

        # The supervisor tells the caller the command ended only after the
        # gateway has committed that result.
        if frame["frame"] == "exit",
          do: Port.command(port, JSON.encode!(%{"executionId" => id, "ack" => "exit"}) <> "\n")

      _ ->
        Logger.warning("witnessed execution #{id}: ignored an unrecognized launch frame")
    end
  end
end
