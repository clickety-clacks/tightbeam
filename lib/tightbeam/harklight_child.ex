defmodule Tightbeam.HarklightChild do
  @moduledoc false
  require Logger

  alias Tightbeam.ErrorDiagnostic

  # The wrapper reserves this status for an unsuccessful output drain.
  @unverified_exit 125

  def verified_exit?(status), do: status in 0..(@unverified_exit - 1) and status != 101

  # The caller owns the port while it waits for the helper's lifetime lock.
  # Forwarding starts only after the caller accepts the ready child.
  def open(key, executable, args, opts) do
    {helper, lock} = paths(key, opts)
    register = Keyword.get(opts, :register_port)
    admission = if is_function(register, 1), do: ["--admit-before-start"], else: []

    options = [
      :binary,
      :exit_status,
      args: ["harklight-child", "--lock", lock] ++ admission ++ ["--", executable | args]
    ]

    options =
      if Keyword.get(opts, :stderr_to_stdout, true),
        do: [:stderr_to_stdout | options],
        else: options

    # A named Harklight account's settings apply over the inherited environment.
    options =
      case Keyword.get(opts, :env, []) do
        [] -> options
        env -> [{:env, Enum.map(env, &port_env/1)} | options]
      end

    port = Port.open({:spawn_executable, helper}, options)

    case admit(port, register) do
      {:ok, initial} ->
        {:ok, port, initial}

      error ->
        request_stop(port)
        if Port.info(port), do: Port.close(port)
        error
    end
  rescue
    error ->
      Logger.warning("Harklight child launch failed (#{helper_error(error)}).")

      {:error, {:child_launch, Exception.message(error)}}
  end

  defp port_env({key, nil}), do: {String.to_charlist(key), false}
  defp port_env({key, value}), do: {String.to_charlist(key), String.to_charlist(value)}

  def command({manager, handle, executable}, args) do
    case Tightbeam.HarklightAgent.launch_feed(manager, handle, executable, args) do
      {:ok, port, initial, _token} -> collect(port, initial, :admitted)
      {:error, reason} -> raise "Harklight child launch refused: #{inspect(reason)}"
    end
  end

  def collect(port, initial, admission \\ :waiting) do
    try do
      if admission == :waiting, do: true = Port.command(port, "continue\n")
      collect_output(port, [initial])
    after
      request_stop(port)
      if Port.info(port), do: Port.close(port)
    end
  end

  defp admit(port, register) do
    case read_signal(port, "") do
      {:locked, initial} when is_function(register, 1) ->
        with :ok <- register.(port),
             :ok <- continue(port),
             {:ready, output} <- read_signal(port, initial) do
          {:ok, output}
        else
          {:locked, _} -> {:error, :child_readiness_invalid}
          error -> error
        end

      {:ready, initial} when is_function(register, 1) ->
        # Test helpers implementing the earlier ready handshake still register
        # before releasing the wrapper.
        with :ok <- register.(port),
             :ok <- continue(port) do
          {:ok, initial}
        end

      {:ready, initial} ->
        {:ok, initial}

      {:locked, _} ->
        {:error, :child_readiness_invalid}

      error ->
        error
    end
  catch
    :exit, reason ->
      request_stop(port)
      if Port.info(port), do: Port.close(port)
      exit(reason)
  end

  defp continue(port) do
    if Port.command(port, "continue\n"),
      do: :ok,
      else: {:error, :child_readiness_unknown}
  end

  def request_stop(port) do
    if Port.info(port), do: Port.command(port, "stop
")
    :ok
  rescue
    ArgumentError -> :ok
  end

  def await_stopped(key, opts) do
    {helper, lock} = paths(key, opts)

    case System.cmd(helper, ["harklight-child", "--lock", lock, "--wait"], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {_, status} -> {:error, {:child_exit_unconfirmed, status}}
    end
  rescue
    error ->
      Logger.warning("Harklight child wait failed (#{helper_error(error)}).")
      {:error, {:child_exit_unconfirmed, Exception.message(error)}}
  end

  defp helper_error(%ErlangError{original: reason})
       when reason in [:enoent, :eacces, :eperm, :enotdir, :enoexec, :emfile, :enfile, :eagain],
       do: "ErlangError, #{reason}"

  defp helper_error(error), do: ErrorDiagnostic.safe_log_summary(error)

  defp paths(key, opts) do
    base = Keyword.get_lazy(opts, :base_dir, &Tightbeam.BaseDir.resolve/0)
    helper = Keyword.get(opts, :cli_path, Path.join([base, "bin", "tightbeam"]))
    id = :crypto.hash(:sha256, :erlang.term_to_binary(key)) |> Base.encode16(case: :lower)
    {helper, Path.join([base, "harklight-children", id <> ".lock"])}
  end

  defp read_signal(port, pending) do
    receive do
      {^port, {:data, bytes}} ->
        case :binary.split(pending <> bytes, "
") do
          ["TIGHTBEAM_CHILD_LOCKED", rest] -> {:locked, rest}
          ["TIGHTBEAM_CHILD_READY", rest] -> {:ready, rest}
          [_] -> read_signal(port, pending <> bytes)
          _ -> {:error, :child_readiness_invalid}
        end

      {^port, {:exit_status, status}} ->
        {:error, {:child_start_failed, status}}
    after
      30_000 -> {:error, :child_readiness_unknown}
    end
  end

  defp collect_output(port, chunks) do
    receive do
      {^port, {:data, bytes}} ->
        collect_output(port, [bytes | chunks])

      {^port, {:exit_status, status}} ->
        {chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}

      {:EXIT, pid, reason} when is_pid(pid) ->
        exit(reason)
    end
  end
end
