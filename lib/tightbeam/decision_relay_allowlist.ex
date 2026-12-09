defmodule Tightbeam.DecisionRelayAllowlist do
  @moduledoc """
  Process names allowed to pass on an owner's exact choice for a
  coordinator-hold decision request.

  The list is empty by default. `TIGHTBEAM_DECISION_RELAY_PROCESSES` names
  programs explicitly. Enabling the bundled relay (`:decision_request_relay_enabled`)
  allows the bundled program `decision-request-relay` and nothing else.
  """

  alias Tightbeam.FeatureFlags

  @bundled "decision-request-relay"

  @doc "The bundled relay's process name."
  def bundled, do: @bundled

  @doc "Whether the named process may pass on a coordinator-hold choice."
  def allowed?(name) when is_binary(name) do
    name in configured() or
      (name == @bundled and
         Application.get_env(:tightbeam, :decision_request_relay_enabled, false) == true)
  end

  def allowed?(_name), do: false

  defp configured do
    case FeatureFlags.read(:decision_relay_processes) do
      value when is_binary(value) ->
        value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

      _ ->
        []
    end
  end
end
