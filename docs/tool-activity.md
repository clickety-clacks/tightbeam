# Tool activity on turn events

A tool turn event (`tool.started`, `tool.ended`) can carry an `activity`
block: what the harness's ACP adapter reported about that tool call, in that
notification. It answers "what did this tool report?". It is not a
measurement of the process that ran, and no field is read from titles,
command text, output text or other prose.

The gateway writes the block in the same transaction as the turn event and the
tool-call record, from structured fields mapped for the harness's pinned
adapter version. Session, turn and call are the turn event's own
`sessionKey`, `turnSeq` and `toolCallId`, taken from the gateway's routing of
the turn, not from the adapter. Turn events are immutable, so a block never
changes after it is written.

## Shape (version 1)

```json
{
  "v": 1,
  "mapping": "codex-acp@2.18.0/execute",
  "phase": "ended",
  "reportedStatus": "failed",
  "termination": {"kind": "exit", "exitCode": 2},
  "covers": ["reportedStatus", "termination"],
  "omitted": [],
  "observedAt": 1798722430589
}
```

- `mapping`: the adapter, its version and the field map used.
- `phase`: `started` or `ended`, matching the event kind.
- `reportedStatus`: the ACP `status` the adapter sent in this notification
  (`pending`, `in_progress`, `completed`, `failed`), or `null` if it sent none.
- `termination`: `{"kind": "exit", "exitCode": <integer>}` only where the
  mapping reads one and the adapter supplied an integer; otherwise `null`.
- `covers`: the fields this mapping can report for this event. A field not
  listed is not reported by this adapter, so it is unwitnessed.
- `omitted`: fields in `covers` the adapter did not supply this time, or
  supplied with the wrong type. Nothing is coerced.
- `observedAt`: the gateway's receive time, in milliseconds, the same value as
  the tool call's `startedAt` (started) or `endedAt` (ended).

A reader that does not recognise `v` treats the block as unavailable.

## Mapped adapters

| Harness | Adapter | Reported |
| --- | --- | --- |
| Codex | codex-acp 2.18.0 | `status` for every tool; for a tool reported with `kind: "execute"`, the exit code from `_meta.terminal_exit.exit_code` on its terminal update. The adapter always sends `signal: null`, so no signal is reported. |
| Claude | claude-agent-acp 0.120.1 | `status` for every tool, which the adapter derives from the result's `is_error`. No exit code. |

Any other harness or adapter version, including a new pin of one of these,
writes no block until its fields are mapped again. Antigravity records no tool
events. An event without `activity` has no structured adapter evidence; it
never means success.

## Reading it

The block appears on the existing turn-event reads, under the same
permission: `GET /api/sessions/{key}/turn-events` and
`/turn-events/{id}`, and Firehose `tool_call.event_recorded`. The field is
present only on events that carry a block.

A work item plan that selects a tool call's reported outcome is re-evaluated
in the same transaction that commits that call's `tool.ended` event, both when
the adapter's first notification is already terminal and when a started call
ends. Started, buffered and repeated notifications do not re-evaluate plans.

When a turn ends, the gateway records which tool calls were still pending
or in progress. The plan evaluator checks affected calls in the
same transaction, including during cancellation, retirement and restart
recovery. A batch of turns ending together produces one update per affected
work item.

While an assigned turn is queued or running, a call without a `tool.ended`
event can remain `awaiting`. Once the turn ends, that call's result is
`unknown`. The reason is `incomplete` if the snapshot lists the call and
`unavailable` otherwise. Older turns and turns whose snapshot could not be
written have no snapshot. Neither reason establishes how the tool finished.

A matching `tool.ended` event takes precedence, even if it arrives later.
The snapshot stays unchanged and remains internal to the gateway.
Use [an `adapter.tool` expectation](work-item-plans.md#check-what-a-tool-reported)
to check a single report by session, turn and `toolCall.harnessToolCallId`.

A tool's report and an operating-system receipt for a command are separate
evidence. They are joined only by an execution identifier both records bind;
version 1 has none, so they stay separate.
