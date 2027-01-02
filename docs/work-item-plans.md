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

## Review an exact change

A step can ask for an independent review of the exact change it reports.
Use `work-item-plan --file` or `--plan` with the producer assignment on the
same work item and every repository and full commit ID in the change.

```json
{
  "steps": [{
    "id": "ready", "title": "Widget ready", "status": "done",
    "expects": [{
      "id": "review", "v": 1, "kind": "review.verdict", "mode": "current",
      "subject": {
        "producerAssignment": "example-build",
        "target": {"commits": [{
          "repo": "github.com/example/widget",
          "commit": "0123456789abcdef0123456789abcdef01234567"
        }]}
      },
      "want": {"verdict": "reviewed-clean"}
    }]
  }]
}
```

Link a separate review assignment to the producer with `--reviews example-build`.
The reviewer files the verdict on that review assignment, shown here as
`example-review`. Pass the complete `subject.target.commits` array to
`--commit-refs`. The gateway compares repository strings exactly, so a local
checkout path cannot stand in for `github.com/example/widget`.

```sh
tightbeam attest example-review --kind verdict --verdict reviewed-clean \
  --commit-refs '[{"repo":"github.com/example/widget","commit":"0123456789abcdef0123456789abcdef01234567"}]'
```

The gateway uses the latest applicable verdict from a review assignment
holder, excluding the producer and claim authors. A later verdict with
`--verdict changes-requested` and the same `--commit-refs` removes approval.
The other supported pair is `verified` and `verification-failed`. A verdict
without commit references leaves the result `unknown`. Reviews of different
revisions leave the result alone. Explicit revocation withdraws a judgment.
Retiring the reviewer preserves it. None of these events edits the report.

Keep expectation IDs when reordering. An omitted `expects` keeps existing
terms for that step ID. Supply `[]` to clear them. While a step has expectations,
read `witness` for its result. All entries must be satisfied. The projected
`confirmations` is empty, even if the step has manual references. A replacement
that echoes that empty list keeps those references. Use `--step <id> --confirm '[]'`
to clear them explicitly.

## Follow a pull request through review

Use `review.pull` for a review that follows the head of a pull request.
The head is the latest commit on the proposed change. Choose the qualified
event name from `tightbeam sentinel events` for an installed watcher that
reports `github.pull.head/v1`. For example, this entry follows pull request
7 through a watcher named `example/watcher`.

```json
{
  "id": "review", "v": 1, "kind": "review.pull", "mode": "current",
  "subject": {
    "producerAssignment": "example-build",
    "target": {"event": "example/watcher/head", "repo": "github.com/example/widget", "pull": 7}
  },
  "want": {"verdict": "reviewed-clean"}
}
```

The plan requests a fresh reading when it starts following a target.
The linked reviewer uses the same `--commit-refs` command as above with
one entry for the exact repository string and the full commit they reviewed.
The gateway can match an existing verdict once the watcher confirms that
commit is the head. A new head without a matching verdict makes the old
approval stale. A failed read or loss of coverage makes the result unknown.
The report stays intact. Changing the target starts a new reading, even if
you switch back before the watcher polls.

In scoped history, a visible review includes `headFactId` and `headAt`, the
reference and observation time of the reading used for that review.
`observation.at` remains the verdict time. When only a watcher reading is
available, its observation has authority `sentinel`, a `factId` and the
reading time `at`. While waiting for a review of a confirmed head, the
observation includes that exact commit as `head`. A failed read has its
own reference and time, without a commit. The step
stays unknown with `asOf` set to the last confirmed head reading, if any.
The pull request selection requires access to the condition fact, and the
verdict has its own access check.

## Check what a tool reported

Use `adapter.tool` in occurrence mode for a turn assigned to this work item.
Copy `sessionKey`, the integer `turnSeq` and `toolCall.harnessToolCallId`
from the tool's [turn event](tool-activity.md). Keep the exact case of the
harness ID. The top-level `toolCallId` is the gateway's separate record ID.

```json
{
  "id": "check", "v": 1, "kind": "adapter.tool", "mode": "occurrence",
  "subject": {
    "sessionKey": "example-session",
    "turnSeq": 12,
    "harnessToolCallId": "call-A"
  },
  "want": {"reportedStatus": "completed", "exitCode": 0}
}
```

Set `reportedStatus` to `completed` or `failed`. Omit `exitCode` to check
just the status. If present, it must be an integer. A match proves only
what the adapter reported. A comparable difference contradicts the entry.
The gateway never infers process execution from tool text or timing.

A live turn can stay `awaiting`. A missing requested field or a call left
open at turn end gives `unknown` with reason `incomplete`. An unmapped
event or a terminal gap without a recorded open call gives `unknown` with
reason `unavailable`. An exact late report updates the current result and
preserves the earlier gap in history.

The declaration and report require transcript access to that session.
Scoped history identifies a mapped report by `eventId`, authority `adapter`
and observation time `at`. It includes the mapping, reported status,
termination, covered and omitted fields. Tool text and output stay out of
the plan.

## Check a delivered file

For a file recorded with `--produced-by-assignment` on this work item, add
an entry like this to the step's `expects`. Substitute the artifact ID,
its producer and the expected SHA-256. The example digest is for the three
bytes `abc`.

```json
{
  "id": "file",
  "v": 1,
  "kind": "artifact.digest",
  "mode": "current",
  "subject": {
    "producerAssignment": "example-build",
    "artifactId": "example-file"
  },
  "want": {
    "sha256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
  }
}
```

A new entry or a change to its expected digest starts in `awaiting`. Run
`tightbeam artifact-content-fetch example-file` with the artifact ID.
The gateway measures the pinned copy, stored capture or archived file.
This check never opens an external pointer or the producer's original
path. Verification preflight for an attest does not update the plan.

A match satisfies the entry. A different digest contradicts a first check
or makes a previous match stale. A missing copy or tombstone makes the
result unknown. Losing a shared pin affects every reference to that pin.
A move that preserves the same bytes keeps the result. A fresh matching
read restores it. The time is the last observation, so an external edit
becomes visible on the next authorized fetch.

## Record an exact human choice

Where the optional people messaging relay is already configured, a step
can ask whether the named person chose a specific option on a published
operator request. This example asks whether they chose to hold the change.

```json
{
  "id": "answer",
  "v": 1,
  "kind": "decision.choice",
  "mode": "occurrence",
  "subject": {
    "decisionRequestId": "example-request",
    "conversationId": "example-question",
    "revision": 2
  },
  "want": {"choiceId": "hold"}
}
```

Use the conversation's local revision from the delivered send or update
on this work item. The relay maps its remote revision to that publication.
The selected ID must belong to the choices on that revision. A draft or
an undelivered update cannot supply the subject.

A matching answer satisfies the step even when the choice means “dismiss”.
A different offered choice contradicts it. Only the named person's answer
that settled the request counts. Matching prose, a caller's attribution
and a reply to another revision cannot supply that evidence. Withdrawing
the question before an answer makes the result unknown. Closing the
conversation after an answer preserves the choice and its time.

The plan shows the result and time with `authority: "decision"`.
The scoped collection withholds protected declaration and answer details.
This feature leaves the optional relay disabled by default.

## Manual confirmations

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
`confirmations`, `expects`, `sessionKeys` and `assignmentIds`. Replacement accepts null to remove the plan. Plan edits are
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

On a declared step, `witness` contains `v: 1`, `incarnation`, `state`,
`reportedAt`, `reportedBy` and `results`. Report time and author may be null
for earlier reports. Each result gives its ID, generation, binding version,
mode, authority, state, reason, observation time (`asOf`) and inspection
access (`check`). States are `awaiting`, `satisfied`, `contradicted`, `stale`
and `unknown`. A configured `work-item-update` row-commit rule can match
`work_item.witness_edge` on `gained` or `lost` when step satisfaction changes.
The gateway records this derived transition as `process:tightbeam` in the
`work_item_plan` domain. The original report and verdict keep their own authors.

`GET /api/work-items/:id/witnesses` lists current and historical results
newest first. Filter by `stepId`, `incarnation`, `expectationId`, `generation`
and `bindingVersion`. While `page.hasMoreBefore`, pass `page.oldestCursor`
as `before` with the same filters. Compare the response's `rowVersion` with
the work item. Each entry has a committed `atVersion`, a `current` indicator,
the five selector fields, state, reason and separately scoped `declaration`,
`observation`, `manual` and `artifacts` blocks. A restricted or missing source
gives only `access`. A visible declaration contains the normalized expectation.
The observation is null until a reading or verdict arrives. A visible review
includes `authority`, `attestId`, `assignmentId`, `at`, `by`, `verdict` and
`commits`. The receipt's `observation.at` is the same verdict time in milliseconds
as the corresponding summary result's `asOf`. The reviewer's `by.sessionKey`
identifies who filed the verdict even after assignment custody changes.
Incomplete evidence can have an empty commit list. Visible
`manual.items` contains the stored pairs of `sourceType` and `sourceId`.
These references can outlive a positive confirmation. A fixed review has
empty `artifacts.items`. A visible file observation gives `authority` (`artifact`),
`artifactId`, `at`, the source of the read (`source`) and measured `sha256`.
A missing source or digest is null. For measured bytes, `artifacts.items`
contains the artifact ID and observed digest from that reading. Refresh
open history after a work-item update or reconnect.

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
