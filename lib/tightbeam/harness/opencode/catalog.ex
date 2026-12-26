defmodule Tightbeam.Harness.OpenCode.Catalog do
  @moduledoc """
  OpenCode's own model list, for the providers it has an API key for.

  A model keeps OpenCode's `provider/model` name, and its efforts are the
  variants OpenCode offers for it.
  """

  alias Tightbeam.{Homes, Placement}
  alias Tightbeam.Harness.OpenCode
  alias Tightbeam.Harness.OpenCode.Launcher
  alias Tightbeam.Harness.Support

  def fetch(state) do
    host_name = Map.get(state, :host_name) || Placement.local_host_name()

    target =
      state
      |> Map.put(:host_name, host_name)
      |> Map.put(:sh, Map.get(state.options, :sh, &Support.system_cmd_out/1))

    home = Homes.home_path(state.host_config.base_dir, host_name, OpenCode.id())

    with {:ok, answer} <- Launcher.catalog(target, home) do
      case entries(answer) do
        [_ | _] = entries -> {:ok, entries}
        [] -> {:error, empty_reason(answer)}
      end
    end
  end

  defp entries(%{"models" => models}) when is_list(models) do
    for %{"provider" => provider, "id" => id, "tools" => true, "status" => status} = model <-
          models,
        status != "deprecated" do
      entry(provider, id, model)
    end
    |> Enum.sort_by(& &1.family)
  end

  defp entries(_answer), do: []

  defp entry(provider, id, model) do
    efforts = model["variants"] || []
    name = model["name"] || id

    %{
      family: provider <> "/" <> id,
      context: nil,
      display_name: name,
      name: name,
      efforts: efforts,
      max_input_tokens: get_in(model, ["limit", "context"]),
      capabilities: %{
        "input" => model["input"] || [],
        "max_output_tokens" => get_in(model, ["limit", "output"]),
        "supported_reasoning_levels" => Enum.map(efforts, &%{"effort" => &1}),
        "tool_use" => true
      },
      provider: Map.get(Launcher.providers(), provider, :local_openai)
    }
  end

  # The only provider there is can be the reason nothing is listed.
  defp empty_reason(%{"errors" => errors}) when map_size(errors) == 1 do
    [{name, %{"status" => status, "message" => message}}] = Map.to_list(errors)

    reason = if status, do: {:http_status, status, message}, else: {:unreachable, message}

    {:catalog_provider_failed, :local_openai,
     {:local_openai_catalog_failed, Launcher.local_name(name), reason}}
  end

  defp empty_reason(%{"errors" => errors}) when map_size(errors) > 1,
    do: {:no_opencode_catalog, errors}

  defp empty_reason(%{"providers" => []}), do: {:needs_onboarding, :missing}
  defp empty_reason(_answer), do: :malformed_catalog
end
