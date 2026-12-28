defmodule Tightbeam.Harness.SessionSteering do
  @moduledoc """
  The pre-standard ACP `_session/steering` extension: a client request that adds
  a user message to the turn an adapter is already running, so that same turn
  carries on with it.

  ACP v1 defines no steering. claude-agent-acp 0.120.1, codex-acp 2.18.0 and
  pi-acp 0.0.36 all ship this extension and advertise it as
  `_meta.steering.supported` in their `initialize` reply. codex-acp's `injected`
  proves the message joined the running turn: it forwards to codex app-server
  `turn/steer` with the running turn as `expectedTurnId`. claude-agent-acp's
  does once Tightbeam's pinned turn-end guard runs. pi-acp's does not. A harness
  plugin whose adapter proves that answers `live_steering/1` with
  `negotiate/1`; the adapter keeps the answer for the life of that process.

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
  Whether a steer carries the full message an ordinary post does. The
  extension takes the same ACP content blocks as `session/prompt`, so text,
  inline images and the labels of staged files ride unchanged.
  """
  @spec attachments_supported?() :: boolean()
  def attachments_supported?, do: true

  @doc """
  Classify the adapter's answer.

  `:injected` is the only acceptance. `:no_running_turn` means the adapter found
  no turn to join and consumed nothing. `{:failed, detail}` is a definite
  refusal before execution: nothing was delivered. `{:unconfirmed, detail}`
  means the request may have reached the harness and no definite answer came
  back.

  A bare `outcome: "failed"` is not a refusal: pi-acp 0.0.36 and codex-acp
  2.18.0 answer it for every exception after dispatch, including a lost
  downstream RPC. Only JSON-RPC errors the ACP SDK raises while validating the
  request (method not found, invalid request, invalid params) are definite.
  """
  @spec outcome({:ok, term()} | {:error, term()}) ::
          :injected | :no_running_turn | {:failed, term()} | {:unconfirmed, term()}
  def outcome({:ok, %{"outcome" => "injected"}}), do: :injected
  def outcome({:ok, %{"outcome" => "promptRequired"}}), do: :no_running_turn

  # promptRequired was requested, so any other answer (failed and
  # startedNewTurn included) may still have delivered the message.
  def outcome({:ok, reply}), do: {:unconfirmed, {:steering_reply, reply}}

  def outcome({:error, %{"code" => code} = error}) when code in [-32_601, -32_600, -32_602],
    do: {:failed, error}

  def outcome({:error, other}), do: {:unconfirmed, other}
end
