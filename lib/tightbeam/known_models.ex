defmodule Tightbeam.KnownModels do
  @moduledoc """
  Advisory metadata for an exact harness and model reference. Eligibility and
  runtime observations remain with the existing provider and adapter paths.
  """
  use GenServer

  alias Tightbeam.{FeatureFlags, Model}

  @asset "priv/known-models-v1.json"
  @max_bytes 1_048_576
  @refresh_interval :timer.hours(24)
  @url ~c"https://tightbeam.ing/known-models/v1.json"

  @doc "Read advisory fields without calling the refresh worker or provider."
  def lookup(harness, %Model{} = model), do: lookup(harness, Model.to_ref(model))

  def lookup(harness, model_id) when is_binary(harness) and is_binary(model_id) do
    if FeatureFlags.known_models?() do
      refreshed = if refresh_enabled?(), do: :persistent_term.get(__MODULE__, %{}), else: %{}
      shipped = :persistent_term.get({__MODULE__, :shipped}, %{})
      get_in(refreshed, [harness, model_id]) || get_in(shipped, [harness, model_id])
    end
  end

  def refresh_enabled? do
    FeatureFlags.known_models?() and
      Application.get_env(:tightbeam, :known_models_refresh, false) == true
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    path = Path.join(Keyword.fetch!(opts, :base_dir), "known-models-v1.cache.json")
    fetch = Keyword.get(opts, :fetch, &fetch/0)
    :persistent_term.put({__MODULE__, :shipped}, load_catalog(asset_path()))
    {:ok, {path, fetch}, {:continue, :load_cache}}
  end

  @impl true
  def handle_continue(:load_cache, {path, _fetch} = state) do
    catalog = if refresh_enabled?(), do: load_catalog(path), else: %{}
    :persistent_term.put(__MODULE__, catalog)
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
    destination = asset_path()
    bytes = File.read!(input || destination)
    {:ok, _catalog} = decode(bytes)
    if input, do: File.write!(destination, bytes)
    Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  end

  defp asset_path, do: Application.app_dir(:tightbeam, @asset)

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

    :persistent_term.put(__MODULE__, catalog)
    Process.send_after(self(), :refresh, @refresh_interval)
    {:noreply, state}
  end

  defp fetch_catalog(fetch) do
    fetch.()
  catch
    :error, {:failed_load_cacerts, _reason} -> {:error, :refresh_failed}
  end

  @doc false
  def decode(bytes) when is_binary(bytes) and byte_size(bytes) <= @max_bytes do
    with {:ok, %{"version" => 1, "harnesses" => rows}} when is_map(rows) <- JSON.decode(bytes),
         true <- Enum.all?(rows, &valid_harness?/1) do
      {:ok, rows}
    else
      _ -> {:error, :invalid_catalog}
    end
  end

  def decode(_bytes), do: {:error, :invalid_catalog}

  defp valid_harness?({harness, entries}) when is_map(entries) do
    Enum.any?(Tightbeam.Harness.known(), &(&1.wire_name() == harness)) and
      Enum.all?(entries, fn {id, entry} -> id != "" and valid_entry?(entry) end)
  end

  defp valid_harness?(_row), do: false

  defp valid_entry?(%{"max_input_tokens" => limit, "efforts" => efforts}) do
    (is_nil(limit) or (is_integer(limit) and limit > 0)) and
      (is_nil(efforts) or
         (is_list(efforts) and Enum.all?(efforts, &(is_binary(&1) and &1 != "")) and
            Enum.uniq(efforts) == efforts))
  end

  defp valid_entry?(_entry), do: false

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
