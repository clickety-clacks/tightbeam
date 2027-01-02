defmodule Tightbeam.Acp.Conn do
  @moduledoc """
  Owner of one ACP adapter Port: ndjson JSON-RPC over stdio (binary stream
  mode, hand-buffered line splitting — not Erlang {:line,N}, which fragments).

  The async protocol (binding invariants — do not weaken):
  - This GenServer NEVER blocks its own loop. `request/4` stores the caller's
    `from` and replies when the Port answers ({:noreply, ...} + later
    GenServer.reply). Callers (TurnTasks) may block on the call — they are
    designed to wait and are monitored.
  - Finite per-request timeout via Process.send_after; on timeout the caller gets
    {:error, :timeout} and the pending entry is KEPT (awaiting the adapter's
    eventual answer) until resolution, for quiescence accounting.
    Owned prompts get no request timer. By default their deadline is
    `:infinity` and they wait for the harness. Only an explicit integer
    deadline expires: expiry sends cancel, waits for the original response,
    then closes this exact connection if the bounded cancellation grace expires. A timeout is never proof of quiescence.
  - Requester death: each pending request monitors its caller; on :DOWN a
    session/cancel notification is sent for that request's session. The
    pending entry is retained until the adapter's terminal response arrives —
    that arrival is the QUIESCENCE signal (emitted to the subscriber as
    {:acp_orphan_resolved, session_id}). Dropping the entry early would
    discard the only proof the old prompt stopped.
  - Server→client requests (session/request_permission) are answered here:
    Legacy connections select an allow option. Antigravity requires an exact, active prompt grant.
  - Port exit fails all pending with {:error, :closed} and emits
    {:acp_exit, status} to the subscriber. Stderr goes to a file via sh
    redirection — never merged into the ndjson stream.
  - A stdout line that is not JSON cannot be routed; it is counted, logged
    without its content, and reported on later transport failures.

  A caller that passes `diagnostic: true` receives a transport failure as
  `{:error, {:diagnosed, :closed | :timeout, node}}` (see
  `Tightbeam.ErrorDiagnostic`): the method, the adapter's exit status or the
  client close, the timeout, and any undecodable output. Every other caller
  receives the bare classification it always did.
  """

  use GenServer
  require Logger
  alias Tightbeam.ErrorDiagnostic

  defstruct port: nil,
            buf: "",
            next_id: 1,
            # id => %{from, monitor, session_id, method, orphaned}
            pending: %{},
            subscriber: nil,
            connection_generation: nil,
            launch_id: nil,
            direct_launcher: false,
            callback_policy: :legacy,
            antigravity_rails: nil,
            launch_exit: nil,
            closed: false,
            # why the transport closed: {:exit, status} | :closed_by_client | :send_failed
            closed_by: nil,
            malformed_lines: 0,
            last_malformed: nil

  ## Client

  @type conn :: GenServer.server()

  @doc """
  Start the Conn. Required: `:cmd` (argv list for the adapter). Optional:
  `:env` (list of {name, value}), `:stderr_path`, `:subscriber` (pid receiving
  `{:acp_notification, ...}` / `{:acp_exit, ...}` / quiescence signals),
  `:name`, and `:callback_policy` (defaults to `:legacy`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @doc """
  JSON-RPC request; blocks the CALLER (never this GenServer) until the adapter
  answers, the per-request timeout fires, or the Port closes. opts: `:timeout`
  (ms or `:infinity`, default 60_000), `:session_id` (enables
  cancel-on-caller-death).
  """
  @spec request(conn(), String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def request(conn, method, params, opts \\ []) do
    reply = GenServer.call(conn, {:request, method, params, opts}, :infinity)

    if Keyword.get(opts, :diagnostic, false),
      do: reply,
      else: ErrorDiagnostic.classified(reply)
  end

  @doc false
  # `subagents: false` omits the subagents client capability, for a harness whose
  # adapter would otherwise end turns while their background subagents still run.
  def initialize(conn, opts \\ []) do
    {subagents?, opts} = Keyword.pop(opts, :subagents, true)
    capabilities = %{fs: %{readTextFile: false, writeTextFile: false}}

    capabilities =
      if subagents?, do: Map.put(capabilities, :subagents, %{}), else: capabilities

    request(conn, "initialize", %{protocolVersion: 1, clientCapabilities: capabilities}, opts)
  end

  @doc false
  # Measure the exact NDJSON frame, including the actual request id, JSON
  # escaping and delimiter. A transport ceiling is not a token allowance.
  # Its caller must obtain it from the configured receiver; nil means unknown,
  # not unlimited receiver capacity. No synthetic ceiling is installed here.
  def request_frame(id, method, params, max_request_bytes \\ nil, submission_harness \\ nil) do
    payload = JSON.encode!(%{jsonrpc: "2.0", id: id, method: method, params: params}) <> "\n"

    submission =
      if method == "session/prompt",
        do:
          Tightbeam.SubmissionSize.check_text(
            params[:prompt] || params["prompt"] || [],
            Tightbeam.Harness.submission_text_limit(submission_harness)
          ),
        else: :ok

    cond do
      submission != :ok ->
        submission

      is_nil(max_request_bytes) ->
        {:ok, payload}

      not is_integer(max_request_bytes) or max_request_bytes <= 0 ->
        {:error, :invalid_transport_capacity}

      byte_size(payload) > max_request_bytes ->
        {:error, {:transport_capacity_exceeded, byte_size(payload), max_request_bytes}}

      true ->
        {:ok, payload}
    end
  end

  @doc "Fire-and-forget JSON-RPC notification (no id, no reply)."
  @spec notify(conn(), String.t(), map()) :: :ok
  def notify(conn, method, params), do: GenServer.cast(conn, {:notify, method, params})

  @doc "Close the Port; all still-waiting callers get `{:error, :closed}`."
  @spec close(conn()) :: :ok
  def close(conn), do: GenServer.cast(conn, :close)

  @doc "Read one exact unresolved request from this connection without provider I/O."
  @spec probe_request(conn(), pos_integer(), String.t(), pos_integer(), pos_integer()) ::
          {:live, pos_integer()} | :absent | {:unknown, term()}
  def probe_request(conn, request_id, session_id, generation, timeout_ms)
      when is_integer(request_id) and request_id > 0 and is_binary(session_id) and
             is_integer(generation) and generation > 0 and is_integer(timeout_ms) and
             timeout_ms > 0 do
    GenServer.call(
      conn,
      {:probe_request, request_id, session_id, generation},
      timeout_ms
    )
  catch
    :exit, {:timeout, _} -> {:unknown, :timeout}
    :exit, {:noproc, _} -> {:unknown, :closed}
    :exit, reason -> {:unknown, {:connection_unavailable, reason}}
  end

  def probe_request(_conn, _request_id, _session_id, _generation, _timeout_ms),
    do: {:unknown, :uncorrelatable}

  @doc false
  def launch_exit(conn, timeout_ms) do
    GenServer.call(conn, :launch_exit, timeout_ms)
  catch
    :exit, {:noproc, _call} ->
      nil

    :exit, reason ->
      Logger.warning("ACP launch-exit receipt unavailable #{caught_reason(:exit, reason)}")
      nil
  end

  defp caught_reason(kind, {reason, {GenServer, :call, _args}}),
    do: caught_reason(kind, reason)

  defp caught_reason(_kind, reason) when reason == :shutdown, do: "(shutdown): process shut down"
  defp caught_reason(_kind, {:shutdown, _detail}), do: "(shutdown): process shut down"
  defp caught_reason(_kind, :timeout), do: "(timeout): operation did not reply"
  defp caught_reason(_kind, :calling_self), do: "(calling_self): process attempted to call itself"
  defp caught_reason(_kind, :noproc), do: "(noproc): process was unavailable"
  defp caught_reason(_kind, :killed), do: "(killed): process was killed"
  defp caught_reason(_kind, :normal), do: "(normal): process exited normally"
  defp caught_reason(kind, _reason), do: "(#{kind}): operation did not return"

  ## Server

  @impl true
  def init(opts) do
    callback_policy = Keyword.get(opts, :callback_policy, :legacy)
    true = callback_policy in [:legacy, :refuse_unhandled, :antigravity, :antigravity_managed]
    cmd = Keyword.fetch!(opts, :cmd)
    stderr = Keyword.get(opts, :stderr_path, "/dev/null")
    env = Keyword.get(opts, :env, [])

    shell_cmd = Enum.map_join(cmd, " ", &shell_escape/1) <> " 2>>" <> shell_escape(stderr)

    # R3: Erlang's `:env` OVERLAYS the emulator's full environment, so without
    # this the child would INHERIT this gateway's production identity —
    # RELEASE_*, TIGHTBEAM_BASE_DIR/PORT/NODE, ROOTDIR/BINDIR. Remove every such
    # inherited var with `{name, false}` FIRST, then let the explicit session
    # env (which carries TIGHTBEAM_HOME/MACHINE/LINEAGE) win by coming last. A
    # spawned session must resolve its OWN instance, never the ambient one — the
    # RELEASE_NODE-wins vector that let a test teardown reach production.
    scrub =
      for {name, _value} <- System.get_env(),
          Tightbeam.ProductionIdentityEnv.production_identity?(name),
          do: {String.to_charlist(name), false}

    provided = Enum.map(env, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        {:args, ["-c", "exec " <> shell_cmd]},
        {:env, scrub ++ provided}
      ])

    {:ok,
     %__MODULE__{
       port: port,
       subscriber: Keyword.get(opts, :subscriber),
       callback_policy: callback_policy,
       antigravity_rails: opts[:antigravity_rails],
       launch_id: Keyword.get(opts, :harness_process_launch_id),
       direct_launcher: Keyword.get(opts, :harness_process_direct_launcher, false),
       connection_generation: Keyword.get(opts, :connection_generation)
     }}
  end

  @impl true
  def handle_call(:launch_exit, _from, state), do: {:reply, state.launch_exit, state}

  @impl true
  def handle_call({:request, method, params, opts}, {pid, _} = from, state) do
    expired? =
      is_integer(opts[:prompt_deadline]) and
        opts[:prompt_deadline] <= System.monotonic_time(:millisecond)

    cond do
      state.closed ->
        notify_not_dispatched(opts, :closed)
        {:reply, {:error, transport_failure(state, :closed, method, nil)}, state}

      expired? ->
        notify_not_dispatched(opts, :prompt_timeout)
        {:reply, {:error, :prompt_timeout}, state}

      true ->
        id = state.next_id

        case request_frame(
               id,
               method,
               params,
               Keyword.get(opts, :max_request_bytes),
               Keyword.get(opts, :submission_harness)
             ) do
          {:error, reason} ->
            notify_not_dispatched(opts, reason)
            {:reply, {:error, {:acp_request_not_dispatched, reason}}, state}

          {:ok, payload} ->
            if send_request_payload(state.port, payload) do
              notify_dispatched(opts, id)
              timeout = Keyword.get(opts, :timeout, 60_000)

              deadline = Keyword.get(opts, :prompt_deadline)
              token = make_ref()

              timer =
                cond do
                  is_integer(deadline) ->
                    Process.send_after(
                      self(),
                      {:prompt_deadline, id, token},
                      max(deadline - System.monotonic_time(:millisecond), 0)
                    )

                  deadline == :infinity ->
                    nil

                  timeout != :infinity ->
                    Process.send_after(self(), {:req_timeout, id}, timeout)

                  true ->
                    nil
                end

              entry = %{
                from: from,
                monitor: Process.monitor(pid),
                owner_monitor: if(is_pid(opts[:owner]), do: Process.monitor(opts[:owner])),
                owner: opts[:owner],
                permission_grants: opts[:permission_grants],
                permission_workspace: opts[:permission_workspace],
                deadline: deadline,
                timer: timer,
                cancel_timer: nil,
                token: token,
                cancel_reason: nil,
                cancel_grace: Keyword.get(opts, :cancel_grace, 5_000),
                session_id: Keyword.get(opts, :session_id),
                prompt_session_id:
                  if(method == "session/prompt", do: params[:sessionId] || params["sessionId"]),
                method: method,
                timeout: timeout,
                orphaned: false,
                replied: false
              }

              {:noreply, %{state | next_id: id + 1, pending: Map.put(state.pending, id, entry)}}
            else
              notify_not_dispatched(opts, :closed)
              state = %{state | closed: true, closed_by: :send_failed}
              {:reply, {:error, transport_failure(state, :closed, method, nil)}, state}
            end
        end
    end
  end

  def handle_call(
        {:probe_request, request_id, session_id, generation},
        _from,
        %{connection_generation: generation, closed: false} = state
      ) do
    result =
      case state.pending[request_id] do
        %{method: "session/prompt", prompt_session_id: ^session_id} -> {:live, request_id}
        nil -> :absent
        _mismatch -> {:unknown, :uncorrelatable}
      end

    {:reply, result, state}
  end

  def handle_call({:probe_request, _request_id, _session_id, _generation}, _from, state),
    do: {:reply, {:unknown, :uncorrelatable}, state}

  @impl true
  def handle_cast({:notify, method, params}, state) do
    unless state.closed,
      do: send_json(state.port, %{jsonrpc: "2.0", method: method, params: params})

    {:noreply, state}
  end

  def handle_cast(:close, state) do
    state =
      if state.port && !state.closed do
        try do
          Port.close(state.port)
        rescue
          # The Port may have exited before its exit_status was handled.
          ArgumentError ->
            if Port.info(state.port),
              do: Logger.warning("ACP port close failed (ArgumentError): port remained open")

            :ok
        end

        %{state | closed_by: :closed_by_client}
      else
        state
      end

    {:noreply, fail_all(%{state | closed: true})}
  end

  @impl true
  def handle_info({port, {:data, chunk}}, %{port: port} = state) do
    {lines, buf} = split_lines(state.buf <> chunk)
    {:noreply, Enum.reduce(lines, %{state | buf: buf}, &handle_line/2)}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    receipt = %{
      launch_id: state.launch_id,
      status: status,
      direct_launcher: state.direct_launcher
    }

    state = %{state | launch_exit: receipt}
    emit(state, {:acp_exit, status})
    {:noreply, fail_all(%{state | closed: true, closed_by: {:exit, status}})}
  end

  def handle_info({:req_timeout, id}, state) do
    case state.pending[id] do
      %{replied: false} = entry ->
        GenServer.reply(
          entry.from,
          {:error, transport_failure(state, :timeout, entry.method, entry.timeout)}
        )

        # KEEP the entry (unresolved at the adapter) for quiescence accounting.
        {:noreply, put_in(state.pending[id], %{entry | replied: true})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:prompt_deadline, id, token}, state) do
    case state.pending[id] do
      %{token: ^token, deadline: deadline} when is_integer(deadline) ->
        {:noreply, expire_prompt(state, id)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:prompt_cancel_expired, id, token}, state) do
    case state.pending[id] do
      %{
        token: ^token,
        cancel_reason: :prompt_timeout,
        cancel_timer: timer,
        prompt_session_id: sid
      }
      when is_reference(timer) ->
        # The original response is the acknowledgment. Without it, release the
        # local transport, never pretend the cancel notification stopped it.
        if state.port && !state.closed do
          try do
            Port.close(state.port)
          rescue
            # The Port may have exited before its exit_status was handled.
            ArgumentError ->
              if Port.info(state.port),
                do: Logger.warning("ACP port close failed (ArgumentError): port remained open")

              :ok
          end
        end

        emit(state, {:acp_prompt_teardown, self(), id, sid, :prompt_timeout})

        {:noreply,
         fail_all(
           %{state | closed: true},
           {:error, {:prompt_interrupted, {:cancel_unacknowledged, sid}}},
           true
         )}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.pending, fn {_id, e} -> e.monitor == ref or e.owner_monitor == ref end) do
      {id, %{deadline: deadline} = entry} when not is_nil(deadline) ->
        state =
          if entry.monitor == ref do
            put_in(state.pending[id], %{entry | orphaned: true, replied: true})
          else
            state
          end

        cause = if entry.monitor == ref, do: {:prompt_worker_exit, reason}, else: :prompt_canceled
        {:noreply, cancel_prompt(state, id, cause)}

      {id, entry} ->
        if entry.session_id, do: send_cancel(state, entry.session_id)
        {:noreply, put_in(state.pending[id], %{entry | orphaned: true, replied: true})}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:antigravity_gate_result, callback_id, prompt_id, token, option_id}, state) do
    if state.closed do
      {:noreply, state}
    else
      {outcome, state} =
        with %{token: ^token} = entry <- state.pending[prompt_id],
             true <- active_permission_prompt?(entry) do
          if is_binary(option_id) do
            {%{outcome: "selected", optionId: option_id}, state}
          else
            {%{outcome: "cancelled"}, put_in(state.pending[prompt_id][:permission_refused], true)}
          end
        else
          _ -> {%{outcome: "cancelled"}, state}
        end

      reply_permission(state, callback_id, outcome)
      {:noreply, state}
    end
  end

  defp cancel_prompt(state, id, reason) do
    case state.pending[id] do
      %{cancel_reason: nil} = entry ->
        send_cancel(state, entry.prompt_session_id)

        emit(state, {:acp_prompt_cancelling, id, entry.prompt_session_id, reason})
        put_in(state.pending[id], %{entry | cancel_reason: reason})

      _ ->
        state
    end
  end

  defp expire_prompt(state, id) do
    state = cancel_prompt(state, id, :prompt_timeout)

    case state.pending[id] do
      %{cancel_timer: nil} = entry ->
        # Caller/worker death cancels only this session. Shared teardown is
        # authorized only after the original absolute prompt deadline, even
        # when an earlier cancellation is still awaiting its response.
        timer =
          Process.send_after(
            self(),
            {:prompt_cancel_expired, id, entry.token},
            entry.cancel_grace
          )

        if entry.cancel_reason != :prompt_timeout,
          do: emit(state, {:acp_prompt_cancelling, id, entry.prompt_session_id, :prompt_timeout})

        put_in(state.pending[id], %{entry | cancel_reason: :prompt_timeout, cancel_timer: timer})

      _ ->
        state
    end
  end

  defp send_cancel(state, sid) do
    unless state.closed do
      send_request_json(state.port, %{
        jsonrpc: "2.0",
        method: "session/cancel",
        params: %{sessionId: sid}
      })
    end
  end

  ## Incoming frames

  defp handle_line(line, state) do
    case safe_decode(line) do
      {:ok, msg} ->
        route(msg, state)

      {:error, reason} ->
        malformed = malformed_fact(reason, line)

        Logger.warning(
          "acp undecodable stdout line dropped: #{malformed["error"]} " <>
            "at byte #{malformed["byteOffset"] || "?"} of #{malformed["lineBytes"]}"
        )

        %{state | malformed_lines: state.malformed_lines + 1, last_malformed: malformed}
    end
  end

  defp route(
         %{"id" => id, "method" => "session/request_permission"} = msg,
         %{callback_policy: :antigravity} = state
       ) do
    {outcome, state} = antigravity_permission(msg["params"], state)
    send_json(state.port, %{jsonrpc: "2.0", id: id, result: %{outcome: outcome}})
    state
  end

  defp route(
         %{"id" => id, "method" => "session/request_permission"} = msg,
         %{callback_policy: :antigravity_managed} = state
       ) do
    managed_antigravity_permission(id, msg["params"], state)
  end

  defp route(%{"id" => id, "method" => method}, %{callback_policy: policy} = state)
       when is_binary(method) and
              policy in [:antigravity, :antigravity_managed, :refuse_unhandled] do
    reply =
      case method do
        "session/request_permission" -> %{result: %{outcome: %{outcome: "cancelled"}}}
        _ -> %{error: %{code: -32601, message: "Method not found"}}
      end

    send_json(state.port, Map.merge(%{jsonrpc: "2.0", id: id}, reply))
    state
  end

  defp route(%{"id" => id, "method" => method} = msg, state) when is_binary(method) do
    # Server→client request: answer permission requests permissively (YOLO).
    result =
      if method == "session/request_permission" do
        %{outcome: %{outcome: "selected", optionId: pick_allow(msg["params"])}}
      else
        %{}
      end

    send_json(state.port, %{jsonrpc: "2.0", id: id, result: result})
    state
  end

  defp route(%{"id" => id} = msg, state) when is_map_key(state.pending, id) do
    {entry, pending} = Map.pop(state.pending, id)
    release_request(entry)

    reason =
      entry.cancel_reason ||
        if(is_integer(entry.deadline) and entry.deadline <= System.monotonic_time(:millisecond),
          do: :prompt_timeout
        )

    reply =
      case {reason, msg} do
        {reason, _} when not is_nil(reason) -> {:error, reason}
        {nil, %{"error" => err}} -> {:error, err}
        {nil, _} -> {:ok, permission_prompt_result(entry, msg["result"])}
      end

    cond do
      entry.orphaned and not is_nil(entry.deadline) ->
        emit(state, {:acp_prompt_orphan_resolved, self(), id, entry.session_id})

      entry.orphaned ->
        emit(state, {:acp_orphan_resolved, entry.session_id})

      entry.replied ->
        emit(state, {:acp_late_reply, entry.method})

      true ->
        GenServer.reply(entry.from, reply)
    end

    %{state | pending: pending}
  end

  defp route(%{"method" => method} = msg, state) when is_binary(method) do
    emit(state, {:acp_notification, method, msg["params"]})
    state
  end

  defp route(_msg, state), do: state

  # Internal atom key: provider JSON cannot forge local permission provenance.
  defp permission_prompt_result(%{permission_refused: true}, result) when is_map(result),
    do: Map.put(result, :permission_refused, true)

  defp permission_prompt_result(_entry, result), do: result

  ## Helpers

  defp fail_all(state, reply \\ :transport_closed, owned_teardown? \\ false) do
    for {_id, entry} <- state.pending do
      release_request(entry)
      # On exceptional teardown the adapter alone settles owned prompt calls.
      # A worker reply racing that signal could otherwise start a successor
      # before the generation's workers have been released.
      unless entry.replied or (owned_teardown? and not is_nil(entry.deadline)) do
        failure =
          case reply do
            :transport_closed ->
              {:error, transport_failure(state, :closed, entry.method, nil)}

            {:error, :closed} ->
              {:error, transport_failure(state, :closed, entry.method, nil)}

            other ->
              other
          end

        GenServer.reply(entry.from, failure)
      end
    end

    %{state | pending: %{}}
  end

  defp release_request(entry) do
    Process.demonitor(entry.monitor, [:flush])
    if entry.owner_monitor, do: Process.demonitor(entry.owner_monitor, [:flush])
    if entry.timer, do: Process.cancel_timer(entry.timer)
    if entry.cancel_timer, do: Process.cancel_timer(entry.cancel_timer)
  end

  defp transport_failure(state, reason, method, timeout) do
    {exit_status, closed_by} =
      case state.closed_by do
        {:exit, status} -> {status, "adapter_exit"}
        nil -> {nil, nil}
        other -> {nil, Atom.to_string(other)}
      end

    node =
      ErrorDiagnostic.new(Atom.to_string(reason),
        operation: method,
        origin: "acp_transport",
        closed_by: if(reason == :closed, do: closed_by),
        exit_status: if(reason == :closed, do: exit_status),
        timeout_ms: timeout,
        malformed_lines: if(state.malformed_lines > 0, do: state.malformed_lines),
        last_malformed: state.last_malformed && {:node, state.last_malformed}
      )

    ErrorDiagnostic.diagnosed(reason, node)
  end

  # Only the parser's own verdict and position: the line itself may carry
  # conversation or credential text and is never retained.
  defp malformed_fact(reason, line) do
    base = %{"lineBytes" => byte_size(line)}

    case reason do
      {:invalid_byte, offset, _byte} ->
        Map.merge(base, %{"error" => "invalid_byte", "byteOffset" => offset})

      {:unexpected_end, offset} ->
        Map.merge(base, %{"error" => "unexpected_end", "byteOffset" => offset})

      {:unexpected_sequence, offset, _bytes} ->
        Map.merge(base, %{"error" => "unexpected_sequence", "byteOffset" => offset})

      _ ->
        Map.put(base, "error", "undecodable")
    end
  end

  defp emit(%{subscriber: nil}, _msg), do: :ok
  defp emit(%{subscriber: pid}, msg), do: send(pid, msg)

  defp notify_dispatched(opts, request_id) do
    case Keyword.get(opts, :notify_dispatched) do
      {pid, ref} -> send(pid, {:acp_request_dispatched, ref, request_id})
      nil -> :ok
    end
  end

  defp notify_not_dispatched(opts, reason) do
    case Keyword.get(opts, :notify_dispatched) do
      {pid, ref} -> send(pid, {:acp_request_not_dispatched, ref, reason})
      nil -> :ok
    end
  end

  # A request is dispatched only after its bytes reach the Port. The OS process
  # can exit after `closed` was read above but before this write; only that
  # observable closed-port ArgumentError becomes `false`. Encoding happens
  # outside the rescue, and a write ArgumentError while the Port is still open
  # remains a programming error rather than being mislabeled as lifecycle loss.
  defp send_request_json(port, map) do
    payload = JSON.encode!(map) <> "\n"

    send_request_payload(port, payload)
  end

  defp send_request_payload(port, payload) do
    try do
      Port.command(port, payload)
    rescue
      error in ArgumentError ->
        if Port.info(port) == nil,
          do: false,
          else: reraise(error, __STACKTRACE__)
    end
  end

  defp send_json(port, map), do: Port.command(port, JSON.encode!(map) <> "\n")

  defp split_lines(buf) do
    parts = String.split(buf, "\n")
    {lines, [rest]} = Enum.split(parts, -1)
    {Enum.reject(lines, &(&1 == "")), rest}
  end

  defp safe_decode(line) do
    JSON.decode(line)
  rescue
    error ->
      Logger.warning("ACP stdout decode raised (#{inspect(error.__struct__)}): invalid frame")
      {:error, :undecodable}
  end

  defp antigravity_permission(
         %{"sessionId" => sid, "toolCall" => call, "options" => options},
         state
       )
       when is_binary(sid) and byte_size(sid) > 0 do
    with [{id, entry}] <- active_permission_entries(state, sid),
         true <- active_permission_prompt?(entry),
         {:ok, grant, option_id} <-
           Tightbeam.Harness.Antigravity.Permission.match(
             call,
             options,
             entry.permission_grants,
             entry.permission_workspace
           ) do
      state = update_in(state.pending[id].permission_grants, &List.delete(&1, grant))
      {%{outcome: "selected", optionId: option_id}, state}
    else
      _ -> {%{outcome: "cancelled"}, remember_permission_refusal(state, sid)}
    end
  end

  defp antigravity_permission(_params, state), do: {%{outcome: "cancelled"}, state}

  defp managed_antigravity_permission(
         callback_id,
         %{"sessionId" => sid, "toolCall" => call, "options" => options} = params,
         %{antigravity_rails: %{home: home, cli_bin: cli_bin} = rails} = state
       )
       when is_binary(sid) and is_map(call) and is_list(options) do
    with [{prompt_id, entry}] <- active_permission_entries(state, sid),
         true <- active_permission_prompt?(entry),
         cwd when is_binary(cwd) <- entry.permission_workspace,
         true <- Enum.all?(options, &is_map/1),
         option_id when is_binary(option_id) <- pick_allow(params) do
      conn = self()
      token = entry.token

      spawn(fn ->
        option_id =
          try do
            rail_env_opts = [
              path: Map.get(rails, :path),
              base_dir: Map.get(rails, :base_dir),
              gh_config_dir: Map.get(rails, :gh_config_dir)
            ]

            if Tightbeam.Harness.Antigravity.Rails.allow?(
                 call,
                 cwd,
                 home,
                 cli_bin,
                 rails[:destination],
                 rail_env_opts
               ),
               do: option_id
          rescue
            error ->
              Logger.warning(
                "ACP permission evaluation failed (#{inspect(error.__struct__)}): rails raised"
              )

              nil
          catch
            kind, reason ->
              Logger.warning("ACP permission evaluation failed #{caught_reason(kind, reason)}")
              nil
          end

        send(conn, {:antigravity_gate_result, callback_id, prompt_id, token, option_id})
      end)

      state
    else
      _ ->
        reply_permission(state, callback_id, %{outcome: "cancelled"})
        remember_permission_refusal(state, sid)
    end
  end

  defp managed_antigravity_permission(callback_id, _params, state) do
    reply_permission(state, callback_id, %{outcome: "cancelled"})
    state
  end

  defp remember_permission_refusal(state, sid) do
    with [{id, entry}] <- active_permission_entries(state, sid),
         true <- active_permission_prompt?(entry) do
      put_in(state.pending[id][:permission_refused], true)
    else
      _ -> state
    end
  end

  defp reply_permission(state, callback_id, outcome) do
    send_request_json(state.port, %{jsonrpc: "2.0", id: callback_id, result: %{outcome: outcome}})
  end

  defp active_permission_entries(state, sid) do
    Enum.filter(state.pending, fn {_id, entry} ->
      entry.method == "session/prompt" and entry.prompt_session_id == sid
    end)
  end

  defp active_permission_prompt?(entry) do
    not entry.orphaned and not entry.replied and is_nil(entry.cancel_reason) and
      is_pid(entry.owner) and Process.alive?(entry.owner) and
      (entry.deadline == :infinity or
         (is_integer(entry.deadline) and entry.deadline > System.monotonic_time(:millisecond)))
  end

  defp pick_allow(params) do
    options = (params || %{})["options"] || []

    allow =
      Enum.find(options, fn o -> o["kind"] in ["allow_always", "allow_once"] end) ||
        Enum.find(options, fn o -> is_binary(o["optionId"]) and o["optionId"] =~ ~r/allow/i end) ||
        List.first(options)

    allow && allow["optionId"]
  end

  defp shell_escape(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"
end
