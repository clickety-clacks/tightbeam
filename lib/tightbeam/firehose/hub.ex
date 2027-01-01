defmodule Tightbeam.Firehose.Hub do
  @moduledoc "Live-only Firehose fanout; startup is owned by Gateway."
  use GenServer
  require Logger
  alias Tightbeam.DB
  alias Tightbeam.Firehose.{Publisher, SessionIndex}

  # An approximately 2 GB held-backlog budget across 30 stalled apps gives each app about 64 MB.
  @max_app_backlog_bytes 64 * 1_024 * 1_024

  defmodule Socket do
    @moduledoc false
    defstruct monitor: nil,
              mode: :pending,
              user_id: nil,
              is_admin: false,
              device_id: nil,
              principal_kind: nil,
              principal_id: nil,
              session_key: nil,
              subscriptions: %{},
              pending_subscriptions: %{},
              pending_notices: :queue.new(),
              pending_notice_bytes: 0,
              backlog_counter: nil,
              seq: 0,
              overflowed: false
  end

  # `archetypes` maps each committed session key to its archetype for the
  # archetype filter. It is loaded once at start and then kept current from the
  # session notices this process already receives, so matching never reads the
  # database per notice or subscription.
  defstruct sockets: %{},
            archetypes: %{},
            sessions: %SessionIndex{},
            shutting_down: false,
            shutdown_waiter: nil

  # Committed outboxes use the same admission path as direct publications.
  def destination(server), do: server

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def register(server \\ __MODULE__, pid \\ self()), do: register(server, pid, %{mode: :all})
  def register(server, pid, opts), do: GenServer.call(server, {:register, pid, opts})

  def subscribe(server, pid, id, filters),
    do: GenServer.call(server, {:subscribe, pid, id, filters})

  def begin_subscribe(server, pid, id, filters),
    do: GenServer.call(server, {:begin_subscribe, pid, id, filters})

  def finish_subscribe(server, pid, id, notices),
    do: GenServer.call(server, {:finish_subscribe, pid, id, notices})

  def unsubscribe(server, pid, id), do: GenServer.call(server, {:unsubscribe, pid, id})
  def sequence(server, pid), do: GenServer.call(server, {:sequence, pid})
  def connection_stats(server, pid), do: GenServer.call(server, {:connection_stats, pid})
  # Kept as a no-op for older internal callers; delivery no longer waits for
  # a per-frame acknowledgement from the socket process.
  def delivered(_server, _pid), do: :ok

  def unregister(server \\ __MODULE__, pid \\ self()),
    do: GenServer.cast(server, {:unregister, pid})

  def shutdown_delivered(server, pid), do: GenServer.call(server, {:shutdown_delivered, pid})

  def shutdown(server \\ __MODULE__, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    remaining = deadline - System.monotonic_time(:millisecond)

    result =
      if remaining <= 0 do
        {:error, :deadline_exceeded}
      else
        try do
          GenServer.call(server, {:shutdown, deadline}, remaining)
        catch
          :exit, reason -> {:error, reason}
        end
      end

    if result != :ok, do: Logger.warning("firehose shutdown incomplete: #{inspect(result)}")
    result
  end

  def publish(server \\ __MODULE__, notice), do: GenServer.cast(server, {:publish, notice})

  @doc "Fan out several notices in order, with no other publication between them."
  def publish_all(server, notices), do: GenServer.cast(server, {:publish_all, notices})

  def committed(server \\ __MODULE__, class, payload, refs),
    do: GenServer.cast(server, {:committed, class, payload, refs})

  # Builds notices from the committed result alone; callers that need a
  # canonical database read use Publisher.accepted/3, which reads first.
  def accepted(server, call, result),
    do: GenServer.cast(server, {:accepted, call, result})

  def denied(server, call, error),
    do: GenServer.cast(server, {:denied, call, error})

  @impl true
  def init(opts) do
    archetypes =
      case Keyword.get(opts, :db) do
        nil -> %{}
        db -> load_archetypes(db)
      end

    {:ok,
     %__MODULE__{
       archetypes: archetypes,
       sessions: SessionIndex.load(Keyword.get(opts, :db))
     }}
  end

  # The name is registered before init runs, so a session change committed
  # after this read is already queued here and is applied in commit order.
  defp load_archetypes(db) do
    {:ok, rows} = DB.query(db, "SELECT sessionKey, archetype FROM sessions", [])
    Map.new(rows, fn [session_key, archetype] -> {session_key, archetype} end)
  end

  @impl true
  def handle_call({:register, pid, opts}, _from, state) do
    if state.shutting_down do
      send(pid, :firehose_shutdown)
      {:reply, :ok, state}
    else
      existing = state.sockets[pid]
      socket = existing || %Socket{monitor: Process.monitor(pid)}

      socket =
        struct(
          socket,
          Map.take(opts, [
            :mode,
            :user_id,
            :is_admin,
            :device_id,
            :principal_kind,
            :principal_id,
            :session_key,
            :backlog_counter
          ])
        )

      {:reply, :ok, put_in(state.sockets[pid], socket)}
    end
  end

  def handle_call({:subscribe, pid, id, filters}, _, state),
    do: {:reply, :ok, update(state, pid, &put_in(&1.subscriptions[id], filters))}

  def handle_call({:begin_subscribe, pid, id, filters}, _, state),
    do: {:reply, :ok, update(state, pid, &put_in(&1.pending_subscriptions[id], filters))}

  def handle_call({:finish_subscribe, pid, id, notices}, _, state) do
    case state.sockets[pid] do
      nil ->
        {:reply, :ok, state}

      socket ->
        case socket.pending_subscriptions[id] do
          nil ->
            {:reply, :ok, state}

          filters ->
            {pending_notices, remaining_notices, pending_notice_bytes} =
              socket.pending_notices
              |> :queue.to_list()
              |> Enum.reduce({[], [], socket.pending_notice_bytes}, fn
                {^id, _notice} = entry, {pending, remaining, bytes} ->
                  {[entry | pending], remaining, bytes - :erlang.external_size(entry)}

                entry, {pending, remaining, bytes} ->
                  {pending, [entry | remaining], bytes}
              end)

            pending_notices = Enum.reverse(pending_notices)
            remaining_notices = Enum.reverse(remaining_notices)

            {snapshot_frames, seq} =
              matching_notice_frames(
                Enum.map(notices, &scope_plan_notice(socket, &1)),
                id,
                filters,
                socket.seq,
                {state.archetypes, state.sessions}
              )

            {pending_frames, seq} =
              matching_notice_frames(
                Enum.map(pending_notices, fn {_subscription_id, notice} ->
                  scope_plan_notice(socket, notice)
                end),
                id,
                filters,
                seq,
                {state.archetypes, state.sessions}
              )

            ready = %{"type" => "subscription_ready", "subscriptionId" => id}

            socket = %{
              socket
              | subscriptions: Map.put(socket.subscriptions, id, filters),
                pending_subscriptions: Map.delete(socket.pending_subscriptions, id),
                pending_notices: :queue.from_list(remaining_notices),
                pending_notice_bytes: pending_notice_bytes,
                seq: seq
            }

            socket =
              enqueue(socket, pid, [ready | snapshot_frames ++ pending_frames])

            {:reply, :ok, put_in(state.sockets[pid], socket)}
        end
    end
  end

  def handle_call({:unsubscribe, pid, id}, _, state),
    do:
      {:reply, :ok, update(state, pid, &%{&1 | subscriptions: Map.delete(&1.subscriptions, id)})}

  def handle_call({:sequence, pid}, _, state),
    do: {:reply, (state.sockets[pid] && state.sockets[pid].seq) || 0, state}

  def handle_call({:connection_stats, pid}, _, state) do
    socket = state.sockets[pid]

    stats =
      if socket do
        %{
          queued: socket_queue_length(pid) + :queue.len(socket.pending_notices),
          in_flight: false,
          overflowed: socket.overflowed,
          seq: socket.seq
        }
      end

    {:reply, stats, state}
  end

  def handle_call({:shutdown, deadline}, from, state) do
    Process.send_after(
      self(),
      {:shutdown_timeout, from},
      max(deadline - System.monotonic_time(:millisecond), 0)
    )

    Enum.each(Map.keys(state.sockets), &send(&1, :firehose_shutdown))

    if map_size(state.sockets) == 0,
      do: {:reply, :ok, %{state | shutting_down: true}},
      else: {:noreply, %{state | shutting_down: true, shutdown_waiter: from}}
  end

  def handle_call({:shutdown_delivered, pid}, _, state), do: {:reply, :ok, drop(state, pid)}

  @impl true
  def handle_cast({:resource_participants, resource, id, keys}, state),
    do:
      {:noreply,
       %{state | sessions: SessionIndex.put_resource(state.sessions, resource, id, keys)}}

  def handle_cast({:decision_participants, id, keys}, state),
    do: {:noreply, %{state | sessions: SessionIndex.put_decision(state.sessions, id, keys)}}

  def handle_cast({:session_parent, key, parent}, state),
    do: {:noreply, %{state | sessions: SessionIndex.put_parent(state.sessions, key, parent)}}

  def handle_cast({:unregister, pid}, state), do: {:noreply, drop(state, pid)}

  def handle_cast({:publish, notice}, state),
    do: {:noreply, fanout(state, notice)}

  def handle_cast({:publish_scoped, _, _}, %{shutting_down: true} = state), do: {:noreply, state}

  def handle_cast({:publish_scoped, %{"class" => class} = notice, audience}, state) do
    sockets =
      Map.new(state.sockets, fn {pid, socket} ->
        principal = {socket.principal_kind, socket.principal_id}

        owner_principal = {:owner, socket.user_id}

        if principal in audience or
             (socket.principal_kind in [:user, :session] and owner_principal in audience) do
          {pid,
           deliver_matching_notice(socket, pid, notice, {state.archetypes, state.sessions}, class)}
        else
          {pid, socket}
        end
      end)

    {:noreply, %{state | sockets: sockets}}
  end

  def handle_cast({:publish_all, notices}, state),
    do: {:noreply, Enum.reduce(notices, state, &fanout(&2, &1))}

  def handle_cast({:committed, _, _, _}, %{shutting_down: true} = state),
    do: {:noreply, state}

  def handle_cast({:committed, class, payload, refs}, state)
      when class in ~w(session.spawned session.updated session.harness_changed session.retired) do
    session_key = refs["sessionKey"] || payload[:session_key] || payload["sessionKey"]
    owner = refs["ownerUserId"] || payload[:owner_user_id] || payload["ownerUserId"]

    state =
      track_archetype(state, session_key, payload[:archetype] || payload["archetype"])

    probe = %{
      "class" => class,
      "refs" => Map.merge(refs, %{"sessionKey" => session_key, "ownerUserId" => owner}),
      "payload" => %{"sessionKey" => session_key, "ownerUserId" => owner}
    }

    recipients =
      Enum.filter(state.sockets, fn {pid, socket} ->
        cond do
          socket.mode == :pending or socket.overflowed ->
            false

          revoked?(probe, socket) ->
            send(pid, :firehose_revoked)
            false

          true ->
            interested?(socket, probe, {state.archetypes, state.sessions})
        end
      end)

    if recipients == [] do
      {:noreply, state}
    else
      notice = Publisher.committed_notice(class, payload, refs)
      {:noreply, deliver_to_interested(state, recipients, notice)}
    end
  end

  def handle_cast({:committed, class, payload, refs}, state),
    do: {:noreply, fanout(state, Publisher.committed_notice(class, payload, refs))}

  def handle_cast({:accepted, call, result}, state),
    do:
      {:noreply,
       Enum.reduce(Publisher.accepted_notices(nil, call, result), state, &fanout(&2, &1))}

  def handle_cast({:denied, call, error}, state),
    do: {:noreply, Enum.reduce(Publisher.denied_notices(call, error), state, &fanout(&2, &1))}

  def handle_cast(_, state), do: {:noreply, state}

  defp interested?(%{mode: :all}, _notice, _archetypes), do: true

  defp interested?(socket, notice, archetypes) do
    Enum.any?(Map.merge(socket.subscriptions, socket.pending_subscriptions), fn {_id, filters} ->
      matches?(notice, filters, archetypes)
    end)
  end

  defp deliver_to_interested(state, recipients, notice) do
    sockets =
      Enum.reduce(recipients, state.sockets, fn {pid, socket}, sockets ->
        Map.put(
          sockets,
          pid,
          deliver_matching_notice(socket, pid, notice, {state.archetypes, state.sessions})
        )
      end)

    %{state | sockets: sockets}
  end

  defp fanout(%{shutting_down: true} = state, _), do: state

  defp fanout(state, notice) do
    state = track_notice_archetype(state, notice)

    sockets =
      Map.new(state.sockets, fn {pid, socket} ->
        {pid, deliver_notice(socket, pid, notice, {state.archetypes, state.sessions})}
      end)

    %{state | sockets: sockets}
  end

  # Session notices carry the committed session row; keep the archetype map
  # current before matching, so a spawn or repoint matches its own notice.
  defp track_notice_archetype(state, %{"class" => "session." <> _, "payload" => payload})
       when is_map(payload),
       do: track_archetype(state, payload["sessionKey"], payload["archetype"])

  defp track_notice_archetype(state, _notice), do: state

  defp track_archetype(state, session_key, archetype)
       when is_binary(session_key) and is_binary(archetype),
       do: put_in(state.archetypes[session_key], archetype)

  defp track_archetype(state, _session_key, _archetype), do: state

  defp deliver_notice(
         %{mode: :filtered, is_admin: false} = socket,
         _pid,
         %{"class" => class},
         _archetypes
       )
       when class in ["capacity.changed", "accounts.verified_groups.changed"],
       do: socket

  defp deliver_notice(%{mode: :pending} = socket, _, _, _), do: socket
  defp deliver_notice(%{overflowed: true} = socket, _, _, _), do: socket

  defp deliver_notice(%{mode: :all} = socket, _, %{"class" => class}, _)
       when class in ~w(breathing.changed assignment.changed),
       do: socket

  defp deliver_notice(socket, pid, notice, archetypes) do
    if revoked?(notice, socket) do
      send(pid, :firehose_revoked)
      socket
    else
      deliver_matching_notice(socket, pid, notice, archetypes)
    end
  end

  defp deliver_matching_notice(socket, pid, notice, archetypes, exact_class \\ nil)

  defp deliver_matching_notice(%{overflowed: true} = socket, _, _, _, _), do: socket

  defp deliver_matching_notice(socket, pid, notice, archetypes, exact_class) do
    notice = scope_plan_notice(socket, notice)

    subscribed = fn {_id, filters} ->
      is_nil(exact_class) or exact_class in List.wrap(filters["classes"])
    end

    subscriptions =
      if exact_class, do: Map.filter(socket.subscriptions, subscribed), else: socket.subscriptions

    pending_subscriptions =
      socket.pending_subscriptions
      |> Enum.filter(fn {id, filters} ->
        subscribed.({id, filters}) and matches?(notice, filters, archetypes)
      end)

    frames =
      if socket.mode == :all and is_nil(exact_class),
        do: [notice],
        else: matching_frames(notice, subscriptions, socket.seq, archetypes)

    if (frames == [] and pending_subscriptions == []) or secret_payload?(notice["payload"]) do
      socket
    else
      socket =
        Enum.reduce(pending_subscriptions, socket, fn {id, _filters}, socket ->
          enqueue_pending_notice(socket, pid, {id, notice})
        end)

      if socket.overflowed do
        socket
      else
        seq =
          if frames == [] or (socket.mode == :all and is_nil(exact_class)),
            do: socket.seq,
            else: List.last(frames)["seq"]

        enqueue(%{socket | seq: seq}, pid, frames)
      end
    end
  end

  defp enqueue_pending_notice(socket, _, _) when socket.overflowed, do: socket

  defp enqueue_pending_notice(socket, pid, notice) do
    pending_bytes = :erlang.external_size(notice)
    backlog_bytes = socket_backlog_bytes(socket) + pending_bytes

    if backlog_bytes > @max_app_backlog_bytes do
      overflow(socket, pid, backlog_bytes)
    else
      %{
        socket
        | pending_notices: :queue.in(notice, socket.pending_notices),
          pending_notice_bytes: socket.pending_notice_bytes + pending_bytes
      }
    end
  end

  defp enqueue(socket, _pid, []), do: socket
  defp enqueue(%{overflowed: true} = socket, _pid, _frames), do: socket

  defp enqueue(socket, pid, frames) do
    messages = Enum.map(frames, &outbound_message/1)
    outbound_bytes = Enum.reduce(messages, 0, &(&2 + :erlang.external_size(&1)))
    queued_bytes = reserve_backlog_bytes(socket.backlog_counter, outbound_bytes)
    backlog_bytes = queued_bytes + socket.pending_notice_bytes

    if backlog_bytes > @max_app_backlog_bytes do
      release_backlog_bytes(socket.backlog_counter, outbound_bytes)
      overflow(socket, pid, backlog_bytes)
    else
      Enum.each(messages, &send(pid, &1))
      socket
    end
  end

  defp socket_backlog_bytes(socket),
    do: current_backlog_bytes(socket.backlog_counter) + socket.pending_notice_bytes

  # The socket updates this shared count as it consumes frames, so fanout never scans its mailbox.
  defp current_backlog_bytes(nil), do: 0
  defp current_backlog_bytes(counter), do: :atomics.get(counter, 1)

  defp reserve_backlog_bytes(nil, bytes), do: bytes
  defp reserve_backlog_bytes(counter, bytes), do: :atomics.add_get(counter, 1, bytes)

  defp release_backlog_bytes(nil, _bytes), do: :ok
  defp release_backlog_bytes(counter, bytes), do: :atomics.sub(counter, 1, bytes)

  defp socket_queue_length(pid) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, length} -> length
      nil -> 0
    end
  end

  defp overflow(socket, pid, backlog_bytes) do
    if not socket.overflowed do
      Logger.warning(
        "firehose app dropped #{inspect(app_identity(socket))} reason=outbound_queue_overflow " <>
          "backlog_bytes=#{backlog_bytes} limit_bytes=#{@max_app_backlog_bytes} " <>
          "close_code=4008 connection=#{inspect(pid)}"
      )

      send(pid, :firehose_overflow)
    end

    %{socket | pending_notices: :queue.new(), pending_notice_bytes: 0, overflowed: true}
  end

  defp scope_plan_notice(socket, notice) do
    principal = %{
      kind: if(socket.principal_kind == :session, do: "session", else: "user"),
      id:
        if(socket.principal_kind == :session,
          do: socket.principal_id,
          else: socket.user_id || socket.principal_id
        ),
      is_admin: socket.is_admin
    }

    Tightbeam.WorkItemPlans.scope_notice(nil, notice, principal)
  end

  defp app_identity(socket) do
    %{
      principal_kind: socket.principal_kind,
      principal_id: socket.principal_id,
      user_id: socket.user_id,
      device_id: socket.device_id
    }
  end

  defp outbound_message(%{"type" => "subscription_ready"} = frame),
    do: {:firehose_control, frame}

  defp outbound_message(frame), do: {:firehose_notice, Publisher.wire_notice(frame)}

  defp matching_notice_frames(notices, id, filters, seq, archetypes) do
    {frames, seq} =
      Enum.reduce(notices, {[], seq}, fn notice, {frames, seq} ->
        case matching_frames(notice, %{id => filters}, seq, archetypes) do
          [] ->
            {frames, seq}

          [frame] ->
            {[frame | frames], frame["seq"]}
        end
      end)

    {Enum.reverse(frames), seq}
  end

  defp matching_frames(notice, subscriptions, seq, archetypes) do
    {frames, _seq} =
      Enum.sort(subscriptions)
      |> Enum.reduce({[], seq}, fn {id, filters}, {frames, n} ->
        if matches?(notice, filters, archetypes),
          do:
            {[
               Map.merge(notice, %{
                 "type" => "change",
                 "schemaVersion" => 2,
                 "subscriptionId" => id,
                 "seq" => n + 1
               })
               | frames
             ], n + 1},
          else: {frames, n}
      end)

    Enum.reverse(frames)
  end

  @doc """
  Match one notice against one subscription's filters. `archetypes` maps
  session keys to their committed archetype; the archetype filter is decided
  from it alone, never by reading the database.
  """
  def matches?(notice, filters, archetypes \\ %{}) do
    refs = notice["refs"] || %{}
    classes = filters["classes"]

    (is_nil(classes) or
       (is_list(classes) and
          Enum.any?(
            classes,
            &(is_binary(&1) and String.starts_with?(notice["class"] || "", &1))
          ))) and
      scoped_observation?(notice["class"], filters) and
      Enum.all?(
        ~w(sessionKey workItemId origin principal accountId),
        &(is_nil(filters[&1]) or filters[&1] == refs[&1])
      ) and archetype_matches?(archetypes, notice, filters) and
      subtree_matches?(archetypes, notice, filters)
  end

  defp scoped_observation?(class, filters)
       when class in ~w(breathing.changed assignment.changed) do
    is_list(filters["classes"]) and
      (is_binary(filters["workItemId"]) or is_binary(filters["sessionKey"]) or
         is_binary(filters["sessionSubtree"]))
  end

  defp scoped_observation?(_class, _filters), do: true

  defp subtree_matches?(context, notice, filters) do
    case filters["sessionSubtree"] do
      nil ->
        true

      root when is_binary(root) ->
        index =
          case context do
            {_, index} -> index
            _ -> %SessionIndex{}
          end

        SessionIndex.matches?(index, notice, root)

      _ ->
        false
    end
  end

  defp archetype_matches?({archetypes, _index}, notice, filters),
    do: archetype_matches?(archetypes, notice, filters)

  defp archetype_matches?(archetypes, notice, filters) do
    case filters["archetype"] do
      nil ->
        true

      archetype when is_binary(archetype) ->
        case get_in(notice, ["refs", "sessionKey"]) do
          session_key when is_binary(session_key) ->
            Map.get(archetypes, session_key) == archetype

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp revoked?(_notice, %{principal_kind: :observer}), do: false

  defp revoked?(%{"class" => "device.revoked", "refs" => refs}, socket),
    do: refs["deviceId"] == socket.device_id

  # Retiring a session closes only the sockets bound to it: the session's own
  # socket and an operator socket that selected it. A user-level socket stays
  # open when one of the user's sessions retires.
  defp revoked?(%{"class" => "session.retired"} = notice, socket) do
    payload = notice["payload"] || %{}
    refs = notice["refs"] || %{}

    case bound_session_key(socket) do
      key when is_binary(key) -> refs["sessionKey"] == key or payload["sessionKey"] == key
      _ -> false
    end
  end

  defp revoked?(_notice, _socket), do: false

  defp bound_session_key(%{principal_kind: :session, principal_id: key}), do: key
  defp bound_session_key(%{session_key: key}), do: key

  defp secret_payload?(payload) when is_map(payload) do
    Enum.any?(payload, fn {key, value} ->
      key in ["cliToken", "token", "identityToken"] or secret_payload?(value)
    end)
  end

  defp secret_payload?(payload) when is_list(payload), do: Enum.any?(payload, &secret_payload?/1)
  defp secret_payload?(_payload), do: false

  defp update(state, pid, fun) do
    case state.sockets[pid] do
      nil -> state
      socket -> put_in(state.sockets[pid], fun.(socket))
    end
  end

  defp drop(state, pid) do
    {socket, sockets} = Map.pop(state.sockets, pid)
    if socket, do: Process.demonitor(socket.monitor, [:flush])
    state = %{state | sockets: sockets}

    if state.shutdown_waiter && map_size(sockets) == 0 do
      GenServer.reply(state.shutdown_waiter, :ok)
      %{state | shutdown_waiter: nil}
    else
      state
    end
  end

  @impl true
  def handle_info({:shutdown_timeout, from}, %{shutdown_waiter: from} = state) do
    GenServer.reply(from, {:error, :deadline_exceeded})
    {:noreply, %{state | shutdown_waiter: nil}}
  end

  def handle_info({:shutdown_timeout, _from}, state), do: {:noreply, state}

  def handle_info({:DOWN, monitor, :process, pid, _}, state) do
    case state.sockets[pid] do
      %{monitor: ^monitor} -> {:noreply, drop(state, pid)}
      _ -> {:noreply, state}
    end
  end
end
