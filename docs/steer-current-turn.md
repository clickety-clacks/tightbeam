# Steer Current Turn

Steering adds a user message to the turn a session is already running. The
harness takes the message in at its next step and the same turn carries on with
it. Nothing is stopped, queued or sent as a new prompt. An ordinary post sent
while a turn runs still waits for that turn to end, as before.

The feature is off by default. Start the gateway with
`TIGHTBEAM_STEER_CURRENT_TURN=true` to use it (see the
[feature-flag register](feature-flags.md)).

## Which harnesses can steer

ACP v1 defines no steering. Zed, the ACP reference client, queues a message
sent during a turn or cancels the turn first. Three adapters Tightbeam pins ship
the same pre-standard extension, `_session/steering`, and advertise it as
`_meta.steering.supported` in their `initialize` reply. Each adapter process
reports its own support: the harness plugin reads that adapter's `initialize`
reply through `live_steering/1` in `Tightbeam.Harness`.

| Harness | Pinned adapter | Steering | Evidence |
|---|---|---|---|
| Claude | claude-agent-acp 0.120.1 | Supported | `v1/steering.js` registers `_session/steering`; `v1/acp-agent.js` advertises `_meta.steering.supported` and pushes the message into Claude Code's streaming input, taken in at the running turn's next tool boundary. The running `session/prompt` stays open and settles when the steered turn ends. Upstream PR #885 (v0.61.0), idle fallback #919, tool-boundary delivery #1809 (0.117.0). |
| Codex | codex-acp 2.18.0 | Supported | `CodexAcpServer.ts` advertises `_meta.steering` and forwards the request to codex app-server `turn/steer` with the running turn as `expectedTurnId` (`CodexAcpClient.ts`). Codex refuses a steer for an ended or different turn and never starts a turn from it (openai/codex `rust-v0.180.0`, `turn_processor.rs`). The adapter documents the extension in `docs/steering.md`. Codex must run a binary with `turn/steer`, which the adapter targets at `@openai/codex` 0.180.0. |
| Pi | pi-acp 0.0.36 | Supported | `dist/index.js` advertises `_meta.steering.supported` and forwards the message to pi's `steer` RPC, delivered after the running turn's current tool calls (pi-acp README, "Steering"). |
| OpenCode | `opencode acp` 1.19.6 | Unsupported | No steering request or capability. A second `session/prompt` joins the running loop (`session/prompt.ts`, `effect/runner.ts`) but answers only when the loop is idle, so acceptance cannot be known, and it starts a new turn if it arrives after the loop ended. |
| Antigravity | `agy acp` 1.5.22 | Unsupported | Antigravity's ACP page says a prompt sent mid-turn steers that turn. agy is closed source and documents no acceptance reply or idle guard, so an injection cannot be told from a new turn. |
| Cursor | `cursor-agent acp` 2026.12.23-045d656 | Unsupported | No public or captured evidence of steering through its ACP server. |

The evidence is the pinned packages' source, read at those exact versions.
Steering through a supported adapter has not yet run against a live provider.

## How a steer reaches the harness

Every request carries `_meta.steering.idleBehavior: "promptRequired"`. Without
it, an adapter that finds no running turn starts a turn of its own that no
ledger row owns; with it, the adapter answers `promptRequired` and changes
nothing.

The gateway checks that the requested turn is the session's running turn. The
adapter then checks, in its own process, that its in-flight prompt for the
harness session was dispatched for that same turn and is not being cancelled,
and writes the steering request to the transport before it handles anything
else. A later prompt for that session is therefore always written after the
steer, and a steer that reaches the harness after the turn ended finds no
running turn.

Claude and Codex do not echo a steered message back over ACP v1, so the gateway
records it in the transcript itself, once, after the adapter answers
`injected`.

## Client contract

### Capability and live state

`GET /api/session-status?sessionKey=<key>` adds two fields:

- `capabilities.steerCurrentRun`: `{"supported": true}`, or
  `{"supported": false, "reason": "..."}` when the flag is off, the harness is
  not enabled, or the session's running adapter did not advertise steering.
  A gateway without this feature omits the field; treat that as unsupported.
- `run.turnSeq`: the sequence of the turn now running, or `null`.

Firehose carries the change as usual: `turn.started` and `turn.ended` for the
running turn, and `message.created` for a steered message.

### Steering

`POST /api/session-control` with:

```json
{
  "sessionKey": "<key>",
  "action": "steer_current_run",
  "turnSeq": 42,
  "text": "Use the staging database instead.",
  "deviceId": "<device>",
  "clientMessageId": "<client message id>"
}
```

The reply uses the session-control envelope (`ok`, `sessionKey`, `action`,
`status`, and on refusal `code` and `message`):

| Outcome | `ok` | `code` | Meaning |
|---|---|---|---|
| Accepted | `true` | — | The running adapter answered that it injected the message. Carries `turnSeq` and the transcript `messageId`. |
| Replay | `true` | — | The same `deviceId` and `clientMessageId` were steered before. Returns that outcome with `replayed: true`; nothing is sent again. |
| Not enabled or not supported | `false` | `steer_unsupported` | The flag is off, or the running adapter cannot steer. Nothing was sent. |
| Turn not running | `false` | `turn_not_current` | `turnSeq` is not the running turn, the turn ended first, or the adapter found no running turn. Nothing was delivered. |
| Refused | `false` | `steer_failed` | The adapter or provider refused the request. Nothing was delivered. A `diagnostic` names the reply. |
| Unknown | `false` | `steer_unconfirmed` | The request was sent but no definite answer came back, for example because the adapter exited. It may have been delivered: do not send it again automatically. |
| Not recorded | `false` | `steer_unrecorded` | The harness accepted the message but its transcript record failed. |
| Invalid | `false` | `invalid_message` | `turnSeq`, `text`, `deviceId` or `clientMessageId` is missing, or the IDs already name a message that was not steered. |

A refusal never stops the turn, queues the message or sends it as a new prompt.

### Transcript

A steered message is an ordinary `role: "user"` message with the sender,
`deviceId` and `clientMessageId` of the request. Its `turnSeq` is the turn it
joined, read through the `steered_messages` link table, in transcript reads and
in its `message.created` notice. The harness receives the text with the same
`[from ...]` line as a post.
