defmodule Tightbeam.HarklightFocus do
  @moduledoc """
  Opt-in Harklight focus for agents.

  An agent reads what the user is looking at with `harklight-focus`, or
  subscribes its session to focus changes for 30 minutes with
  `harklight-focus-subscribe`. Focus is never sent to a session that did not
  subscribe. While at least one subscription is unexpired this process runs one
  `harklight-agent focus --follow` and wakes each subscriber when the focus
  changes. The flag `harklight_focus_optin` gates all of it.
  """

  use GenServer
  require Logger

  alias Tightbeam.{DB, HarklightAgent, HarklightChild, Wakes}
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

  @doc "Runs `harklight-agent focus` once and returns its focus."
  def read(_call, opts \\ []) do
    with true <- enabled?() || disabled(),
         {:ok, run} <- HarklightAgent.runner(opts, "harklight_cli_missing") do
      case run.(["focus"]) do
        {output, 0} ->
          case JSON.decode(String.trim(output)) do
            {:ok, focus} when is_map(focus) ->
              %{focus: focus}

            _ ->
              %{
                code: "harklight_focus_invalid_output",
                message: "harklight-agent focus did not print a JSON object."
              }
          end

        {output, status} ->
          %{
            code: "harklight_focus_failed",
            message: "harklight-agent focus exited with status #{status}: #{String.trim(output)}"
          }
      end
    else
      {:error, "harklight_cli_missing"} ->
        %{code: "harklight_cli_missing", message: "harklight-agent is not installed."}

      %{code: _} = refusal ->
        refusal
    end
  end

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

        subscriptions_changed()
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

  defp subscriptions_changed do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> send(pid, :refresh)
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
      port: nil,
      buffer: "",
      last: nil,
      attempt: 0,
      restart: nil,
      expiry: nil
    }

    {:ok, state, {:continue, :refresh}}
  end

  @impl true
  def handle_continue(:refresh, state), do: {:noreply, refresh(state)}

  @impl true
  def handle_info(:refresh, state), do: {:noreply, refresh(state)}

  def handle_info({:expiry_due, ref}, %{expiry: {_, ref}} = state),
    do: {:noreply, refresh(%{state | expiry: nil})}

  def handle_info({:restart_due, ref}, %{restart: {_, ref}} = state),
    do: {:noreply, refresh(%{state | restart: nil})}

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

  @impl true
  def terminate(_reason, state), do: stop_port(state)

  # A follower that ends while subscribers remain is restarted after a delay.
  defp follower_ended(state) do
    %{state | port: nil, buffer: ""}
    |> schedule_restart()
    |> refresh()
  end

  # Runs the follower while any subscription is unexpired and arms one timer
  # for the earliest expiry.
  defp refresh(state) do
    now = System.system_time(:millisecond)
    state = cancel_expiry(state)

    case earliest_expiry(state.db, now) do
      nil ->
        state |> stop_port() |> cancel_restart() |> Map.merge(%{last: nil, attempt: 0})

      earliest ->
        ref = make_ref()
        timer = Process.send_after(self(), {:expiry_due, ref}, max(earliest - now, 0) + 1)
        ensure_port(%{state | expiry: {timer, ref}})
    end
  end

  defp earliest_expiry(db, now) do
    case DB.query(
           db,
           "SELECT MIN(expiresAt) FROM harklight_focus_subscriptions WHERE expiresAt>?1",
           [now]
         ) do
      {:ok, [[earliest]]} ->
        earliest

      {:error, reason} ->
        Logger.warning("Harklight focus subscriptions unreadable: #{inspect(reason)}")
        nil
    end
  end

  defp ensure_port(%{port: port} = state) when is_port(port), do: state
  defp ensure_port(%{restart: {_, _}} = state), do: state

  defp ensure_port(state) do
    with executable when is_binary(executable) <- HarklightAgent.find_executable(),
         {:ok, port, initial} <-
           HarklightChild.open(
             {:harklight_focus},
             executable,
             ["focus", "--follow"],
             state.child_opts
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
        Logger.warning("Harklight focus follower not started: harklight-agent is not installed")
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

  defp cancel_expiry(%{expiry: {timer, _}} = state) do
    Process.cancel_timer(timer)
    %{state | expiry: nil}
  end

  defp cancel_expiry(state), do: state

  defp cancel_restart(%{restart: {timer, _}} = state) do
    Process.cancel_timer(timer)
    %{state | restart: nil}
  end

  defp cancel_restart(state), do: state

  defp split_lines(bytes) do
    parts = String.split(bytes, "\n")
    {Enum.drop(parts, -1), List.last(parts)}
  end

  defp focus_line(line, state) do
    line = String.trim(line)

    case JSON.decode(line) do
      {:ok, focus} when is_map(focus) ->
        state = %{state | attempt: 0}
        if focus == state.last, do: state, else: deliver(state, focus, line)

      _ ->
        if line != "", do: Logger.debug("Harklight focus follower printed a non-JSON line")
        state
    end
  end

  # One transaction wakes every unexpired subscriber.
  defp deliver(state, focus, line) do
    now = System.system_time(:millisecond)
    prompt = prompt(focus, line)

    result =
      DB.transaction(state.db, fn txn ->
        for [session_key] <-
              Txn.q(
                txn,
                "SELECT sessionKey FROM harklight_focus_subscriptions WHERE expiresAt>?1 ORDER BY sessionKey",
                [now]
              ) do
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

    case result do
      {:ok, _} ->
        %{state | last: focus}

      {:error, reason} ->
        Logger.warning("Harklight focus update not delivered: #{inspect(reason)}")
        state
    end
  end

  @doc false
  def prompt(focus, line) do
    "Harklight focus changed (you subscribed with `tightbeam harklight-focus-subscribe`): " <>
      summary(focus) <> "\n\nFocus JSON: " <> line
  end

  defp summary(focus) do
    case clients(focus) do
      [] ->
        "no Harklight client is reporting focus."

      clients ->
        Enum.map_join(clients, "; ", &client_summary/1) <> "."
    end
  end

  defp clients(%{"clients" => clients}) when is_list(clients), do: Enum.filter(clients, &is_map/1)
  defp clients(%{"focus" => focus}) when is_map(focus), do: clients(focus)
  defp clients(%{"data" => data}) when is_map(data), do: clients(data)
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
