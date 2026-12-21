defmodule Tightbeam.HarklightEnrollment do
  @moduledoc false
  use GenServer, restart: :temporary

  alias Tightbeam.{HarklightAccounts, HarklightAgent, HarklightChild, HarklightUserAccounts, Id}

  @hosted "https://app.harklight.net"

  def connect(db, owner, params, base_dir) when is_binary(owner) do
    with {:ok, requested_server} <- server_origin(params[:server]),
         {:ok, enrolled} <-
           HarklightUserAccounts.reserve(db, owner, params.account, requested_server, @hosted) do
      cond do
        is_binary(requested_server) and requested_server != enrolled.server ->
          %{
            code: "harklight_enrollment_server_mismatch",
            message:
              "Harklight connection #{params.account} uses #{enrolled.server}. Choose another name to connect to #{requested_server}."
          }

        enrolled.connected? ->
          connected(params.account, enrolled.server)

        true ->
          start_enrollment(db, owner, enrolled, params, base_dir)
      end
    else
      :invalid_origin ->
        %{
          code: "harklight_enrollment_invalid_server",
          message: "--server requires the Harklight Server's HTTPS origin."
        }

      {:error, _} ->
        HarklightUserAccounts.unavailable()
    end
  end

  def connect(_db, _owner, _params, _base_dir), do: HarklightUserAccounts.owner_required()

  defp start_enrollment(db, owner, enrolled, params, base_dir) do
    spec =
      {__MODULE__,
       {db, owner, enrolled.reference, Map.put(params, :server, enrolled.server), base_dir}}

    case DynamicSupervisor.start_child(Tightbeam.LaneSupervisor, spec) do
      {:ok, _pid} -> started(enrolled.reference)
      {:error, {:already_started, _pid}} -> started(enrolled.reference)
      {:error, _} -> unavailable()
    end
  end

  defp started(reference), do: %{state: "starting", attempt_id: reference}

  def status(db, owner, params) when is_binary(owner) do
    case HarklightUserAccounts.enrollment(db, owner, params.account) do
      {:ok, %{reference: reference} = enrolled} when reference == params.attempt_id ->
        if enrolled.connected?,
          do: connected(params.account, enrolled.server),
          else: worker_status(db, owner, reference, params.account)

      {:ok, _} ->
        unavailable()

      {:error, _} ->
        HarklightUserAccounts.unavailable()
    end
  end

  def status(_db, _owner, _params), do: HarklightUserAccounts.owner_required()

  defp worker_status(db, owner, reference, account) do
    case Registry.lookup(Tightbeam.LaneRegistry, {__MODULE__, db, reference}) do
      [{_pid, status}] ->
        status

      [] ->
        # The worker can commit enrollment and exit between the two reads.
        case HarklightUserAccounts.enrollment(db, owner, account) do
          {:ok, %{reference: ^reference, connected?: true, server: server}} ->
            connected(account, server)

          _ ->
            unavailable()
        end
    end
  end

  defp connected(account, server), do: %{state: "connected", account: account, server: server}

  defp server_origin(nil), do: {:ok, nil}

  defp server_origin(server) do
    case URI.new(String.trim(server)) do
      {:ok,
       %URI{scheme: "https", host: host, path: path, userinfo: nil, query: nil, fragment: nil} =
           origin}
      when is_binary(host) and host != "" and path in [nil, "", "/"] ->
        {:ok, URI.to_string(%{origin | host: String.downcase(host), path: nil})}

      _ ->
        :invalid_origin
    end
  end

  defp unavailable do
    %{
      code: "harklight_enrollment_incomplete",
      message:
        "Harklight did not complete enrollment. Check the Server and run harklight-connect again."
    }
  end

  def start_link({db, _owner, reference, _params, _base_dir} = args) do
    key = {__MODULE__, db, reference}
    via = {:via, Registry, {Tightbeam.LaneRegistry, key, %{state: "starting"}}}
    GenServer.start_link(__MODULE__, args, name: via)
  end

  @impl true
  def init({db, owner, reference, params, base_dir}) do
    state = %{
      db: db,
      owner: owner,
      reference: reference,
      params: params,
      base_dir: base_dir,
      approved?: false,
      ended?: false,
      pending: ""
    }

    {:ok, state, {:continue, :launch}}
  end

  @impl true
  def handle_continue(:launch, state) do
    %{db: db, reference: reference, params: params, base_dir: base_dir} = state

    with executable when is_binary(executable) <- HarklightAgent.find_executable(),
         {:ok, env} <- HarklightUserAccounts.agent_env(reference, base_dir),
         {:ok, ca_path} <- ca_file(params[:ca_pem]) do
      args = [
        "setup",
        "--server",
        params.server,
        "--browser",
        "link",
        "--json",
        "--label",
        "Tightbeam " <> params.account,
        "--identity-dir",
        Map.new(env)["HARKLIGHT_IDENTITY_DIR"],
        "--state-dir",
        Map.new(env)["HARKLIGHT_AGENT_STATE_DIR"]
      ]

      args = if ca_path, do: args ++ ["--ca-file", ca_path], else: args

      case HarklightChild.open({__MODULE__, db, reference}, executable, args,
             env: [
               {"HARKLIGHT_API_VERSION", HarklightAccounts.api_version()},
               {"HARKLIGHT_HARNESS", "tightbeam"} | env
             ],
             base_dir: base_dir
           ) do
        {:ok, port, initial} ->
          Port.command(port, "continue\n")
          {:noreply, read_events(Map.merge(state, %{port: port, ca_path: ca_path}), initial)}

        {:error, _} ->
          remove_ca(ca_path)
          {:stop, :normal, state}
      end
    else
      _ -> {:stop, :normal, state}
    end
  end

  @impl true
  def handle_info({port, {:data, bytes}}, %{port: port} = state),
    do: {:noreply, read_events(state, bytes)}

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    state = read_events(state, "\n")

    cond do
      status == 0 and state.approved? ->
        HarklightUserAccounts.connected(state.db, state.owner, state.reference)

      state.ended? ->
        HarklightUserAccounts.mark_ended(state.db, state.owner, state.reference)

      true ->
        :ok
    end

    {:stop, :normal, state}
  end

  @impl true
  def terminate(_reason, state), do: remove_ca(state[:ca_path])

  defp read_events(state, bytes) do
    [pending | reversed] =
      :binary.split(state.pending <> bytes, "\n", [:global]) |> Enum.reverse()

    reversed
    |> Enum.reverse()
    |> Enum.reduce(%{state | pending: pending}, &read_event/2)
  end

  defp read_event(line, state) do
    case JSON.decode(line) do
      {:ok, %{"event" => "approval_required", "url" => url}} when is_binary(url) ->
        key = {__MODULE__, state.db, state.reference}

        Registry.update_value(Tightbeam.LaneRegistry, key, fn _ ->
          %{state: "approval_required", url: url}
        end)

        state

      {:ok, %{"event" => "enrollment", "state" => "approved"}} ->
        %{state | approved?: true}

      {:ok, %{"event" => "enrollment", "state" => result}}
      when result in ["cancelled", "declined", "expired"] ->
        %{state | ended?: true}

      _ ->
        state
    end
  end

  defp ca_file(nil), do: {:ok, nil}

  defp ca_file(pem) do
    path = Path.join(System.tmp_dir!(), "tightbeam-harklight-ca-" <> Id.uuid4())

    case File.write(path, pem, [:exclusive]) do
      :ok -> {:ok, path}
      error -> error
    end
  end

  defp remove_ca(nil), do: :ok
  defp remove_ca(path), do: File.rm(path)
end
