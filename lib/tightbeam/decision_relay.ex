defmodule Tightbeam.DecisionRelay do
  @moduledoc """
  Runs `tightbeam decision-relay` for each admin user when Tightbeam has
  Harklight configured, so the decision request Tightbeam files while every
  coordinator is held reaches the owner's Harklight with no model and no agent
  turn.

  Harklight is configured when the default connection's identity directory
  (`HARKLIGHT_IDENTITY_DIR`, or `<base>/harklight/identity`) holds the
  `enrollment.json` that `tightbeam harklight-agent setup` writes. Without it
  the relay is off. The gateway checks at start; connecting Harklight already
  ends with a gateway restart.

  An installation can name one of its `TIGHTBEAM_HARKLIGHT_ACCOUNTS` for the
  relay instead, with `TIGHTBEAM_DECISION_RELAY_HARKLIGHT_ACCOUNT`. Every
  Harklight call of the relay then runs with that account's environment, and the
  relay is on when that account's identity directory holds an enrollment.

  The relay keeps its state per connection. When it has moved to another one, a
  second relay runs on each configured connection it has state for, with
  `--moved-to`: it takes the open messages there down once the new connection
  has sent them, and exits when none are left.

  The relay is a separate process started through `Tightbeam.HarklightChild`,
  whose lifetime lock keeps one relay per owner. The only change it makes in
  Tightbeam is recording the owner's exact tapped choice as the ruling, so its
  failure never blocks or changes a decision request; when it exits it is
  started again after ten seconds. This process is a temporary child: nothing
  here can count against the gateway's restart limits.
  """
  use GenServer
  require Logger

  alias Tightbeam.{DB, HarklightAccounts, HarklightChild}

  @restart_after :timer.seconds(10)

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Whether the Harklight connection the relay uses is set up for this base directory."
  def configured?(base_dir), do: base_dir |> connection(account()) |> enrolled?()

  defp account, do: Application.get_env(:tightbeam, :decision_relay_harklight_account)

  # The default connection is the gateway's own environment, which the relay
  # inherits.
  defp connection(base, nil) do
    identity =
      System.get_env("HARKLIGHT_IDENTITY_DIR") || Path.join([base, "harklight", "identity"])

    %{account: nil, identity: identity, env: []}
  end

  defp connection(_base, name) do
    case HarklightAccounts.agent_env(name) do
      {:ok, env} ->
        identity =
          case List.keyfind(env, "HARKLIGHT_IDENTITY_DIR", 0) do
            {_key, identity} -> identity
            nil -> System.get_env("HARKLIGHT_IDENTITY_DIR")
          end

        %{account: name, identity: identity, env: env}

      {:error, _unknown} ->
        %{account: name, identity: nil, env: []}
    end
  end

  defp enrolled?(%{identity: nil}), do: false
  defp enrolled?(%{identity: identity}), do: File.regular?(Path.join(identity, "enrollment.json"))

  @impl true
  def init(opts) do
    base = Keyword.fetch!(opts, :base_dir)
    connection = connection(base, account())

    if enrolled?(connection) do
      # The running bundled relay may pass on coordinator-hold choices; see
      # Tightbeam.DecisionRelayAllowlist.
      Application.put_env(:tightbeam, :decision_request_relay_enabled, true)
      Process.flag(:trap_exit, true)

      state = %{
        db: Keyword.fetch!(opts, :db),
        base: base,
        cli: Keyword.fetch!(opts, :cli),
        restart_after: Keyword.get(opts, :restart_after, @restart_after),
        env: Keyword.get(opts, :env, []),
        connection: connection,
        relays: %{}
      }

      {:ok, state, {:continue, :start}}
    else
      log_off(connection)
      :ignore
    end
  end

  defp log_off(%{account: nil}),
    do: Logger.info("Decision-request relay is off: Tightbeam has no Harklight connection.")

  defp log_off(%{account: name}) do
    Logger.warning(
      "Decision-request relay is off: TIGHTBEAM_DECISION_RELAY_HARKLIGHT_ACCOUNT names " <>
        "#{inspect(name)}, which is not a connected account in TIGHTBEAM_HARKLIGHT_ACCOUNTS."
    )
  end

  @impl true
  def handle_continue(:start, state) do
    case DB.query(state.db, "SELECT userId FROM users WHERE isAdmin=1 ORDER BY createdAt,userId") do
      {:ok, rows} ->
        relays = for [owner] <- rows, relay <- relays(state, owner), do: relay
        {:noreply, Enum.reduce(relays, state, &start(&2, &1))}

      {:error, reason} ->
        Logger.warning("Decision-request relay could not read admin users: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  # An owner's relay, then one for each other configured connection that holds
  # state from before the relay moved.
  defp relays(state, owner) do
    current = relay_dir(state, owner, state.connection)

    earlier =
      for name <- [nil | HarklightAccounts.names()],
          connection = connection(state.base, name),
          enrolled?(connection),
          dir = relay_dir(state, owner, connection),
          dir != current,
          File.regular?(Path.join(dir, "relay.json")),
          do: {dir, %{owner: owner, connection: connection, dir: dir, moved_to: current}}

    [
      %{owner: owner, connection: state.connection, dir: current, moved_to: nil}
      | earlier |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1))
    ]
  end

  # The default connection keeps the owner's own directory. Any other is kept
  # by its identity directory, so two names for one connection share its state.
  defp relay_dir(state, owner, connection) do
    dir = Path.join([state.base, "decision-relay", digest(owner)])

    case connection_key(state, connection) do
      nil -> dir
      key -> Path.join([dir, "connections", key])
    end
  end

  defp connection_key(state, %{identity: identity}) do
    identity = Path.expand(identity)
    if identity != Path.expand(connection(state.base, nil).identity), do: digest(identity)
  end

  @impl true
  def handle_info({:start, relay}, state), do: {:noreply, start(state, relay)}

  def handle_info({port, {:data, output}}, state) when is_port(port) do
    case relay_of(state, port) do
      nil ->
        :ok

      relay ->
        for line <- String.split(output, "\n", trim: true),
            do: Logger.warning("Decision-request relay for #{label(relay)}: #{line}")
    end

    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, state) when is_port(port) do
    case relay_of(state, port) do
      nil ->
        {:noreply, state}

      %{moved_to: moved_to} = relay when is_binary(moved_to) and status == 0 ->
        Logger.info("Decision-request relay for #{label(relay)} has nothing left to take down.")
        {:noreply, %{state | relays: Map.delete(state.relays, relay.dir)}}

      relay ->
        Logger.warning(
          "Decision-request relay for #{label(relay)} exited (#{status}); starting it again."
        )

        {:noreply, retry(state, relay)}
    end
  end

  def handle_info({:EXIT, _port, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {_dir, {_relay, port}} <- state.relays,
        is_port(port),
        do: HarklightChild.request_stop(port)

    :ok
  end

  defp start(state, %{owner: owner, connection: connection, dir: dir} = relay) do
    key = connection_key(state, connection)

    args =
      ["decision-relay", "--as-user", owner, "--state-dir", dir] ++
        if(key, do: ["--connection", key], else: []) ++
        if(relay.moved_to, do: ["--moved-to", relay.moved_to], else: [])

    opts = [
      base_dir: state.base,
      cli_path: state.cli,
      # Discovery reads this base directory's gateway.json, never an
      # endpoint named in the gateway's own environment.
      env:
        (state.env ++
           connection.env ++
           [
             {"TIGHTBEAM_BASE_DIR", state.base},
             {"TIGHTBEAM_URL", nil},
             {"TIGHTBEAM_TOKEN", nil}
           ])
        |> Map.new()
        |> Map.to_list()
    ]

    lock = if key, do: {:decision_relay, owner, key}, else: {:decision_relay, owner}

    with {:ok, port, _initial} <- HarklightChild.open(lock, state.cli, args, opts),
         true <- Port.command(port, "continue\n") do
      %{state | relays: Map.put(state.relays, dir, {relay, port})}
    else
      error ->
        Logger.warning(
          "Decision-request relay for #{label(relay)} did not start (#{inspect(error)}); trying again."
        )

        retry(state, relay)
    end
  rescue
    error ->
      Logger.warning(
        "Decision-request relay for #{label(relay)} did not start (#{Exception.message(error)}); trying again."
      )

      retry(state, relay)
  end

  defp retry(state, relay) do
    Process.send_after(self(), {:start, relay}, state.restart_after)
    %{state | relays: Map.delete(state.relays, relay.dir)}
  end

  defp relay_of(state, port) do
    Enum.find_value(state.relays, fn {_dir, {relay, running}} -> if running == port, do: relay end)
  end

  defp label(%{owner: owner, moved_to: nil}), do: owner

  defp label(%{owner: owner, connection: %{account: account}}),
    do: "#{owner} on its earlier Harklight connection (#{account || "default"})"

  # User ids and paths are free text; a directory name must not be.
  defp digest(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
end
