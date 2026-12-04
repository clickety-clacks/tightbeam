defmodule Tightbeam.KnownModels.Lookup do
  @moduledoc false

  alias Tightbeam.Model

  # These settings are read from the application config populated by the
  # startup flag registry. An unset or false value leaves metadata disabled.
  def enabled?, do: Application.get_env(:tightbeam, :known_models) == true

  def refresh_enabled? do
    enabled?() and Application.get_env(:tightbeam, :known_models_refresh) == true
  end

  @doc "Read advisory fields without calling the refresh worker or provider."
  def lookup(harness, %Model{} = model), do: lookup(harness, Model.to_ref(model))

  def lookup(harness, model_id) when is_binary(harness) and is_binary(model_id) do
    if enabled?() do
      refreshed = if refresh_enabled?(), do: read(:refreshed), else: %{}
      get_in(refreshed, [harness, model_id]) || get_in(read(:shipped), [harness, model_id])
    end
  end

  def lookup(harness, %Model{} = model, health) do
    if retired_subscription?(harness, health) do
      shipped = :persistent_term.get({__MODULE__, :shipped}, :not_loaded)

      catalog =
        if shipped == :not_loaded do
          catalog = Tightbeam.KnownModels.shipped_catalog()
          put(:shipped, catalog)
          catalog
        else
          shipped
        end

      get_in(catalog, [harness, Model.to_ref(model)])
    else
      lookup(harness, model)
    end
  end

  def retired_subscription?(harness, health) do
    harness == Tightbeam.Harness.Claude.wire_name() and
      health == {:unavailable, :subscription_catalog_unavailable}
  end

  def put(source, catalog), do: :persistent_term.put({__MODULE__, source}, catalog)

  defp read(source), do: :persistent_term.get({__MODULE__, source}, %{})
end
