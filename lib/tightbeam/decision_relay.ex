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

  The relay is a separate process started through `Tightbeam.HarklightChild`,
  whose lifetime lock keeps one relay per owner. The only change it makes in
  Tightbeam is recording the owner's exact tapped choice as the ruling, so its
  failure never blocks or changes a decision request; when it exits it is
  started again after ten seconds. This process is a temporary child: nothing
  here can count against the gateway's restart limits.
  """
  use GenServer
  require Logger

  alias Tightbeam.{DB, HarklightChild}

  @restart_after :timer.seconds(10)

  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Whether the default Harklight connection is set up for this base directory."
  def configured?(base_dir) do
    identity =
      System.get_env("HARKLIGHT_IDENTITY_DIR") || Path.join([base_dir, "harklight", "identity"])

    File.regular?(Path.join(identity, "enrollment.json"))
  end

  @impl true
  def init(opts) do
    base = Keyword.fetch!(opts, :base_dir)

    if configured?(base) do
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
        relays: %{}
      }

      {:ok, state, {:continue, :start}}
    else
      Logger.info("Decision-request relay is off: Tightbeam has no Harklight connection.")
      :ignore
    end
  end

  @impl true
  def handle_continue(:start, state) do
    case DB.query(state.db, "SELECT userId FROM users WHERE isAdmin=1 ORDER BY createdAt,userId") do
      {:ok, rows} ->
        {:noreply, Enum.reduce(rows, state, fn [owner], acc -> start(acc, owner) end)}

      {:error, reason} ->
        Logger.warning("Decision-request relay could not read admin users: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:start, owner}, state), do: {:noreply, start(state, owner)}

  def handle_info({port, {:data, output}}, state) when is_port(port) do
    case owner_of(state, port) do
      nil ->
        :ok

      owner ->
        for line <- String.split(output, "\n", trim: true),
            do: Logger.warning("Decision-request relay for #{owner}: #{line}")
    end

    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, state) when is_port(port) do
    case owner_of(state, port) do
      nil ->
        {:noreply, state}

      owner ->
        Logger.warning(
          "Decision-request relay for #{owner} exited (#{status}); starting it again."
        )

        {:noreply, retry(state, owner)}
    end
  end

  def handle_info({:EXIT, _port, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    for {_owner, port} <- state.relays, is_port(port), do: HarklightChild.request_stop(port)
    :ok
  end

  defp start(state, owner) do
    dir = Path.join([state.base, "decision-relay", owner_dir(owner)])

    args = ["decision-relay", "--as-user", owner, "--state-dir", dir]

    opts = [
      base_dir: state.base,
      cli_path: state.cli,
      # Discovery reads this base directory's gateway.json, never an
      # endpoint named in the gateway's own environment.
      env:
        [
          {"TIGHTBEAM_BASE_DIR", state.base},
          {"TIGHTBEAM_URL", nil},
          {"TIGHTBEAM_TOKEN", nil}
        ] ++ state.env
    ]

    with {:ok, port, _initial} <-
           HarklightChild.open({:decision_relay, owner}, state.cli, args, opts),
         true <- Port.command(port, "continue\n") do
      %{state | relays: Map.put(state.relays, owner, port)}
    else
      error ->
        Logger.warning(
          "Decision-request relay for #{owner} did not start (#{inspect(error)}); trying again."
        )

        retry(state, owner)
    end
  rescue
    error ->
      Logger.warning(
        "Decision-request relay for #{owner} did not start (#{Exception.message(error)}); trying again."
      )

      retry(state, owner)
  end

  defp retry(state, owner) do
    Process.send_after(self(), {:start, owner}, state.restart_after)
    %{state | relays: Map.delete(state.relays, owner)}
  end

  defp owner_of(state, port) do
    Enum.find_value(state.relays, fn {owner, relay} -> if relay == port, do: owner end)
  end

  # User ids are free text; the directory name must not be.
  defp owner_dir(owner), do: :crypto.hash(:sha256, owner) |> Base.encode16(case: :lower)
end
