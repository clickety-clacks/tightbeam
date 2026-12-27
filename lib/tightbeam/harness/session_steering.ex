defmodule Tightbeam.Harness.SessionSteering do
  @moduledoc """
  The pre-standard ACP `_session/steering` extension: a client request that adds
  a user message to the turn an adapter is already running, so that same turn
  carries on with it.

  ACP v1 defines no steering. Three adapters Tightbeam pins ship this same
  extension and advertise it as `_meta.steering.supported` in their
  `initialize` reply: claude-agent-acp 0.120.1, codex-acp 2.18.0 (forwarded to
  codex app-server `turn/steer` with the running turn as `expectedTurnId`) and
  pi-acp 0.0.36 (forwarded to pi's `steer` RPC). A harness plugin that speaks it
  answers `live_steering/1` with `negotiate/1`; the adapter keeps the answer for
  the life of that process.

  Every request carries `idleBehavior: "promptRequired"`. Without it an adapter
  that finds no running turn starts a detached turn of its own, outside the
  ledger; with it the adapter answers `promptRequired` and changes nothing.
  """

  @method "_session/steering"

  @doc "Whether the adapter's `initialize` reply advertises the extension."
  @spec negotiate(map()) :: {:supported, module()} | {:unsupported, String.t()}
  def negotiate(%{"_meta" => %{"steering" => %{"supported" => true}}}),
    do: {:supported, __MODULE__}

  def negotiate(_initialize),
    do: {:unsupported, "the running adapter does not advertise _session/steering"}

  @doc "The JSON-RPC method and params that steer `session_id` with `prompt` content blocks."
  @spec request(String.t(), [map()]) :: {String.t(), map()}
  def request(session_id, prompt) when is_binary(session_id) and is_list(prompt) do
    {@method,
     %{
       sessionId: session_id,
       prompt: prompt,
       _meta: %{steering: %{idleBehavior: "promptRequired"}}
     }}
  end

  @doc """
  Classify the adapter's answer.

  `:injected` is the only acceptance. `:no_running_turn` means the adapter found
  no turn to join and consumed nothing. `{:failed, detail}` is a definite
  refusal: nothing was delivered. `{:unconfirmed, detail}` means the request
  may have reached the harness and no definite answer came back.
  """
  @spec outcome({:ok, term()} | {:error, term()}) ::
          :injected | :no_running_turn | {:failed, term()} | {:unconfirmed, term()}
  def outcome({:ok, %{"outcome" => "injected"}}), do: :injected
  def outcome({:ok, %{"outcome" => "promptRequired"}}), do: :no_running_turn
  def outcome({:ok, %{"outcome" => "failed"} = reply}), do: {:failed, reply}

  # promptRequired was requested, so any other answer (startedNewTurn included)
  # is not an injection into the running turn, and may still have delivered it.
  def outcome({:ok, reply}), do: {:unconfirmed, {:unexpected_steering_reply, reply}}

  # A JSON-RPC error object is the adapter refusing the request.
  def outcome({:error, %{"code" => _} = error}), do: {:failed, error}
  def outcome({:error, other}), do: {:unconfirmed, other}
end
