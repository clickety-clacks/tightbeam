defmodule Tightbeam.KnownModels.Lookup do
  @moduledoc false

  alias Tightbeam.Model

  @max_bytes 1_048_576

  def refresh_enabled? do
    Application.get_env(:tightbeam, :known_models_refresh) == true
  end

  @doc "Read advisory fields without calling the refresh worker or provider."
  def lookup(harness, %Model{} = model), do: lookup(harness, Model.to_ref(model))

  def lookup(harness, model_id) when is_binary(harness) and is_binary(model_id) do
    refreshed = if refresh_enabled?(), do: read(:refreshed), else: %{}
    get_in(refreshed, [harness, model_id]) || get_in(read(:shipped), [harness, model_id])
  end

  @doc """
  Advisory rows for a harness as `{id, metadata}` pairs sorted by id. A
  refreshed row replaces the shipped row with the same id. Used to show a model
  list where the host's live catalog has none; it never gates a request.
  """
  def entries(harness) when is_binary(harness) do
    refreshed = if refresh_enabled?(), do: read(:refreshed), else: %{}

    shipped()
    |> Map.get(harness, %{})
    |> Map.merge(Map.get(refreshed, harness, %{}))
    |> Enum.sort_by(&elem(&1, 0))
  end

  def bundled(harness, %Model{} = model) do
    get_in(shipped(), [harness, Model.to_ref(model)])
  end

  # The shipped asset, read once on first use when the refresh worker has not
  # loaded it yet.
  defp shipped do
    case :persistent_term.get({__MODULE__, :shipped}, :not_loaded) do
      :not_loaded ->
        with {:ok, bytes} <- File.read(asset_path()),
             {:ok, rows} <- decode(bytes) do
          put(:shipped, rows)
          rows
        else
          _ -> %{}
        end

      shipped ->
        shipped
    end
  end

  def asset_path, do: Application.app_dir(:tightbeam, "priv/known-models-v1.json")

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
    is_binary(harness) and harness != "" and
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

  def put(source, catalog), do: :persistent_term.put({__MODULE__, source}, catalog)

  defp read(source), do: :persistent_term.get({__MODULE__, source}, %{})
end
