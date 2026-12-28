# Steer Current Turn

Steering adds a user message to the turn a session is already running. The
harness takes the message in at its next step and the same turn carries on with
it. Nothing is stopped, queued or sent as a new prompt. An ordinary post sent
while a turn runs still waits for that turn to end, as before.

The session's running adapter decides whether it is available: status
advertises it when that adapter negotiated steering, and a session whose
adapter did not answers `steer_unsupported`.

## Which harnesses can steer

ACP v1 defines no steering. Zed, the ACP reference client, queues a message
sent during a turn or cancels the turn first. Three adapters Tightbeam pins ship
the same pre-standard extension, `_session/steering`, and advertise it as
`_meta.steering.supported` in their `initialize` reply. Each adapter process
reports its own support: the harness plugin reads that adapter's `initialize`
reply through `live_steering/1` in `Tightbeam.Harness`. Advertising the
extension is not enough: a harness steers only where an `injected` answer
proves the message joined the running turn: Codex, and Claude through Tightbeam's pinned turn-end guard.

| Harness | Pinned adapter | Steering | Evidence |
|---|---|---|---|
| Claude | claude-agent-acp 0.120.1 with Tightbeam's turn-end guard | Supported | `v1/steering.js` registers `_session/steering` and pushes the message into Claude Code's streaming input for the running turn. Unpatched, the steer joins any queued turn that is not yet `settled` (`v1/acp-agent.js:1984`), including one whose outcome is already fixed while `settleActive` awaits tool-call closing and the file-change report (`:3062-3137`) or `failActiveWithSessionFailure` awaits the compaction interrupt (`:3193-3225`). The ordinary end-of-turn decision (`settleOrDefer`) checks for an open steer synchronously, so a steer that arrives before it extends the turn. Tightbeam's pinned patch (`Tightbeam.Harness.ClaudeFoldedPrompt`) closes the turn to steering at both function entries and while a cancel is pending, so a later steer answers `promptRequired` and nothing is pushed. The patch marks `initialize` with `_meta.steering["tightbeam.dev/turnEndGuard"]`, and Claude reports steering only from an adapter carrying that mark. |
| Codex | codex-acp 2.18.0 | Supported | `CodexAcpServer.ts` advertises `_meta.steering` and forwards the request to codex app-server `turn/steer` with the running turn as `expectedTurnId` (`CodexAcpClient.ts`). Codex refuses a steer for an ended or different turn and never starts a turn from it (openai/codex `rust-v0.180.0`, `turn_processor.rs`). The adapter documents the extension in `docs/steering.md`. Codex must run a binary with `turn/steer`. Tightbeam runs the `@openai/codex` that codex-acp 2.18.0 installs (`^0.180.0`) unless `CODEX_PATH` pins another; the adapter advertises steering whichever binary it runs, so a binary without `turn/steer` answers every steer `failed`, which the gateway reports as `steer_delivery_uncertain`. |
| Pi | pi-acp 0.0.36 | Unsupported | The adapter advertises `_session/steering`, but decides a turn is running from its own `pendingTurn` flag (`dist/index.js:1025-1029`). The flag stays set after pi marks the run inactive and before `agent_settled` arrives. pi's `steer` RPC queues without checking for an active run, so the adapter answers `injected` (`:2717-2722`) for a message pi then delivers with the next prompt. |
| OpenCode | `opencode acp` 1.19.6 | Unsupported | No steering request or capability. A second `session/prompt` joins the running loop (`session/prompt.ts`, `effect/runner.ts`) but answers only when the loop is idle, so acceptance cannot be known, and it starts a new turn if it arrives after the loop ended. |
| Antigravity | `agy acp` 1.5.22 | Unsupported | Antigravity's ACP page says a prompt sent mid-turn steers that turn. agy is closed source and documents no acceptance reply or idle guard, so an injection cannot be told from a new turn. |
| Cursor | `cursor-agent acp` 2026.12.23-045d656 | Unsupported | No public or captured evidence of steering through its ACP server. |

The evidence is the pinned packages' source, read at those exact versions.
The Claude turn-end guard is argued from the pinned source. The end-to-end journey exercises it on the scripted Claude leg (the real Claude Code CLI and the patched adapter, with a scripted model), including a steer sent at the turn's last step. Steering has not yet run against a live Anthropic or OpenAI model.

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

- `capabilities.steerCurrentRun`: `{"supported": true, "attachmentsSupported":
  true}`, or `{"supported": false, "attachmentsSupported": false, "reason":
  "..."}` when the harness is not enabled, no adapter is running, or the
  session's running adapter did not advertise steering. A gateway without this feature
  omits the field; treat an omitted field as unavailable.
- `run.turnSeq`: the sequence of the turn now running, or `null`.

The `_session/steering` request takes the same ACP content blocks as
`session/prompt`, and each supported adapter converts them with its prompt
conversion: `promptToClaude` (claude-agent-acp `v1/steering.js`) and
`buildPromptItems` into `turn/steer` input (codex-acp `CodexAcpClient.ts`). A
steer therefore carries the full message, and `attachmentsSupported` is true
wherever `supported` is.

Firehose carries the change as usual: `turn.started` and `turn.ended` for the
running turn, and `message.created` for a steered message.

### Steering

`POST /api/session-control` with:

```json
{
  "sessionKey": "<key>",
  "action": "steer_current_run",
  "turnSeq": 42,
  "content": "Use the staging database instead.",
  "deviceId": "<device>",
  "clientMessageId": "<client message id>",
  "attachments": [{"assetId": "...", "filename": "...", "mimeType": "...", "size": 1}],
  "submitter": {"identity": "...", "displayName": "..."}
}
```

The caller is a device signed in as the session's owner or an administrator,
or Chat's server using the provisioned operator token with `"asUser"` in the
body naming the signed-in user, as it does for session status. The same
owner-or-administrator rule applies to that user. The operator token reaches
only `steer_current_run`; other session controls still need a device token.

`attachments` and `submitter` are optional, and `content` may be empty when
there are attachments. They are read and checked as for an ordinary post:
attachment references are validated the same way (including
`attachment_over_limit` with `maxDeliverableAttachmentBytes` and
`offendingAssetIds`), images ride as image blocks, other files are staged and
labelled, and the harness receives the same `[from ...]` sender line.

A malformed request (no positive `turnSeq`, no content and no attachments, a
missing `deviceId` or `clientMessageId`) answers HTTP 400 `invalid_message`, as
other session-control validation does. Otherwise the reply uses the
session-control envelope (`ok`, `sessionKey`, `action`, `status`, and on
refusal `code` and `message`):

| Outcome | `ok` | `code` | Meaning |
|---|---|---|---|
| Accepted | `true` | — | The running adapter answered that it injected the message. Carries `turnSeq`, the transcript `messageId`, `deviceId` and `clientMessageId`. |
| Replay | `true` | — | The same `deviceId` and `clientMessageId` were accepted before for the same turn, content, attachments, submitter and sender. Returns that receipt with `replayed: true`; nothing is sent again. |
| Conflict | `false` | `client_message_conflict` | The IDs already name a different steer, or an ordinary post (recorded or queued). Nothing was sent. |
| Not supported | `false` | `steer_unsupported` | The running adapter cannot steer. Nothing was sent. |
| Attachments not carried | `false` | `steer_attachments_unsupported` | The message has attachments and the running adapter cannot carry them. Nothing was sent; the text is not sent alone. |
| Turn ended | `false` | `steer_turn_ended` | `turnSeq` is not the running turn, the turn ended first, or the adapter answered `promptRequired` (no running turn). Nothing was delivered. |
| Refused | `false` | `steer_rejected` | The request was never written to the adapter, or the adapter refused it while validating it (JSON-RPC invalid request, method not found or invalid params). Nothing was delivered. A `diagnostic` names the reply. |
| Uncertain | `false` | `steer_delivery_uncertain` | The message may have been delivered and is not in the transcript. Either the request was written and no definite answer came back (the adapter or its connection died, or it answered anything other than `injected` or `promptRequired`; pi-acp 0.0.36 and codex-acp 2.18.0 answer `outcome: "failed"` for any exception after dispatch), or the adapter injected it and the transcript record failed. Nothing is queued or sent as a new prompt. |

A refusal never stops the turn, queues the message or sends it as a new prompt.

### Retrying with the same IDs

Each steer is reserved under its session, `deviceId` and `clientMessageId`
before the adapter is asked anything, in the `steer_requests` table. A retry
with the same IDs never reaches the harness again:

- After an acceptance, it returns the original receipt with `replayed: true`.
- After an injection whose transcript record failed, it writes the record and
  returns the receipt with `replayed: true`.
- While the first outcome is uncertain, it answers `steer_delivery_uncertain`
  again. To send the message anyway, use a new `clientMessageId`.
- After a definite refusal (`steer_turn_ended`, `steer_rejected`,
  `steer_unsupported`), the reservation is released and the same IDs may be
  used again.
- With different content, attachments, submitter, sender or turn, it answers
  `client_message_conflict`.

An ordinary post that reuses a steer's IDs is refused as a conflict in the same
transaction that would record it, and a steer that reuses a post's IDs answers
`client_message_conflict`.

### Command line

`tightbeam steer --session <key> --turn <turnSeq> --text <message>` sends a
text-only steer through the same gateway path. `--device-id` and
`--client-message-id` make a retry idempotent; without them each call is a new
message. The caller must own the session or be an administrator, the same reach
as the session-control route.

### Transcript

A steered message is an ordinary `role: "user"` message with the sender,
submitter, attachments, `deviceId` and `clientMessageId` of the request, and
the `messageId` the receipt returned. Its `turnSeq` is the turn it joined, read
through the `steer_requests` table, in transcript reads and in its
`message.created` notice (`op: "upsert"`). The message, its link and its
Firehose notice are written in one ledger transaction, only after the adapter
answered `injected`. It does not become the turn's initiating message.
