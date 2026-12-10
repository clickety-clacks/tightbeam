defmodule Tightbeam.LaneManager do
  @moduledoc """
  Maintains lanes from admission, lane state reports and process monitors.
  A slow consistency check repairs work whose signal was lost.

  Sessions released together from a harness park (a quota or outage on their
  model account ending) are resumed gradually rather than all at once: each
  `{:resume_lane, session}` joins one FIFO, and every `resume_step_ms` the
  manager starts the next `adapter_load_soft_cap` of them, the same per-step
  bound the adapter coordinator already applies to session starts. Every queued
  session is started in order; none is dropped.
  """

  use GenServer
  require Logger
  alias Tightbeam.{DB, HarnessHealth, HarnessProcess, Ledger, SessionLane, StartupPhase}

  defstruct [
    :db,
    :name,
    :lane_sup,
    :task_sup,
    :runner,
    :interval,
    :terminal_publisher,
    :on_terminal,
    :before_turn,
    wake_scheduler: Tightbeam.WakeScheduler,
    park_recovery: nil,
    resume_step_ms: 1_000,
    resume_batch: 3,
    resume_queue: :queue.new(),
    resume_timer: nil,
    lanes: %{},
    reaping: %{},
    repair_retries: %{},
    provider_accounts_enabled: false
  ]

  # Delay before retrying a terminal publication pass the database refused.
  @republish_retry_ms 1_000

  @doc """
  Start the reconciler. Required opts: `:lane_sup` (the lane
  DynamicSupervisor), `:task_sup`, `:runner` (passed through to lanes).
  Optional: `:db`, `:interval` (scan period, ms), `:name`, `:wake_scheduler`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Publish terminals that no lane will publish (a retirement drain, unclaimable
  turns) once the caller's transaction commits. The manager publishes them
  through its usual path; a crash before that leaves them for the startup pass.
  """
  @spec publish_terminals_in_txn(DB.Txn.t(), [integer()], GenServer.server()) :: :ok
  def publish_terminals_in_txn(txn, seqs, server \\ __MODULE__)
  def publish_terminals_in_txn(_txn, [], _server), do: :ok

  def publish_terminals_in_txn(%DB.Txn{outbox: token, outbox_owner: owner} = txn, seqs, server)
      when is_reference(token) and owner == self() and is_list(seqs),
      do: DB.Txn.handoff(txn, server, {:publish_terminals, seqs})

  # Migration and other ownerless transactions have no post-commit outbox; the
  # startup pass publishes what they leave.
  def publish_terminals_in_txn(%DB.Txn{}, _seqs, _server), do: :ok

  @doc """
  Message for `DB.Txn.handoff/3` (or a cast) that resumes a session released
  from a park. The lane starts at the paced resume rate, never in a burst.
  """
  @spec resume_message(String.t()) :: {:resume_lane, String.t()}
  def resume_message(session_key) when is_binary(session_key), do: {:resume_lane, session_key}

  @doc """
  Message for `DB.Txn.handoff/3` that resumes, at the paced rate, every session
  with queued work on a shared route whose park was lifted (`adapterKey`
  `<harness>:shared@<host>`). The manager reads those sessions after commit.
  """
  @spec resume_route_message(String.t()) :: {:resume_route, String.t()}
  def resume_route_message(adapter_key) when is_binary(adapter_key),
    do: {:resume_route, adapter_key}

  @doc "Force a reconcile pass now (also used by tests)."
  @spec reconcile(GenServer.server()) :: :ok
  def reconcile(server \\ __MODULE__), do: GenServer.call(server, :reconcile)

  @doc "Ensure a lane exists for a session (idempotent) and nudge it."
  @spec ensure_lane(GenServer.server(), String.t()) ::
          :ok | {:error, :lane_supervisor_unavailable}
  def ensure_lane(server \\ __MODULE__, session_key),
    do: GenServer.call(server, {:ensure_lane, session_key})

  @doc false
  def nudge_if_starting(server, session_key) do
    with pid when is_pid(pid) <- GenServer.whereis(server),
         registry when is_pid(registry) <- Process.whereis(Tightbeam.LaneRegistry),
         [{^pid, nil}] <- Registry.lookup(Tightbeam.LaneRegistry, {__MODULE__, :starting, pid}) do
      GenServer.cast(pid, {:ensure_lane, session_key})
      true
    else
      _ -> false
    end
  end

  @doc """
  Ensure a lane exists (idempotent) WITHOUT ringing its doorbell.

  For callers that need a session to have a boundary owner rather than need its
  work started — `identity apply` is the one. Nudging would make an idle lane
  claim a queued turn, so a caller that must not wait on queued work would have
  manufactured the very running turn it then defers to (tenet T-CONCURRENCY).
  A lane created here still self-nudges once from `init/1`; what this avoids is
  the caller ADDING a doorbell to a lane that already exists.
  """
  @spec ensure_lane_quiet(GenServer.server(), String.t()) ::
          :ok | {:error, :lane_supervisor_unavailable}
  def ensure_lane_quiet(server \\ __MODULE__, session_key),
    do: GenServer.call(server, {:ensure_lane_quiet, session_key})

  @doc "Ensure an idle settlement lane, reserving a newly created lane before its first drain."
  @spec ensure_settlement_lane(GenServer.server(), String.t()) ::
          {:ok, pid(), reference() | nil} | {:error, :reservation_lost}
  def ensure_settlement_lane(server \\ __MODULE__, session_key),
    do: GenServer.call(server, {:ensure_settlement_lane, session_key}, :infinity)

  @impl true
  def init(opts), do: StartupPhase.run(:reconcile_lanes, fn -> start_lanes(opts) end)

  defp start_lanes(opts) do
    starting_key = {__MODULE__, :starting, self()}

    if Process.whereis(Tightbeam.LaneRegistry) do
      {:ok, _} = Registry.register(Tightbeam.LaneRegistry, starting_key, nil)
    end

    Tightbeam.DB.owed_work()

    state = %__MODULE__{
      name: Keyword.get(opts, :name, __MODULE__),
      db: Keyword.get(opts, :db, Tightbeam.DB),
      lane_sup: Keyword.fetch!(opts, :lane_sup),
      task_sup: Keyword.fetch!(opts, :task_sup),
      runner: Keyword.fetch!(opts, :runner),
      terminal_publisher: Keyword.get(opts, :terminal_publisher, fn _ -> :ok end),
      on_terminal: Keyword.get(opts, :on_terminal, fn _, _ -> :ok end),
      before_turn: Keyword.get(opts, :before_turn, fn _ -> :ok end),
      wake_scheduler: Keyword.get(opts, :wake_scheduler, Tightbeam.WakeScheduler),
      provider_accounts_enabled: Keyword.get(opts, :provider_accounts_enabled, false),
      interval: Keyword.get(opts, :interval, 180_000),
      resume_step_ms: Keyword.get(opts, :resume_step_ms, 1_000),
      resume_batch: Application.get_env(:tightbeam, :adapter_load_soft_cap, 3)
    }

    # Boot owns whole-gateway recovery. The runtime supervisor can replace
    # this manager while its lanes and their turn tasks are still running.
    lanes =
      for {key, pid} <-
            Registry.select(Tightbeam.LaneRegistry, [
              {{:"$1", :"$2", :_}, [{:is_binary, :"$1"}], [{{:"$1", :"$2"}}]}
            ]),
          into: %{} do
        {pid, {Process.monitor(pid), key, nil}}
      end

    HarnessHealth.resume_other_routes(state.db)
    :ok = Tightbeam.HarnessRecoveryNotice.retry_all(state.db)
    schedule(state.interval)
    state = do_reconcile(%{state | lanes: lanes}, :startup)

    if Process.whereis(Tightbeam.LaneRegistry) do
      Registry.unregister(Tightbeam.LaneRegistry, starting_key)
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:reconcile, _from, state), do: {:reply, :ok, do_reconcile(state)}

  def handle_call({:ensure_lane, session_key}, _from, state) do
    case ensure(state, session_key) do
      {:error, :lane_supervisor_unavailable} = error ->
        {:reply, error, state}

      _ ->
        SessionLane.nudge(session_key)
        {:reply, :ok, state}
    end
  end

  def handle_call({:ensure_lane_quiet, session_key}, _from, state) do
    reply =
      case ensure(state, session_key) do
        {:error, :lane_supervisor_unavailable} = error -> error
        _ -> :ok
      end

    {:reply, reply, state}
  end

  def handle_call({:ensure_settlement_lane, session_key}, {owner, _tag}, state) do
    reply =
      case Registry.lookup(Tightbeam.LaneRegistry, session_key) do
        [{pid, _}] ->
          {:ok, pid, nil}

        [] ->
          token = make_ref()

          case start_lane(state, session_key,
                 settlement_reservation: token,
                 settlement_owner: owner
               ) do
            {:ok, pid} ->
              {:ok, pid, token}

            {:error, _reason} ->
              {:error, :reservation_lost}
          end
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:lane_state, pid, session_key, seq}, state) do
    {ref, _, _} =
      Map.get_lazy(state.lanes, pid, fn -> {Process.monitor(pid), session_key, seq} end)

    {:noreply, %{state | lanes: Map.put(state.lanes, pid, {ref, session_key, seq})}}
  end

  def handle_cast({:publish_terminals, seqs}, state) do
    seqs = MapSet.new(seqs)
    republish_terminals(state, &MapSet.member?(seqs, &1.seq))
    {:noreply, state}
  end

  def handle_cast({:ensure_lane, session_key}, state) do
    ensure(state, session_key)
    SessionLane.nudge(session_key)
    {:noreply, state}
  end

  def handle_cast({:resume_lane, session_key}, state) do
    {:noreply, enqueue_resumes(state, [session_key])}
  end

  def handle_cast({:resume_route, adapter_key}, state) do
    case HarnessProcess.queued_route_sessions(state.db, adapter_key) do
      {:ok, sessions} ->
        {:noreply, enqueue_resumes(state, sessions)}

      {:error, reason} ->
        # The next consistency pass resumes the route's sessions instead.
        log_failure("could not read a lifted park's queued sessions", "error", reason)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:resume_step, state) do
    {batch, rest} = take_resumes(state.resume_queue, state.resume_batch, [])

    for session_key <- batch do
      ensure(state, session_key)
      SessionLane.nudge(session_key)
    end

    timer =
      if :queue.is_empty(rest),
        do: nil,
        else: Process.send_after(self(), :resume_step, state.resume_step_ms)

    {:noreply, %{state | resume_queue: rest, resume_timer: timer}}
  end

  def handle_info(:tick, state) do
    schedule(state.interval)
    {:noreply, do_reconcile(state, :scheduled)}
  end

  def handle_info({:republish_terminals, select}, state) do
    republish_terminals(state, select)
    {:noreply, state}
  end

  def handle_info({ref, {:ok, released}}, %{park_recovery: ref} = state) do
    Process.demonitor(ref, [:flush])

    # The sweep owns these post-commit doorbells, including those for timed
    # quota releases. Preserve the ordinary sweep's wider notification when
    # it also removes a non-quota fence, without nudging a session twice.
    timed = for {:timed, sessions} <- released, session_key <- sessions, do: session_key

    ordinary =
      if Enum.any?(released, &is_binary/1), do: Ledger.pending_sessions(state.db), else: []

    state = enqueue_resumes(state, timed ++ ordinary)
    {:noreply, %{state | park_recovery: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{park_recovery: ref} = state) do
    log_failure("failed park recovery task exited", "exit", reason)
    {:noreply, %{state | park_recovery: nil}}
  end

  def handle_info({ref, result}, state) when is_map_key(state.reaping, ref) do
    Process.demonitor(ref, [:flush])
    {key, mode} = Map.fetch!(state.reaping, ref)
    state = %{state | reaping: Map.delete(state.reaping, ref)}

    case result do
      {:error, reason} ->
        log_failure("lane repair task failed", "error", reason)
        {:noreply, retry_repair_later(state, key, mode)}

      # The lane could not be reached; the session's work is still owed.
      :no_lane ->
        if owed_work?(state, key),
          do: {:noreply, retry_repair_later(state, key, mode)},
          else: {:noreply, clear_repair_retry(state, key)}

      outcome ->
        if match?({:ok, [_ | _]}, outcome), do: republish_terminals(state)
        {:noreply, settle_repair_retry(state, key, mode)}
    end
  end

  # A failed repair is retried for its session with backoff, with the intent it
  # was started with. Only the current retry's timer acts.
  def handle_info({:retry_repair, key, token}, state) do
    case Map.get(Map.get(state, :repair_retries, %{}), key) do
      %{token: ^token, mode: mode} = retry ->
        retries = Map.put(state.repair_retries, key, %{retry | token: nil})
        {:noreply, repair_lane(%{state | repair_retries: retries}, key, mode)}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case Map.pop(state.lanes, pid) do
      {{^ref, key, _seq}, lanes} ->
        state = %{state | lanes: lanes}
        # A lane that died may have committed a terminal it never published.
        if abnormal_exit?(reason),
          do: republish_terminals(state, &(&1.session_key == key))

        {:noreply, repair_lane(state, key)}

      _ ->
        case Map.pop(state.reaping, ref) do
          {nil, _reaping} ->
            {:noreply, state}

          {{key, mode}, reaping} when reason != :normal ->
            log_failure("lane repair task exited", "exit", reason)
            {:noreply, retry_repair_later(%{state | reaping: reaping}, key, mode)}

          {_key, reaping} ->
            {:noreply, %{state | reaping: reaping}}
        end
    end
  end

  defp do_reconcile(state, mode \\ :manual) do
    DB.background_pass(fn -> reconcile_pass(state, mode) end, state)
  end

  defp reconcile_pass(state, mode) do
    detect = mode == :scheduled
    state = recover_failed_parks(state)
    # Every path that ends a turn publishes it or hands it here at commit, so
    # only startup and an explicit reconcile sweep for unpublished terminals.
    unless detect, do: republish_terminals(state)

    # A session waiting its turn in the resume queue is started by the queue;
    # repairing it here would start the paced backlog in one burst.
    Enum.reduce(
      Enum.uniq(
        Ledger.pending_sessions(state.db) ++ Tightbeam.RuntimeChanges.pending_sessions(state.db)
      )
      |> Enum.reject(&:queue.member(&1, state.resume_queue)),
      state,
      fn session_key, acc ->
        active? =
          Enum.any?(acc.lanes, fn {_pid, {_ref, key, seq}} ->
            key == session_key and not is_nil(seq) and running_turn?(state.db, seq)
          end)

        if detect and active? do
          acc
        else
          repair_lane(acc, session_key, mode)
        end
      end
    )
  end

  defp running_turn?(db, seq) do
    case DB.query(db, "SELECT status FROM turns WHERE seq=?1", [seq]) do
      {:ok, [["running"]]} ->
        true

      {:error, reason} ->
        log_failure("could not read the running turn status", "error", reason)
        false

      _ ->
        false
    end
  end

  defp recover_failed_parks(%{park_recovery: nil} = state) do
    task =
      Task.Supervisor.async_nolink(state.task_sup, fn ->
        DB.background_pass(fn -> HarnessProcess.reconcile_failed_parks(state.db) end, {:ok, []})
      end)

    %{state | park_recovery: task.ref}
  end

  defp recover_failed_parks(state), do: state

  defp abnormal_exit?(reason),
    do: reason not in [:normal, :shutdown] and not match?({:shutdown, _}, reason)

  defp republish_terminals(state, select \\ fn _row -> true end) do
    pass =
      DB.background_pass(
        fn -> publish_unpublished(state, select) end,
        :deferred
      )

    # No scheduled pass sweeps behind this one, so a refused pass is owed:
    # retry the same selection until the database answers.
    if pass == :deferred,
      do: Process.send_after(self(), {:republish_terminals, select}, @republish_retry_ms)

    :ok
  end

  defp publish_unpublished(state, select) do
    # Re-publish terminals whose publication may have been lost to a crash —
    # to the WIRE, not just the ledger: without frames, a client whose turn
    # died with the gateway keeps a stuck typing indicator forever.
    for %{seq: seq} = row <- Ledger.unpublished_terminals(state.db),
        select.(row),
        not lane_publishing?(seq),
        unpublished?(state.db, seq) do
      # Same notification as the lane's own publish, before the mark, so a
      # crash before publishedAt is set repeats all of it.
      state.terminal_publisher.(row)
      Tightbeam.Wakes.recipient_ready(state.wake_scheduler, row.session_key)
      state.on_terminal.(row.session_key, seq)
      Ledger.mark_published(state.db, seq)
    end
  end

  # A live lane registers a terminal it is committing and publishing before the
  # commit and releases it after the mark, so a row read here as unpublished is
  # either that lane's, or re-read as published once the lane has finished.
  defp lane_publishing?(seq) do
    Process.whereis(Tightbeam.LaneRegistry) != nil and
      Enum.any?(
        Registry.lookup(Tightbeam.LaneRegistry, {:publishing, seq}),
        fn {pid, _} -> Process.alive?(pid) end
      )
  end

  defp unpublished?(db, seq) do
    case DB.query(db, "SELECT publishedAt FROM turns WHERE seq=?1", [seq]) do
      {:ok, rows} ->
        rows == [[nil]]

      # Not an answer. Raise the refusal: an overload defers the pass and the
      # row stays owed to the next one.
      {:error, error} ->
        raise error
    end
  end

  defp repair_lane(state, session_key, mode \\ :manual) do
    # A pending startup obligation is met by whichever repair runs next: the
    # repair that recovers an interrupted turn must carry the startup intent.
    mode =
      case Map.get(state.repair_retries, session_key) do
        %{mode: :startup} -> :startup
        _ -> mode
      end

    cond do
      Enum.any?(state.reaping, fn {_ref, {key, _mode}} -> key == session_key end) ->
        state

      # A refused start is retried for this session with this intent.
      match?({:error, _}, ensure(state, session_key)) ->
        retry_repair_later(state, session_key, mode)

      true ->
        task =
          Task.Supervisor.async_nolink(state.task_sup, fn ->
            SessionLane.repair(session_key, mode == :scheduled,
              retry_interrupted: mode == :startup,
              report_refusal: true
            )
          end)

        %{state | reaping: Map.put(state.reaping, task.ref, {session_key, mode})}
    end
  end

  # One pending retry per session. A failure while a retry timer is pending
  # keeps that timer, raising the intent to a startup repair if this one was.
  defp retry_repair_later(state, key, mode) do
    retries = Map.get(state, :repair_retries, %{})

    case Map.get(retries, key) do
      %{token: token} = retry when is_reference(token) ->
        mode = if mode == :startup, do: :startup, else: retry.mode
        Map.put(state, :repair_retries, Map.put(retries, key, %{retry | mode: mode}))

      retry ->
        attempt = if retry, do: retry.attempt, else: 0
        mode = if retry && retry.mode == :startup, do: :startup, else: mode
        token = make_ref()
        delay = min(1_000 * Integer.pow(2, attempt), 30_000)
        Process.send_after(self(), {:retry_repair, key, token}, delay)
        entry = %{token: token, attempt: attempt + 1, mode: mode}
        Map.put(state, :repair_retries, Map.put(retries, key, entry))
    end
  end

  # Queued or running turns, or accepted runtime changes, still need the lane.
  defp owed_work?(state, key) do
    case DB.query(
           state.db,
           "SELECT 1 FROM turns WHERE sessionKey=?1 AND status IN ('queued','running') LIMIT 1",
           [key]
         ) do
      {:ok, []} -> Tightbeam.RuntimeChanges.pending(state.db, key) != []
      {:ok, _rows} -> true
      {:error, reason} -> owed_unknown(reason)
    end
  rescue
    error -> owed_unknown(error)
  end

  # Unreadable owed work is treated as owed, and the cause is kept.
  defp owed_unknown(reason) do
    log_failure("could not read a session's owed work", "error", reason)
    true
  end

  defp clear_repair_retry(state, key),
    do: Map.update(state, :repair_retries, %{}, &Map.delete(&1, key))

  # A successful repair settles the pending retry unless that retry carries a
  # startup obligation this repair did not meet; that retry still runs.
  defp settle_repair_retry(state, key, mode) do
    case Map.get(Map.get(state, :repair_retries, %{}), key) do
      %{mode: :startup} when mode != :startup -> state
      _ -> clear_repair_retry(state, key)
    end
  end

  defp enqueue_resumes(state, session_keys) do
    queue =
      Enum.reduce(session_keys, state.resume_queue, fn session_key, queue ->
        if :queue.member(session_key, queue), do: queue, else: :queue.in(session_key, queue)
      end)

    timer =
      if is_nil(state.resume_timer) and not :queue.is_empty(queue) do
        send(self(), :resume_step)
        :scheduled
      else
        state.resume_timer
      end

    %{state | resume_queue: queue, resume_timer: timer}
  end

  defp take_resumes(queue, 0, batch), do: {Enum.reverse(batch), queue}

  defp take_resumes(queue, n, batch) do
    case :queue.out(queue) do
      {{:value, session_key}, rest} -> take_resumes(rest, n - 1, [session_key | batch])
      {:empty, queue} -> {Enum.reverse(batch), queue}
    end
  end

  defp ensure(state, session_key) do
    result =
      case Registry.lookup(Tightbeam.LaneRegistry, session_key) do
        [{pid, _}] -> if Process.alive?(pid), do: :ok, else: start_lane(state, session_key)
        [] -> start_lane(state, session_key)
      end

    case result do
      {:error, {:already_started, _pid}} -> :ok
      {:error, _reason} = error -> error
      _started -> :ok
    end
  end

  defp start_lane(state, session_key, extra \\ []) do
    case DynamicSupervisor.start_child(
           state.lane_sup,
           {SessionLane, lane_opts(state, session_key, extra)}
         ) do
      {:error, {:already_started, _pid}} = result ->
        result

      {:error, reason} = result ->
        log_failure("could not start session lane", "error", reason)
        result

      result ->
        result
    end
  catch
    # The root supervisor owns recovery of this shared dependency. A lane
    # monitor may arrive during its restart; do not crash the manager too.
    :exit, {:noproc, {GenServer, :call, _}} ->
      Logger.error("cannot ensure session lane: lane supervisor unavailable")
      {:error, :lane_supervisor_unavailable}
  end

  defp lane_opts(state, session_key, extra \\ []) do
    [
      session_key: session_key,
      lane_manager: state.name,
      db: state.db,
      task_sup: state.task_sup,
      runner: state.runner,
      terminal_publisher: state.terminal_publisher,
      on_terminal: state.on_terminal,
      wake_scheduler: state.wake_scheduler,
      provider_accounts_enabled: state.provider_accounts_enabled,
      before_turn: state.before_turn
    ] ++ extra
  end

  defp log_failure(operation, kind, reason) do
    Logger.error("#{operation}: #{kind} #{failure_detail(reason)}")
  end

  defp failure_detail({reason, {GenServer, :call, _arguments}}), do: failure_detail(reason)

  defp failure_detail({reason, [{module, function, _, _} | _]})
       when is_atom(module) and is_atom(function),
       do: failure_detail(reason)

  defp failure_detail(%MatchError{term: {:error, reason}}),
    do: "MatchError: #{failure_detail(reason)}"

  defp failure_detail(%CaseClauseError{term: {:error, reason}}),
    do: "CaseClauseError: #{failure_detail(reason)}"

  defp failure_detail({:shutdown, reason}), do: "shutdown: #{failure_detail(reason)}"

  defp failure_detail({:failed_to_start_child, _child, reason}),
    do: "failed_to_start_child: #{failure_detail(reason)}"

  defp failure_detail(%DB.Error{message: message}) when is_binary(message),
    do: "Tightbeam.DB.Error: #{failure_detail(message)}"

  defp failure_detail(%type{}) when type in [DB.Timeout, DB.Overloaded, DB.DeadlineExceeded],
    do: "#{inspect(type)}: #{Exception.message(struct(type))}"

  defp failure_detail(%{__exception__: true, __struct__: type}),
    do: "#{inspect(type)} (no explicit diagnostic message)"

  defp failure_detail(%{code: code}) when is_atom(code),
    do: "#{code} (diagnostic text omitted)"

  defp failure_detail({kind, _context}) when is_atom(kind), do: Atom.to_string(kind)
  defp failure_detail(reason) when is_atom(reason), do: Atom.to_string(reason)

  # SQLite's fixed errors and identifier-only diagnostics carry no row data.
  defp failure_detail(reason)
       when reason in [
              "database is locked",
              "database table is locked",
              "database disk image is malformed",
              "disk I/O error"
            ],
       do: reason

  defp failure_detail(reason) when is_binary(reason) and byte_size(reason) <= 256 do
    if Regex.match?(~r/\Ano such (table|column): [a-zA-Z_][a-zA-Z_0-9.]*\z/, reason),
      do: reason,
      else: "unclassified failure (no safe diagnostic message)"
  end

  defp failure_detail(_reason), do: "unclassified failure (no safe diagnostic message)"

  defp schedule(interval), do: Process.send_after(self(), :tick, interval)
end
