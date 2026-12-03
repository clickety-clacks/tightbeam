defmodule Tightbeam.Harness.Route do
  @moduledoc false

  alias Tightbeam.{Harness, Model, ModelCatalog}

  # Discovery is advisory for model availability. When an exact entry exists,
  # its credential owner must belong to the selected adapter.
  def resolve(harness, host, model, target, retained_provider \\ nil) do
    case Harness.enabled_module(harness) do
      nil ->
        {:error, %{code: "unknown_harness", message: "the selected harness is not enabled"}}

      module ->
        providers = Harness.credential_providers(module, model)

        {provider, evidence} =
          case catalog_entry(host, module.wire_name(), model) do
            {nil, _health} -> {fallback_provider(module, providers, retained_provider), target}
            {entry, _health} -> {Map.get(entry, :provider), :catalog}
          end

        with credential_provider when not is_nil(credential_provider) <-
               Enum.find(providers, &(&1 == provider or Atom.to_string(&1) == provider)),
             {:ok, credential_names} <-
               Harness.route_credential_names(module, model, credential_provider, evidence) do
          {:ok,
           %{
             harness: module.wire_name(),
             harness_id: module.id(),
             provider: Atom.to_string(credential_provider),
             credential_provider: credential_provider,
             credential_names: credential_names
           }}
        else
          _ -> invalid_provider(module.wire_name())
        end
    end
  end

  # A queued choice or a host move already carries provider evidence. Compare it
  # to any exact catalog entry. During an inventory gap retain a supported pair.
  def validate(harness, host, model, provider, target) do
    with {:ok, route} <- resolve(harness, host, model, target, provider) do
      verify_provider(route, provider)
    end
  end

  # Main and Tour Guide seeding. Without registry routes the seed records the
  # configured harness and its derived provider without a route check.
  def seed(defaults, host) do
    if Tightbeam.FeatureFlags.registry_routes?() do
      from_defaults(defaults, host)
    else
      provider = Map.fetch!(defaults, :provider)
      provider = if is_function(provider, 0), do: provider.(), else: provider

      {:ok,
       %{harness: defaults |> Map.fetch!(:harness) |> to_string(), provider: to_string(provider)}}
    end
  end

  def from_defaults(%{harness: harness, model: model} = defaults, host) do
    with {:ok, route} <- resolve(harness, host, model, fn -> local_target(defaults) end) do
      case Map.fetch(defaults, :provider) do
        {:ok, provider} when is_function(provider, 0) -> verify_provider(route, provider.())
        {:ok, provider} -> verify_provider(route, provider)
        :error -> {:ok, route}
      end
    end
  end

  defp local_target(%{base_dir: base_dir}) when is_binary(base_dir),
    do: {:ok, %{host_config: %{ssh: nil, base_dir: base_dir}}}

  defp local_target(_defaults), do: {:error, :unknown_host}

  defp verify_provider(route, provider) do
    if provider in [route.provider, route.credential_provider],
      do: {:ok, route},
      else: invalid_provider(route.harness)
  end

  defp catalog_entry(host, harness, %Model{} = model),
    do: ModelCatalog.entry(host, harness, model)

  defp catalog_entry(_host, _harness, _model), do: {nil, :unavailable}

  # In a catalog gap a retained provider is the claim to validate.
  defp fallback_provider(_module, _providers, retained) when not is_nil(retained), do: retained

  defp fallback_provider(_module, [provider], nil), do: provider
  defp fallback_provider(module, _providers, nil), do: module.credential_provider()

  defp invalid_provider(harness) do
    {:error,
     %{
       code: "invalid_provider",
       message: "the selected credential provider does not match the #{harness} route"
     }}
  end
end
