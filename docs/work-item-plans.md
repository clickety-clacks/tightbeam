# Work item plans

A work item can carry an optional, freely editable ordered plan. It does not
change assignment custody or the work item's lifecycle. No plan is represented
by `plan: null`; older gateways can omit the field. The substrate defines no
stage names.

Replace the complete plan with a JSON file:

```sh
tightbeam work-item-plan <workItemId> --file plan.json
```

```json
{
  "currentStepId": "investigate",
  "steps": [
    {"id": "investigate", "title": "Understand the reported behavior", "status": "pending"},
    {"id": "resolve", "title": "Deliver the agreed result", "status": "pending"}
  ]
}
```

Keep IDs when reordering. To change progress without replacing the plan:

```sh
tightbeam work-item-plan <workItemId> --current resolve
tightbeam work-item-plan <workItemId> --step investigate --status done
tightbeam work-item-plan <workItemId> --step resolve --status failed --reason 'The dependency is unavailable'
tightbeam work-item-plan <workItemId> --clear-current
tightbeam work-item-plan <workItemId> --plan null
```

`--title` changes one step's claim. Whitespace-only title changes and reordering
retain confirmation references. A changed claim drops inherited references and
cannot reuse evidence predating that change. A new ID starts a new claim. Reporting
done is separate from independently confirming it.

Attach or replace a step's evidence references with `--confirm` (use `[]` to clear):

```sh
tightbeam work-item-plan <workItemId> --step resolve --confirm '[{"sourceType":"attest","sourceId":"<attestId>"}]'
```

Each reference contains only `sourceType` and `sourceId`. Sources are durable
`attest`, `conditionFact`, or `decisionRequest` rows. The gateway checks the same
work item, positive outcome and independent author, then derives the time,
principal and summary. Positive review and verification verdicts, trusted process
check/merge/release observations, and a human's positive operator reply qualify.
An agent's own verdict or fact, a completion note, an artifact alone, an unrelated
source or a negative result cannot seal its claim. Descriptive confirmation details are
projected only when the reader can read the referenced source. A done step with a nonempty
`confirmations` array earns a seal. A seal does not complete an assignment.

## Authenticated writes

Use the existing authenticated agent dispatch API with verb `work-item-update`:

```json
{"verb":"work-item-update","params":{"workItemId":"<workItemId>","plan":{"currentStepId":null,"steps":[]}}}
```

For focused edits use `planPatch` instead of `plan`. It accepts `currentStepId`
(including null), or `stepId` and any of `title`, `status`, `failureReason`,
`confirmations`. Replacement accepts null to remove the plan. Plan edits are
separate from body and metadata edits. Provenance fields are read-only. The
transaction advances the existing work-item row version and publishes the
existing `work_item.updated` class, including confirmation edits.

## REST and Firehose reads

`GET /api/work-items/:id` exposes `item.plan`. List/search exposes `items[].plan`.
The plan has `currentStepId`, `steps`, `updatedAt`, `updatedBySession` and
`updatedByUser`. Each step has `id`, `title`, `status` (`pending`, `done`, `failed`),
nullable `failureReason`, the same update provenance, and `confirmations`.
Each confirmation has `sourceType`, `sourceId`, `confirmedAt`,
`confirmedBySession`, `confirmedByUser`, `confirmedByProcess` and nullable
`summary`. Times are Unix milliseconds.

`GET /api/work-items?q=...` searches IDs, title/description words, step titles,
and linked issue/PR references. `#1745`, `issue 1745` and `PR 1745` match
actual linked issue or pull-request URLs; typed tokens distinguish the two.
Other words must all match somewhere on the item.
It uses existing principal visibility and creation-order keyset paging, filtering
before pagination. Cursors are bound to the query like other collection filters;
keep the filters unchanged when following a cursor. Results are work items.
An older gateway rejects `q` as `invalid_filter`; clients can fall back to their
visible list and local matching.

Firehose `work_item.updated`, with `refs.workItemId`, carries the same projection
for authorized work-item readers. Existing invalidation notices still arrive for
matched subscriptions; the added plan field is omitted for other subscribers.
The payload retains the existing row version. Reconnects and legacy partial payloads use the existing REST
readback path. Old items need no plan backfill. The additive sidecar table is
created at schema bootstrap and its declared shape is checked on subsequent boots.

Positive confirmation sources use these recorded signals: an independent `attest`
verdict of `reviewed-clean`, `verified`, `merged` or `release-approved`; a process
condition fact with a positive check outcome, merged state or published release;
or a human `decisionRequest` choice/answer of `approve`, `allow`, `yes`, `accept`
or `confirmed` (case-insensitive). A human statute `allow` ruling also qualifies,
including after consumption. Decisions must name this work item through their
assignment or `context.workItemId`; conflicting associations do not qualify.
A legitimate relay qualifies when the durable decision records the human as its
author. Relay identity alone and agent-written rationale are not human approval.
Free-form replies have no inferred positive meaning: record a positive choice or
exact affirmative answer through the existing authenticated decision path.
The source reference and confirmation time preserve the seal on readback; when
source detail is outside the reader's existing scope, nullable author/summary
fields are null. This does not grant access to the underlying source.

Automated condition facts additionally require gateway-recorded provenance of an
authenticated process or the substrate, captured in the fact's own transaction.
A process-shaped origin label alone does not qualify. Older facts without that
provenance stay unsealed; reference a genuinely independent `verified` attest
for the outcome instead. New negative review/verification conclusions supersede
older positive conclusions in the same verdict family.

Firehose preserves source references and confirmation times while sending null
nullable author/summary fields. This keeps shared delivery free of per-subscriber
database reads. Use authenticated REST readback for source descriptions permitted
by the reader's existing scope.

To request a human confirmation through the existing decision path:

```sh
tightbeam operator-ask --work-item <workItemId> --question 'Approve this result?' --options approve,decline
```

The addressed human records `approve` through their authenticated decision UI or
`operator-rule <decisionRequestId> --decision approve`. A recognized relay may
record the exact selected choice through that existing relay path; its durable
record must still name the human as decision maker. Reference the resulting
decision request on the step. An authenticated human can also answer an existing
agent question with an exact affirmative value. Human declines and arbitrary
agent-quoted prose do not become approvals.
