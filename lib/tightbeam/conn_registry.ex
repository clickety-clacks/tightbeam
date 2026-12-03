defmodule Tightbeam.ConnRegistry do
  @moduledoc """
  Owns the set of live authed connections and all fan-out. A Bandit WebSock
  handler is one process per socket, but broadcast scoping and device
  takeover are shared state, so they live here.

  Two load-bearing mechanisms:

  1. Generation-tagged takeover. Each device slot holds a monotonically
     increasing generation. A new auth for a device atomically installs a new
     (gen+1) registration BEFORE the old socket is told to close; the old
     connection's unregister compares generations and cannot delete its
     replacement. So a slow-closing old socket can never evict the new one.

  2. Delivery as a HINT, never truth. The store is truth; a client that missed
     a push reads forward from its cursor — which is all replay is. So nothing
     on this path blocks, holds, filters, or deletes: `publish_message`
     delivers to every subscribed owner connection, unconditionally.

  Two filters used to live on the message path and were deleted, in order of
  death:

  - A delivered-seq watermark advanced by LIVE delivery. Two unordered writers
    to one session could publish 21 before 20, and 20 was then dropped as a
    "duplicate" it never was — permanently, since replay serves rows after the
    client's own cursor, which had already passed it. A reply the store held
    perfectly was gone from that client's view for good.
  - Its narrowed successor (`replayed_through`, advanced only by replay).
    Redundant: the overlap it guarded — a live push racing the replay window —
    is already closed by the SOCKET's own drain filter, which compares only
    against rows that same socket sent in that same handshake and therefore
    cannot lose anything; and a late push after the drain is an ordinary
    duplicate, which every working client already reconciles by id/seq as a
    condition of surviving reconnect.

  Publication order is still not guaranteed by anything, and this module
  cannot provide it. It no longer converts that into deletion; the seq riding
  on every message is what lets the client settle order and identity.
  """

  use GenServer

  require Logger

  @type server :: GenServer.server()

  @typedoc "Delivery function injected by the caller — `(pid, payload)`; tests capture, prod sends to the socket."
  @type deliver :: (pid(), term() -> any())

  defstruct conns: %{}, devices: %{}, rate_windows: %{}

  # conns:   ref => %{pid, user_id, device_id, is_admin, subscriptions, gen}
  # devices: device_id => %{ref, gen}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, :ok, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Register/authenticate a connection for a device. Returns
  {:ok, ref, replaced} where `replaced` is the ref of the taken-over socket
  (or nil). The caller sends session_replaced+close to `replaced` — AFTER this
  returns, so the new registration already owns the slot.
  """
  @spec register(server(), %{
          pid: pid(),
          user_id: String.t(),
          device_id: String.t(),
          is_admin: boolean(),
          subscriptions: MapSet.t(String.t())
        }) ::
          {:ok, reference(), reference() | nil}
  def register(
        server \\ __MODULE__,
        %{pid: _, user_id: _, device_id: _, is_admin: _, subscriptions: %MapSet{}} = conn
      ) do
    GenServer.call(server, {:register, conn})
  end

  @doc "Unregister a connection (idempotent; generation-guarded for device slot)."
  @spec unregister(server(), reference()) :: :ok
  def unregister(server \\ __MODULE__, ref), do: GenServer.cast(server, {:unregister, ref})

  @doc """
  Publish a per-session message (with its store seq) to the OWNER's
  connections only — admin grants powers, never a merged feed; not one byte
  of another user's content reaches an admin device (TS parity:
  server.ts broadcastMessage). Delivers unconditionally — no filter, no
  watermark (see the moduledoc). `deliver` is `(pid, payload) -> any` —
  injected so tests capture without a real socket.

  CALLERS NEED NOT PUBLISH IN SEQ ORDER, and nothing guarantees they do. Out of
  order is delivered out of order, carrying the seq that lets a client settle it.
  """
  @spec publish_message(server(), String.t(), String.t(), integer(), term(), deliver()) :: :ok
  def publish_message(server \\ __MODULE__, session_key, owner_user_id, seq, payload, deliver) do
    GenServer.call(server, {:publish_message, session_key, owner_user_id, seq, payload, deliver})
  end

  @doc "Publish a non-message event (turn state, typing, stream) to the owner only — no seq filter."
  @spec broadcast(server(), String.t(), term(), deliver()) :: :ok
  def broadcast(server \\ __MODULE__, owner_user_id, payload, deliver) do
    GenServer.call(server, {:broadcast, owner_user_id, payload, deliver})
  end

  @doc "Publish an assignment-grain doorbell to the holder owner's work-state subscribers."
  @spec publish_work_state(server(), String.t(), term(), deliver()) :: :ok
  def publish_work_state(server \\ __MODULE__, owner_user_id, payload, deliver) do
    GenServer.call(server, {:publish_work_state, owner_user_id, payload, deliver})
  end

  @doc "Publish a work-item-grain doorbell to its owners' work-state subscribers."
  @spec publish_work_item(server(), MapSet.t(String.t()), term(), deliver()) :: :ok
  def publish_work_item(server \\ __MODULE__, owner_user_ids, payload, deliver) do
    GenServer.call(server, {:publish_work_item, owner_user_ids, payload, deliver})
  end

  @doc "Apply a global per-device sliding-window rate limit."
  @spec within_rate_limit(server(), String.t(), atom(), pos_integer(), pos_integer()) :: boolean()
  def within_rate_limit(server \\ __MODULE__, device_id, kind, limit, window_ms) do
    GenServer.call(server, {:within_rate_limit, device_id, kind, limit, window_ms})
  end

  ## Server

  @impl true
  def init(:ok) do
    Process.send_after(self(), :expire_rate_windows, 60_000)
    {:ok, %__MODULE__{}}
  end

  @impl true
  def handle_call({:register, conn}, _from, state) do
    ref = make_ref()
    device_id = conn.device_id
    prior = state.devices[device_id]
    gen = (prior && prior.gen + 1) || 1

    entry = %{
      pid: conn.pid,
      monitor: if(is_pid(conn.pid), do: Process.monitor(conn.pid)),
      user_id: conn.user_id,
      device_id: device_id,
      is_admin: conn.is_admin,
      subscriptions: conn.subscriptions,
      gen: gen
    }

    replaced = prior && prior.ref

    # The old pid must be captured before its entry is removed. Installation
    # of the replacement happens in this same callback before the message can
    # be acted upon, preserving the generation takeover invariant.
    if prior && state.conns[prior.ref] && is_pid(state.conns[prior.ref].pid) do
      send(state.conns[prior.ref].pid, {:takeover_close})
    end

    if replaced, do: demonitor(state.conns[replaced])

    state = %{
      state
      | conns: state.conns |> Map.put(ref, entry) |> maybe_drop(replaced),
        devices: Map.put(state.devices, device_id, %{ref: ref, gen: gen})
    }

    if replaced do
      Tightbeam.Firehose.Publisher.lifecycle(
        "lifecycle.takeover",
        %{device_id: device_id, user_id: conn.user_id, generation: gen},
        %{"deviceId" => device_id, "userId" => conn.user_id}
      )
    end

    {:reply, {:ok, ref, replaced}, state}
  end

  def handle_call({:publish_message, session_key, owner, seq, payload, deliver}, _from, state) do
    # Deliver, unconditionally. The wire carries hints; the store carries
    # truth. Nothing on this path may block, hold, filter, or delete.
    recipients =
      for {_ref, e} <- state.conns,
          e.user_id == owner and MapSet.member?(e.subscriptions, "chat") do
        deliver.(e.pid, payload)
      end

    # No one listening → say so and move on (operator ruling 2026-08-04: "if
    # there's no one listening simply log it"). Normal whenever agents work
    # unwatched, hence debug; the row is stored and replay serves it.
    if recipients == [] do
      Logger.debug(
        "publish #{session_key} seq #{seq}: no connected recipient for #{owner}; " <>
          "stored, replay serves it"
      )
    end

    {:reply, :ok, state}
  end

  def handle_call({:broadcast, owner, payload, deliver}, _from, state) do
    for {_ref, e} <- state.conns,
        e.user_id == owner and MapSet.member?(e.subscriptions, "chat"),
        do: deliver.(e.pid, payload)

    {:reply, :ok, state}
  end

  def handle_call({:publish_work_state, owner, payload, deliver}, _from, state) do
    for {_ref, e} <- state.conns,
        e.user_id == owner and MapSet.member?(e.subscriptions, "work_state"),
        do: deliver.(e.pid, payload)

    {:reply, :ok, state}
  end

  def handle_call({:publish_work_item, owners, payload, deliver}, _from, state) do
    for {_ref, e} <- state.conns,
        MapSet.member?(owners, e.user_id) and MapSet.member?(e.subscriptions, "work_state"),
        do: deliver.(e.pid, payload)

    {:reply, :ok, state}
  end

  def handle_call({:within_rate_limit, device_id, kind, limit, window_ms}, _from, state) do
    now = System.monotonic_time(:millisecond)
    key = {device_id, kind}
    {timestamps, _expires} = Map.get(state.rate_windows, key, {[], now})
    recent = Enum.filter(timestamps, &(&1 > now - window_ms))
    allowed = length(recent) < limit

    windows =
      Map.put(
        state.rate_windows,
        key,
        {if(allowed, do: [now | recent], else: recent), now + window_ms}
      )

    {:reply, allowed, %{state | rate_windows: windows}}
  end

  @impl true
  def handle_cast({:unregister, ref}, state) do
    case state.conns[ref] do
      nil ->
        {:noreply, state}

      e ->
        demonitor(e)
        # Generation guard: only clear the device slot if THIS ref still owns it.
        devices =
          case state.devices[e.device_id] do
            %{ref: ^ref} -> Map.delete(state.devices, e.device_id)
            _ -> state.devices
          end

        {:noreply, %{state | conns: Map.delete(state.conns, ref), devices: devices}}
    end
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.conns, fn {_ref, entry} -> entry.monitor == monitor end) do
      {ref, _entry} -> handle_cast({:unregister, ref}, state)
      nil -> {:noreply, state}
    end
  end

  def handle_info(:expire_rate_windows, state) do
    now = System.monotonic_time(:millisecond)

    windows =
      Map.reject(state.rate_windows, fn {_key, {_timestamps, expires}} -> expires <= now end)

    Process.send_after(self(), :expire_rate_windows, 60_000)
    {:noreply, %{state | rate_windows: windows}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp demonitor(%{monitor: monitor}) when is_reference(monitor),
    do: Process.demonitor(monitor, [:flush])

  defp demonitor(_), do: :ok

  defp maybe_drop(conns, nil), do: conns
  defp maybe_drop(conns, ref), do: Map.delete(conns, ref)
end
