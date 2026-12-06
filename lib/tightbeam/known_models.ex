defmodule Tightbeam.KnownModels do
  @moduledoc """
  Advisory metadata for an exact harness and model reference. Eligibility and
  runtime observations remain with the existing provider and adapter paths.
  """
  use GenServer

  alias Tightbeam.KnownModels.Lookup

  @refresh_interval :timer.hours(24)
  @url ~c"https://tightbeam.ing/known-models/v1.json"

  defdelegate lookup(harness, model), to: Lookup
  def lookup(harness, model, health) do
    if Tightbeam.Harness.retired_subscription_catalog?(harness, health),
      do: Lookup.bundled(harness, model),
      else: Lookup.lookup(harness, model)
  end
  defdelegate refresh_enabled?(), to: Lookup

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    path = Path.join(Keyword.fetch!(opts, :base_dir), "known-models-v1.cache.json")
    fetch = Keyword.get(opts, :fetch, &fetch/0)
    Lookup.put(:shipped, load_catalog(Lookup.asset_path()))
    {:ok, {path, fetch}, {:continue, :load_cache}}
  end

  @impl true
  def handle_continue(:load_cache, {path, _fetch} = state) do
    catalog = if refresh_enabled?(), do: load_catalog(path), else: %{}
    Lookup.put(:refreshed, catalog)
    if refresh_enabled?(), do: send(self(), :refresh)
    {:noreply, state}
  end

  defp load_catalog(path) do
    with {:ok, bytes} <- File.read(path),
         {:ok, catalog} <- decode(bytes) do
      catalog
    else
      _ -> %{}
    end
  end

  @doc "Read, validate, and retain the exact selected archive asset before packaging."
  def install_release_asset!(input) do
    destination = Lookup.asset_path()
    bytes = File.read!(input || destination)
    {:ok, _catalog} = decode(bytes)
    if input, do: File.write!(destination, bytes)
    Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  end

  @impl true
  def handle_info(:refresh, {path, fetch} = state) do
    catalog =
      with true <- refresh_enabled?(),
           {:ok, bytes} <- fetch_catalog(fetch),
           {:ok, catalog} <- decode(bytes),
           :ok <- replace_cache(path, bytes) do
        catalog
      else
        _ -> %{}
      end

    Lookup.put(:refreshed, catalog)
    Process.send_after(self(), :refresh, @refresh_interval)
    {:noreply, state}
  end

  defp fetch_catalog(fetch) do
    fetch.()
  catch
    :error, {:failed_load_cacerts, _reason} -> {:error, :refresh_failed}
  end

  @doc false
  def decode(bytes) do
    known = MapSet.new(Tightbeam.Harness.known(), & &1.wire_name())

    with {:ok, rows} <- Lookup.decode(bytes),
         true <- Enum.all?(Map.keys(rows), &MapSet.member?(known, &1)) do
      {:ok, rows}
    else
      _ -> {:error, :invalid_catalog}
    end
  end

  defp replace_cache(path, bytes) do
    temporary = path <> "." <> Tightbeam.Id.uuid4()

    try do
      with :ok <- File.write(temporary, bytes, [:exclusive, :sync]) do
        File.rename(temporary, path)
      end
    after
      File.rm(temporary)
    end
  end

  defp fetch do
    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    case :httpc.request(:get, {@url, []},
           [ssl: ssl, timeout: 5_000, connect_timeout: 5_000, autoredirect: false],
           body_format: :binary
         ) do
      {:ok, {{_, 200, _}, _, body}} -> {:ok, body}
      _ -> {:error, :refresh_failed}
    end
  end
end
