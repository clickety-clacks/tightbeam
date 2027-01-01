defmodule Tightbeam.SentinelSupervisor do
  @moduledoc """
  Runs every enabled sentinel on the gateway's host.

  The durable `sentinel_states` rows are the truth; this process reconciles running
  children to them at start and whenever a verb changes them. Each child runs the
  exact command bytes of the published identity (the shipped sentinel's come from
  the release), copied into its run directory under the base dir, with its own
  settings and nothing else of Tightbeam's environment. Its output is appended to `sentinel.log` there, and the command's
  SHA-256 is recorded on its state row and in the log.

  Each start also opens a launch record (`Tightbeam.SentinelLaunches`) and gives
  that child alone a fresh launch credential, so the gateway can tell a post
  made by the child it started from one that only names the sentinel. The
  record closes when the child exits or is stopped; a supervisor that starts
  closes any its predecessor left open.

  An exit restarts the child with capped backoff. After five consecutive exits
  within a minute of starting, the principal who last enabled it gets one wake;
  the sentinel keeps restarting. The wake is about supervision only;
  what the sentinel watches is its own business.
  """

  use GenServer
  require Logger

  alias Tightbeam.DB
  alias Tightbeam.Identity
  alias Tightbeam.Org
  alias Tightbeam.Placement
  alias Tightbeam.SentinelLaunches
  alias Tightbeam.Sentinels
  alias Tightbeam.Updates
  alias Tightbeam.Wakes

  @fast_exit_ms 60_000
  @notice_after 5
  @max_backoff_ms 60_000

  @doc false
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Bring running children in line with the durable states. `restart` names a
  sentinel to restart from the current published bytes even if it is running.
  """
  @spec reconcile(GenServer.server(), [String.t()]) :: :ok
  def reconcile(server \\ __MODULE__, restart \\ []) do
    case GenServer.whereis(server) do
      nil -> :ok
      _pid -> GenServer.call(server, {:reconcile, restart}, 30_000)
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      db: Keyword.fetch!(opts, :db),
      base_dir: Keyword.fetch!(opts, :base_dir),
      cli_bin: Keyword.fetch!(opts, :cli_bin),
      host: Keyword.get(opts, :host, Placement.local_host_name()),
      fast_exit_ms: Keyword.get(opts, :fast_exit_ms, @fast_exit_ms),
      backoff_unit_ms: Keyword.get(opts, :backoff_unit_ms, 1_000),
      children: %{},
      failures: %{}
    }

    {:ok, state, {:continue, :reconcile}}
  end

  @impl true
  def handle_continue(:reconcile, state) do
    DB.background_pass(fn ->
      # Children of a previous supervisor are not ours; their credentials end here.
      :ok =
        SentinelLaunches.close_host(
          state.db,
          state.host,
          "supervisor-restart",
          &coverage_changed_in_txn/2
        )

      Sentinels.enable_shipped(state.db, state.host)
    end)

    {:noreply, do_reconcile(state, [])}
  end

  @impl true
  def handle_call({:reconcile, restart}, _from, state) do
    state = Enum.reduce(restart, state, &stop_child(&2, &1))
    state = %{state | failures: Map.drop(state.failures, restart)}
    {:reply, :ok, do_reconcile(state, restart)}
  end

  @impl true
  def handle_info({port, {:data, data}}, state) when is_port(port) do
    case find_by_port(state, port) do
      {_qualified, child} -> IO.binwrite(child.log, data)
      nil -> :ok
    end

    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, state) when is_port(port) do
    case find_by_port(state, port) do
      {qualified, child} -> {:noreply, child_exited(state, qualified, child, status)}
      nil -> {:noreply, state}
    end
  end

  def handle_info({:restart, qualified}, state) do
    {:noreply, do_reconcile(state, [], [qualified])}
  end

  def handle_info({:EXIT, port, reason}, state) when is_port(port) and reason != :normal do
    if find_by_port(state, port) do
      Logger.warning("sentinel port exited abnormally (#{port_exit_class(reason)})")
    end

    {:noreply, state}
  end

  def handle_info({:EXIT, _from, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(Map.keys(state.children), &stop_child(state, &1))
    :ok
  end

  # Start every enabled sentinel that is not running (or is named in `restart`);
  # stop every running child whose row is no longer enabled. A sentinel waiting on
  # a backoff timer starts only when `due` names it.
  defp do_reconcile(state, restart, due \\ []) do
    DB.background_pass(fn -> reconcile_pass(state, restart, due) end, state)
  end

  defp reconcile_pass(state, restart, due) do
    states = Sentinels.states(state.db, state.host)
    enabled = for {qualified, %{state: "enabled"}} <- states, into: MapSet.new(), do: qualified

    state =
      state.children
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(enabled, &1))
      |> Enum.reduce(state, &stop_child(&2, &1))

    learned =
      if Enum.all?(enabled, &Updates.sentinel?/1),
        do: %{revision: nil, sentinels: Updates.sentinels()},
        else: Sentinels.declared(state.base_dir)

    Enum.reduce(enabled, state, fn qualified, acc ->
      waiting = Map.has_key?(acc.failures, qualified) and qualified not in due

      cond do
        Map.has_key?(acc.children, qualified) ->
          acc

        waiting and qualified not in restart ->
          acc

        true ->
          try do
            start_child(acc, qualified, learned)
          rescue
            error ->
              reason = Exception.message(error)

              Logger.error(
                "sentinel #{qualified} startup failed (#{startup_failure_class(error)})"
              )

              Sentinels.mark_stopped(acc.db, acc.host, qualified, reason)
              acc
          else
            {:command_read_failed, status, reason} ->
              Logger.error("sentinel command-byte read failed (git show exit #{status})")
              Sentinels.mark_stopped(acc.db, acc.host, qualified, reason)
              acc

            started ->
              started
          end
      end
    end)
  end

  defp startup_failure_class(%File.Error{reason: reason}) when is_atom(reason),
    do: "File.Error, #{reason}"

  defp startup_failure_class(error), do: inspect(error.__struct__)

  defp start_child(state, qualified, %{revision: revision, sentinels: sentinels}) do
    case Enum.find(sentinels, &(&1.qualified == qualified)) do
      nil ->
        reason = "the published identity does not declare #{qualified}"
        Sentinels.mark_stopped(state.db, state.host, qualified, reason)
        Logger.error("sentinel #{qualified} not started: #{reason}")
        state

      sentinel ->
        # The shipped sentinel's bytes come from the running release, not the identity.
        revision = Map.get(sentinel, :release, revision)

        case command_bytes(state.base_dir, revision, sentinel) do
          {:ok, bytes} ->
            launch_child(state, sentinel, revision, bytes)

          {:error, status, reason} ->
            {:command_read_failed, status, reason}
        end
    end
  end

  defp command_bytes(_base_dir, _revision, %{release: _version, command_path: path}),
    do: {:ok, File.read!(path)}

  defp command_bytes(base_dir, revision, %{command_path: path}),
    do: Identity.revision_file_bytes(base_dir, revision, path)

  defp launch_child(state, sentinel, revision, bytes) do
    qualified = sentinel.qualified
    sha256 = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    run_dir = Path.join([state.base_dir, "sentinels", sentinel.bundle, sentinel.name])
    File.mkdir_p!(run_dir)
    program = Path.join(run_dir, Path.basename(sentinel.command_path))

    case File.rm(program) do
      result when result in [:ok, {:error, :enoent}] -> :ok
      {:error, reason} -> Logger.warning("sentinel executable removal failed (#{reason})")
    end

    File.write!(program, bytes)
    File.chmod!(program, 0o755)
    log = File.open!(Path.join(run_dir, "sentinel.log"), [:append, :binary])
    started_at = System.system_time(:millisecond)

    {launch_id, credential} =
      SentinelLaunches.open(
        state.db,
        %{
          host: state.host,
          sentinel: qualified,
          revision: revision,
          command_sha256: sha256,
          started_at: started_at
        },
        &coverage_changed_in_txn/2
      )

    IO.binwrite(
      log,
      "[tightbeam] #{iso(started_at)} start #{qualified} revision=#{revision} " <>
        "sha256=#{sha256} launch=#{launch_id}\n"
    )

    port =
      try do
        Port.open({:spawn_executable, program}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          {:cd, run_dir},
          {:env, child_env(state, sentinel, credential)}
        ])
      rescue
        error ->
          close_launch(state, launch_id, "spawn-failed")
          reraise error, __STACKTRACE__
      end

    # A child that exits at once has already closed its port; its exit status
    # still arrives as a message, so it is handled like any other exit.
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, os_pid} -> os_pid
        nil -> nil
      end

    :ok = Sentinels.mark_started(state.db, state.host, qualified, sha256, started_at)

    child = %{port: port, os_pid: os_pid, started_at: started_at, log: log, launch_id: launch_id}
    put_in(state.children[qualified], child)
  end

  # The child's environment is the gateway's minus everything Tightbeam or the
  # release owns and minus the names it declares, plus the CLI on PATH, its own
  # attribution, exactly its own settings and, last so nothing can replace it,
  # its launch credential.
  defp child_env(state, sentinel, credential) do
    scrubbed =
      for {name, _value} <- System.get_env(),
          String.starts_with?(name, "TIGHTBEAM_") or
            Tightbeam.ProductionIdentityEnv.production_identity?(name) or
            name in sentinel.requires,
          into: %{},
          do: {name, false}

    path = Enum.join([Path.dirname(state.cli_bin), System.get_env("PATH", "")], ":")

    scrubbed
    |> Map.merge(%{
      "PATH" => path,
      "TIGHTBEAM_BASE_DIR" => state.base_dir,
      "TIGHTBEAM_AS_PROCESS" => "sentinel:" <> sentinel.qualified
    })
    |> Map.merge(Map.get(sentinel, :env, %{}))
    |> Map.merge(Map.new(Sentinels.settings(state.db, state.host, sentinel.qualified)))
    |> Map.put(SentinelLaunches.env_name(), credential)
    |> Enum.map(fn
      {name, false} -> {String.to_charlist(name), false}
      {name, value} -> {String.to_charlist(name), String.to_charlist(value)}
    end)
  end

  defp child_exited(state, qualified, child, status) do
    ended_at = System.system_time(:millisecond)
    IO.binwrite(child.log, "[tightbeam] #{iso(ended_at)} exit #{qualified} status=#{status}\n")
    close_log(child.log)
    close_launch(state, child.launch_id, "exit status=#{status}")
    state = %{state | children: Map.delete(state.children, qualified)}

    fast? = ended_at - child.started_at < state.fast_exit_ms
    failures = if fast?, do: Map.get(state.failures, qualified, 0) + 1, else: 0

    if failures == @notice_after do
      reason =
        "exited #{failures} times in a row within #{div(state.fast_exit_ms, 1000)}s " <>
          "of starting; last status #{status}"

      DB.background_pass(fn -> notify_quick_exits(state, qualified, reason) end)
    end

    delay =
      min(state.backoff_unit_ms * Integer.pow(2, min(max(failures - 1, 0), 60)), @max_backoff_ms)

    Process.send_after(self(), {:restart, qualified}, delay)
    put_in(state.failures[qualified], failures)
  end

  defp notify_quick_exits(state, qualified, reason) do
    enabled_by = Sentinels.states(state.db, state.host)[qualified][:enabled_by]
    Logger.error("sentinel #{qualified} repeatedly exited on #{state.host}: #{reason}")

    prompt =
      "Sentinel #{qualified} on #{state.host} is restarting after it #{reason}. " <>
        "Its output is in #{Path.join([state.base_dir, "sentinels", qualified, "sentinel.log"])}. " <>
        "Run `tightbeam doctor` for its state."

    case principal_session(state.db, enabled_by) do
      {:ok, session_key} ->
        {:ok, _wake} =
          DB.transaction(state.db, fn txn ->
            Wakes.schedule_in_txn(txn, %{
              session_key: session_key,
              origin: "process:tightbeam",
              prompt: prompt,
              due_at: System.system_time(:millisecond),
              sender_scheduled: true,
              obligation_ref: Wakes.sentinel_restart_notice_ref(state.host, qualified)
            })
          end)

        :ok

      {:error, %{code: code}} ->
        Logger.error("sentinel restart notice principal resolution failed (#{code})")

      :none ->
        Logger.error("sentinel restart notice skipped (unsupported_or_missing_principal)")
    end
  end

  defp principal_session(_db, "user:" <> user_id), do: {:ok, Org.personal_session_key(user_id)}

  defp principal_session(db, "agent:" <> role) do
    case Tightbeam.Origin.resolve_agent(db, role) do
      {:ok, session_key, _fallback} -> {:ok, session_key}
      {:error, _denial} = error -> error
    end
  end

  defp principal_session(_db, _principal), do: :none

  defp stop_child(state, qualified) do
    case Map.pop(state.children, qualified) do
      {nil, _children} ->
        state

      {child, children} ->
        if child.os_pid do
          case System.cmd("kill", ["-TERM", Integer.to_string(child.os_pid)],
                 stderr_to_stdout: true
               ) do
            {_output, 0} -> :ok
            {_output, status} -> Logger.warning("sentinel stop signal failed (exit #{status})")
          end
        end

        close_port(child.port)

        IO.binwrite(
          child.log,
          "[tightbeam] #{iso(System.system_time(:millisecond))} stop #{qualified}\n"
        )

        close_log(child.log)
        close_launch(state, child.launch_id, "stopped")
        %{state | children: children}
    end
  end

  # An overloaded or already stopped database defers the close; the next launch
  # of the same sentinel or the next supervisor start closes it instead.
  # The signalled child can exit, closing its port, between any check and the
  # close itself; a port that is already closed needs nothing more.
  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> true
  end

  @doc false
  # Launches this supervisor ended or replaced, told to the work-item plans
  # that read their current-state samples, in the launch transaction.
  def coverage_changed_in_txn(txn, launches),
    do: Tightbeam.WorkItemSummary.source_changed_in_txn(txn, {:sentinel_coverage, launches})

  defp close_launch(state, launch_id, reason) do
    DB.background_pass(fn ->
      SentinelLaunches.close(state.db, launch_id, reason, &coverage_changed_in_txn/2)
    end)
  catch
    :exit, _reason -> :ok
  end

  defp close_log(log) do
    case File.close(log) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("sentinel log close failed (#{reason})")
    end
  end

  defp port_exit_class(reason)
       when reason in [:badsig, :ebadf, :einval, :eio, :epipe, :killed, :shutdown],
       do: reason

  defp port_exit_class({:shutdown, _detail}), do: :shutdown
  defp port_exit_class(_reason), do: :exit

  defp find_by_port(state, port), do: Enum.find(state.children, fn {_q, c} -> c.port == port end)

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
