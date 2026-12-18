defmodule Tightbeam.Wire.Payloads do
  @moduledoc """
  The stream (session catalog entry) payload the REST catalog and session
  results return, and the normative conventions clients render streams and
  transcript messages from. Payloads are maps with STRING keys ready for JSON
  encoding — the wire contract is camelCase (sessionKey, …).

  PROVENANCE CONVENTION (normative — clients render from these fields,
  never from text parsing; the bible's §wakes origin-class set is the
  source of truth):
  - Origin classes are a CLOSED set: `user:<id>` (human), `agent:<handle>`
    (session), `process:<name>` (automation — cron/CI/webhooks), plus the
    substrate-reserved `remedy:<statute>` a rail remedy dispatches under.
  - A stream carries `startedBy` (user | agent | substrate) — the origin's
    class already collapsed for rendering, TOTAL, classified in
    `Tightbeam.Origin`. `origin` stays beside it as the detailed provenance;
    clients render from `startedBy` and never parse the origin string.
  - A message may carry optional `messageType`: assistant | substrate |
    marker | agent. The value is OPEN for additive compatibility. A missing
    or unknown value means assistant to a client.
  - Older rows omit `messageType`. Their role and sender provenance remain
    intact so an unchanged OpenClaw client decodes the stream exactly as before.
  - Wake-delivered messages carry a first-line `[from <origin>]` stamp in
    BOTH stored content and the model prompt — one string, three
    audiences: readable text in any client, a rendering cue in aware ones
    (strip the first line and show a chip ONLY when it matches the
    `sender` field — the cross-check is the anti-forgery), and the model's
    return address. Only the first line is provenance; any `[from ...]`
    deeper in a body is quoted text.

  MARKER MESSAGES (normative): structural boundaries carry
  `messageType=marker` plus a `marker` object with exactly `kind`, `from`,
  and `to`. Current kinds are harness-switch, model-retune, session-restart,
  and context-compacted. Writers supply those facts; `Tightbeam.Projection` owns
  each readable content template. Never infer a marker from content. Ordinary
  Tightbeam notices, including turn failures and adapter state, carry
  `messageType=substrate` and remain readable records rather than boundaries.

  Markers carry `attentionTier` like any other message. The substrate elects
  it the way an agent elects its reply's, over the SAME vocabulary, and -1
  (low) is the tier for ambient information a client is expected to hide by
  default. A client that hides low-attention messages must still replay and
  store them: elevation is a new, higher-attention message referencing the
  event, so the hidden record is what the elevated one refers back to.
  """

  @type payload :: %{optional(String.t()) => term()}

  @doc "Stream (session catalog entry) payload from an Org.session."
  @spec stream_session(Tightbeam.Org.session()) :: payload()
  def stream_session(s) do
    Map.merge(
      %{
        "sessionKey" => Map.fetch!(s, :session_key),
        "displayName" => Map.fetch!(s, :display_name),
        "kind" => Map.fetch!(s, :kind),
        "orderIndex" => Map.fetch!(s, :order_index),
        "isBuiltIn" => Map.fetch!(s, :is_built_in),
        "createdAt" => Map.fetch!(s, :created_at),
        "updatedAt" => Map.fetch!(s, :updated_at),
        "adopted" => Map.fetch!(s, :adopted),
        "startedBy" => Tightbeam.Origin.started_by(s[:origin]),
        "topologyParent" => s[:topology_parent]
      },
      for(
        {key, value} <- [{"origin", s[:origin]}, {"spawnedBy", s[:spawned_by]}],
        not is_nil(value),
        into: %{},
        do: {key, value}
      )
    )
  end
end
