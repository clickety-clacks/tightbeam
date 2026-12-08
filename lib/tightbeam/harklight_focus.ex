defmodule Tightbeam.HarklightFocus do
  @moduledoc """
  Opt-in Harklight focus for agents.

  An agent reads what the user is looking at with `harklight-focus`, or
  subscribes its session to focus changes for 30 minutes with
  `harklight-focus-subscribe`. Focus is never sent to a session that did not
  subscribe. This process runs one `harklight-agent focus --follow`, keeps the
  latest focus and when it changed in memory, and wakes each unexpired
  subscriber when the focus changes. The flag `harklight_focus_optin` gates all
  of it.
  """

  use GenServer
  require Logger

  alias Tightbeam.{DB, HarklightAccounts, HarklightAgent, HarklightChild, Wakes}
  alias Tightbeam.DB.Txn

  @subscription_ms 30 * 60_000
  @restart_delays [1_000, 2_000, 4_000, 8_000, 16_000, 32_000, 64_000, 128_000, 300_000]

  @ddl """
  CREATE TABLE IF NOT EXISTS harklight_focus_subscriptions (
    sessionKey TEXT PRIMARY KEY REFERENCES sessions(sessionKey),
    subscribedAt INTEGER NOT NULL,
    expiresAt INTEGER NOT NULL,
    expiryWakeId TEXT NOT NULL
  );
  """

  @expiry_prompt "Your Harklight focus subscription ended after 30 minutes. To keep receiving updates on what the user is looking at, run `tightbeam harklight-focus-subscribe` again."

  def enabled?, do: Tightbeam.FeatureFlags.read(:harklight_focus_optin)

  def ensure_schema(db) do
    if enabled?(), do: DB.execute(db, @ddl), else: :ok
  end

  @doc "The supervised watcher, present only while the flag is on."
  def child_spec_if_enabled(opts) do
    if enabled?(), do: {__MODULE__, opts}
  end

  defp disabled do
    %{
      code: "harklight_focus_disabled",
      message:
        "Harklight focus commands are off on this gateway (TIGHTBEAM_HARKLIGHT_FOCUS_OPTIN is not enabled)."
    }
  end

  @doc """
  Returns what the user is looking at now and when it last changed. The
  watcher's follower supplies the latest focus, kept in memory only.
  `changedAt` is nil until Tightbeam sees focus change after it starts. Before
  the follower has reported, `harklight-agent focus` is run once instead.
  """
  def read(_call, opts \\ []) do
    with true <- enabled?() || disabled() do
      case latest() do
        {:ok, focus, changed_at} ->
          %{focus: focus, changed_at: changed_at}

        {:unconfirmed, remembered, changed_at} ->
          case read_once(opts) do
            %{focus: ^remembered} = current -> %{current | changed_at: changed_at}
            other -> other
          end

        :none ->
          read_once(opts)
      end
    end
  end

  defp latest do
    case Process.whereis(__MODULE__) do
      nil -> :none
      pid -> GenServer.call(pid, :latest)
    end
  catch
    # :noproc is the expected race after whereis; other exits are logged.
    :exit, reason ->
      unless noproc?(reason),
        do: Logger.warning("Harklight focus follower did not answer (#{exit_class(reason)})")

      :none
  end

  defp noproc?({:noproc, _call}), do: true
  defp noproc?(_reason), do: false

  defp exit_class({reason, {GenServer, :call, _args}}), do: exit_class(reason)
  defp exit_class(reason) when is_atom(reason), do: reason
  defp exit_class({tag, _detail}) when is_atom(tag), do: tag
  defp exit_class(_reason), do: :unclassified

  defp read_once(opts) do
    case HarklightAgent.runner(opts, "harklight_cli_missing") do
      {:ok, run} ->
        case run.(["focus"]) do
          {output, 0} ->
            case JSON.decode(String.trim(output)) do
              {:ok, decoded} when is_map(decoded) ->
                case focus_value(decoded) do
                  nil -> invalid_output()
                  focus -> %{focus: focus, changed_at: nil}
                end

              _ ->
                invalid_output()
            end

          {output, status} ->
            %{
              code: "harklight_focus_failed",
              message:
                "harklight-agent focus exited with status #{status}: #{String.trim(output)}"
            }
        end

      {:error, "harklight_cli_missing"} ->
        %{code: "harklight_cli_missing", message: HarklightAgent.missing_message()}
    end
  end

  defp invalid_output do
    %{
      code: "harklight_focus_invalid_output",
      message: "harklight-agent focus did not print a focus JSON object."
    }
  end

  # `focus` prints {"clients": [...]}; `focus --follow` prints
  # {"kind":"focus","data":{"focus":{"clients": [...]}}} per change.
  @doc false
  def focus_value(%{"kind" => "focus", "data" => %{"focus" => focus}}) when is_map(focus),
    do: focus

  def focus_value(%{"clients" => clients} = focus) when is_list(clients), do: focus
  def focus_value(_decoded), do: nil

  @doc """
  Subscribes the calling session to focus changes for 30 minutes. Subscribing
  again restarts the 30 minutes and replaces the pending expiry message.
  """
  def subscribe(db, call, opts \\ []) do
    session_key = call[:session_key]

    cond do
      not enabled?() ->
        disabled()

      not is_binary(session_key) ->
        %{
          code: "harklight_focus_session_required",
          message:
            "Only a session can subscribe; focus updates are delivered to the subscribing session."
        }

      true ->
        now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)
        expires_at = now + @subscription_ms

        {:ok, :ok} =
          DB.transaction(db, &subscribe_in_txn(&1, call, session_key, now, expires_at))

        %{subscribed: true, expires_at: expires_at}
    end
  end

  defp subscribe_in_txn(txn, call, session_key, now, expires_at) do
    previous =
      case Txn.q(
             txn,
             "SELECT expiryWakeId FROM harklight_focus_subscriptions WHERE sessionKey=?1",
             [session_key]
           ) do
        [[wake_id]] -> wake_id
        [] -> nil
      end

    wake =
      Wakes.schedule_in_txn(txn, %{
        session_key: session_key,
        creator_session_key: session_key,
        origin: "process:tightbeam",
        class: "fyi",
        due_at: expires_at,
        prompt: @expiry_prompt
      })

    Wakes.publish_change_in_txn(txn, "wake.scheduled", wake.wake_id)

    if previous, do: withdraw_expiry_in_txn(txn, call, session_key, previous)

    Txn.q(
      txn,
      """
      INSERT INTO harklight_focus_subscriptions(sessionKey,subscribedAt,expiresAt,expiryWakeId)
      VALUES(?1,?2,?3,?4)
      ON CONFLICT(sessionKey) DO UPDATE SET
        subscribedAt=excluded.subscribedAt,
        expiresAt=excluded.expiresAt,
        expiryWakeId=excluded.expiryWakeId
      """,
      [session_key, now, expires_at, wake.wake_id]
    )

    :ok
  end

  # The session withdraws its own earlier expiry message, so only the latest
  # one is delivered. One that has already been delivered stays delivered.
  defp withdraw_expiry_in_txn(txn, call, session_key, wake_id) do
    if Txn.q(txn, "SELECT 1 FROM wakes WHERE wakeId=?1 AND state='pending'", [wake_id]) != [] do
      origin = Map.get(call, :origin, "session:" <> session_key)
      principal = {:session, session_key}

      result =
        Wakes.cancel_in_txn(txn, %{
          wake_id: wake_id,
          expected_origin: origin,
          requester: %{kind: "session", id: session_key},
          reason_kind: "requester_withdrew",
          causal_source: %{
            kind: "verb_call",
            accepted_event: %{origin: origin, session_key: session_key, principal: principal}
          },
          outcome: %{kind: "no_replacement"}
        })

      if result == false,
        do: raise(DB.Error, message: "Harklight focus could not replace expiry wake #{wake_id}")
    end
  end

  ## Watcher

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      db: Keyword.get(opts, :db, DB),
      child_opts:
        Keyword.get(opts, :child_opts, Application.get_env(:tightbeam, :harklight_child_opts, [])),
      restart_delays: Keyword.get(opts, :restart_delays, @restart_delays),
      now: Keyword.get(opts, :now, fn -> System.system_time(:millisecond) end),
      port: nil,
      buffer: "",
      last: nil,
      changed_at: nil,
      attempt: 0,
      restart: nil
    }

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state), do: {:noreply, ensure_port(state)}

  @impl true
  def handle_call(:latest, _from, %{last: nil} = state), do: {:reply, :none, state}

  # Between a follower exit and its restart the remembered value may be out of
  # date, so the reader checks it against a one-shot read.
  def handle_call(:latest, _from, %{port: nil} = state),
    do: {:reply, {:unconfirmed, state.last, state.changed_at}, state}

  def handle_call(:latest, _from, state),
    do: {:reply, {:ok, state.last, state.changed_at}, state}

  @impl true
  def handle_info({:restart_due, ref}, %{restart: {_, ref}} = state),
    do: {:noreply, ensure_port(%{state | restart: nil})}

  def handle_info({port, {:data, bytes}}, %{port: port} = state) do
    {lines, rest} = split_lines(state.buffer <> bytes)
    {:noreply, Enum.reduce(lines, %{state | buffer: rest}, &focus_line/2)}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.warning("Harklight focus follower exited with status #{status}")
    {:noreply, follower_ended(state)}
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state) when is_port(port),
    do: {:noreply, follower_ended(state)}

  def handle_info(_message, state), do: {:noreply, state}

  # The wrapper ends its Agent child after the stop request; wait for it so
  # no follower outlives the watcher.
  @impl true
  def terminate(_reason, %{port: port} = state) when is_port(port) do
    stop_port(state)
    HarklightChild.await_stopped({:harklight_focus}, state.child_opts)
  end

  def terminate(_reason, _state), do: :ok

  # The one follower runs for as long as the watcher does; one that ends is
  # restarted after a delay.
  defp follower_ended(state), do: schedule_restart(%{state | port: nil, buffer: ""})

  defp ensure_port(%{port: port} = state) when is_port(port), do: state
  defp ensure_port(%{restart: {_, _}} = state), do: state

  defp ensure_port(state) do
    with executable when is_binary(executable) <- HarklightAgent.find_executable(),
         {:ok, env} <- HarklightAccounts.agent_env(nil),
         {:ok, port, initial} <-
           HarklightChild.open(
             {:harklight_focus},
             executable,
             ["focus", "--follow"],
             Keyword.put(state.child_opts, :env, env)
           ),
         # The wrapper starts forwarding the Agent's output once released.
         :ok <- release(port) do
      {lines, rest} = split_lines(initial)
      Enum.reduce(lines, %{state | port: port, buffer: rest}, &focus_line/2)
    else
      {:unreleased, port} ->
        if Port.info(port), do: Port.close(port)
        Logger.warning("Harklight focus follower not started: its wrapper did not accept release")
        schedule_restart(state)

      nil ->
        Logger.warning(
          "Harklight focus follower not started: #{HarklightAgent.missing_message()}"
        )

        schedule_restart(state)

      {:error, reason} ->
        Logger.warning("Harklight focus follower not started: #{inspect(reason)}")
        schedule_restart(state)
    end
  end

  defp release(port) do
    if Port.command(port, "continue\n"), do: :ok, else: {:unreleased, port}
  rescue
    ArgumentError -> {:unreleased, port}
  end

  defp schedule_restart(state) do
    delays = state.restart_delays
    delay = Enum.at(delays, min(state.attempt, length(delays) - 1))
    ref = make_ref()
    timer = Process.send_after(self(), {:restart_due, ref}, delay)
    %{state | restart: {timer, ref}, attempt: state.attempt + 1}
  end

  defp stop_port(%{port: port} = state) when is_port(port) do
    HarklightChild.request_stop(port)
    if Port.info(port), do: Port.close(port)
    %{state | port: nil, buffer: ""}
  end

  defp stop_port(state), do: state

  defp split_lines(bytes) do
    parts = String.split(bytes, "\n")
    {Enum.drop(parts, -1), List.last(parts)}
  end

  # The latest focus lives in memory only. A changed value is delivered to
  # unexpired subscribers; with none, nothing touches the database.
  defp focus_line(line, state) do
    line = String.trim(line)

    with {:ok, decoded} when is_map(decoded) <- JSON.decode(line),
         focus when is_map(focus) <- focus_value(decoded) do
      state = %{state | attempt: 0}

      cond do
        focus == state.last ->
          state

        # The first value after the watcher starts is a baseline: Tightbeam
        # did not see it change, so it is neither delivered nor timestamped.
        is_nil(state.last) ->
          %{state | last: focus}

        true ->
          now = state.now.()
          deliver(state.db, focus, now)
          %{state | last: focus, changed_at: now}
      end
    else
      _ ->
        if line != "", do: Logger.debug("Harklight focus follower printed an unrecognized line")
        state
    end
  end

  defp deliver(db, focus, now) do
    case DB.query(
           db,
           "SELECT sessionKey FROM harklight_focus_subscriptions WHERE expiresAt>?1 ORDER BY sessionKey",
           [now]
         ) do
      {:ok, []} ->
        :ok

      {:ok, rows} ->
        prompt = prompt(focus)

        # One transaction wakes every unexpired subscriber.
        result =
          DB.transaction(db, fn txn ->
            for [session_key] <- rows do
              wake =
                Wakes.schedule_in_txn(txn, %{
                  session_key: session_key,
                  origin: "process:tightbeam",
                  class: "fyi",
                  due_at: now,
                  prompt: prompt
                })

              Wakes.publish_change_in_txn(txn, "wake.scheduled", wake.wake_id)
            end
          end)

        with {:error, reason} <- result,
             do: Logger.warning("Harklight focus update not delivered: #{inspect(reason)}")

      {:error, reason} ->
        Logger.warning("Harklight focus subscriptions unreadable: #{inspect(reason)}")
    end
  end

  @doc false
  def prompt(focus) do
    "Harklight focus changed (you subscribed with `tightbeam harklight-focus-subscribe`): " <>
      summary(focus) <> "\n\nFocus JSON: " <> JSON.encode!(focus)
  end

  defp summary(focus) do
    case clients(focus) do
      [] -> "no Harklight client is reporting focus."
      clients -> Enum.map_join(clients, "; ", &client_summary/1) <> "."
    end
  end

  defp clients(%{"clients" => clients}) when is_list(clients), do: Enum.filter(clients, &is_map/1)
  defp clients(_focus), do: []

  defp client_summary(client) do
    device = client["device_name"] || client["device_id"] || "a device"

    [
      if(client["in_front"] == true, do: "in front", else: "not in front"),
      if(client["connected"] == false, do: "disconnected"),
      labeled("screen", client["screen"]),
      labeled("item", client["item_id"]),
      labeled("entry", client["visible_entry_id"])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
    |> then(&"#{device}: #{&1}")
  end

  defp labeled(_label, nil), do: nil
  defp labeled(label, value), do: "#{label} #{value}"
end
