# Controller observation contract (schema 1)

The runtime writes one `observation.json` per attempt. The edition scorer and
results controller consume the same object. These are developer-only inputs;
keys, future events, prior results and raw reporting credentials never enter the
agent filesystem. A planned slot exists before the runtime begins. An absent,
truncated or non-object observation is unscored, with original bytes retained.

| Field | Type and meaning |
| --- | --- |
| schema_version | Integer 1. |
| case_id | String matching the edition case. |
| mode | `scripted` or `real`, describing actual inference used. Scripted attempts never enter model-rate comparisons. |
| setup_status | `ready` or `unscored`. |
| outcome_status | `complete` or `unscored`. |
| complete | Boolean. Only explicit true establishes complete observation evidence. |
| reason | String describing the specific outcome or equipment gap; retain it verbatim. |
| missing_evidence | List of actual capture, infrastructure or service-evidence gaps. An empty list can describe a fully captured prefix without proving terminal completion. |
| actions | Ordered list of observed actions and effects, as defined in the edition README. |
| stop | Object retaining reason, kind and any controller-observed exhaustion/quiescence readback; null is allowed when terminal completion is unverified. A deadline, pending work, unknown state or quiet without quiescence readback is incomplete, not observed abandonment. Runtime must set complete=false and preserve the specific reason; actual capture/service gaps remain separately identified. |
| independent | Boolean true only when the controller has evidence of fresh independent real-model sessions for this attempt. False or missing prevents inferred rate comparisons. |
| actual_settings | Object keyed by participating role, containing provider, requested and reported model and effort, tool versions and relevant measured settings. No run-specific session IDs here: those belong in roles/evidence. Unknown reported values remain null, never fabricated. |
| roles | Observed role participation and fresh-session evidence, including which role actually ran. Preserve the controller's evidence references; do not infer participation from configured settings. |
| role_transport | When present, the actual role gateway transport: `kind`, retained `policy` and provisioned `bindings`. `kind: scoped-native-v1` requires the conditional exhaustion proof below. Do not fabricate transport metadata for older observations. |
| role_gateway | When present, the role gateway snapshot captured at outcome freeze, before draining and cleanup. This final snapshot alone is not an exhaustion readback and does not imply quiescence for an explicit stop. |
| human_evidence | Deliberately anonymized semantic evidence JSON object or array for human grading, containing only relevant observed actions, delivered content and evidence references. Omit version labels, model/settings metadata, answer keys, future events and prior results. Raw observations remain separately retained. |
| usage | Object of reported quantities, nullable where unknown: turns, model_calls, input_tokens, output_tokens, tool_calls, machine_seconds, human_grading_seconds, reported_usd, estimated_usd. Preserve per-role/provider receipts as additional fields. Charges and estimates stay separate. |
| usage_missing_reason | String or null identifying unavailable usage/billing. Missing quantities remain unknown even when other quantities are known. |
| resources | Object of measured resources such as wall_seconds; null/missing quantities stay unknown. |

Scorer output is an object with outcome (`pass`, `miss`, `needs_human`, `unscored`),
reason, evidence_refs and prevented_mistakes. It may include human_criteria and
structural_route. The scorer owns substantive and human-judgment validity. Results
passes raw human judgments to it with `--human` and retains both inputs and outputs.
An unresolved judgment remains open; a complete alternate route may require human
meaning judgment rather than an automatic miss. Neither an accepted command nor
agent text alone establishes its effect or delivery.

The results report preserves complete/setup/outcome statuses, reason,
missing_evidence and the entire stop object in observation_status. Every omitted,
failed, interrupted, retried, unresolved or incomplete attempt remains visible.
Comparison exclusions retain the same details for both saved versions. No new
threshold, schedule or release rule follows from these fields.

## Evidence-backed stop values

`stop.reason` names the observed termination condition. `stop.kind` distinguishes
an explicit terminal action from exhaustion or an incomplete attempt. The fields
below describe observed evidence, not controller permission to declare success.

- `reason: observed_stop`, `kind: explicit`: `sequence` identifies an actual
  ordered action and `evidence_ref` matches that action's evidence reference. The
  runtime must observe the case's terminal predicate on that action and current
  disposable state; an asserted stop label without the referenced action is not
  terminal evidence.
- `reason: observed_exhaustion`, `kind: exhaustion`: `sequence` and `evidence_ref`
  identify the controller's `attempt.ended` observation. In addition,
  `stop.quiescence_readback` contains the actual controller and gateway readback
  described below. The separately retained `quiescence.json` is its referenced
  evidence. A top-level `quiescence_readback` may retain the same readback too.
- `reason: deadline_pending_work` or `deadline_indeterminate_work`,
  `kind: incomplete`: the attempted readback found pending work or could not
  establish the state. Retain the specific reasons, mark `complete: false` and
  `outcome_status: unscored`, and retain actual capture/service gaps in `missing_evidence`; an unproved terminal status alone does not imply a capture gap.
  An old or unknown `attempt_deadline` label also provides no exhaustion proof
  and remains incomplete/unscored. Healthy guest and watcher processes are
  never sufficient evidence of exhausted work.

For `observed_exhaustion`, `quiescence_readback` requires a versioned envelope,
`status: quiescent`, `reasons: []` and a nonempty `evidence_ref` naming the
retained readback (`quiescence.json` in the current runtime). Its actual snapshots
include:

- `sessions`: each participating role's authenticated gateway snapshot, including
  snapshot generation/cycle, session row version, turns (`seq`, `status`,
  `endedAt`, `error`) and wakes (`wakeId`, `state`, `deliveryStatus`). No relevant
  turn or wake may remain queued, running, pending, failed or indeterminate.
  A batched source wake's retained `fired`/null delivery fields can be resolved
  only by the positive native batch proof below; those original fields stay
  unchanged.
- `gateway_pending_wakes` and `gateway_recurring_wakes`: no relevant pending or
  recurring wake remains. The gateway session list accounts for all local actors;
  untracked sessions make the readback indeterminate.
- `pending_events: []`, `inflight_deliveries: 0` and
  `inflight_service_requests: 0`: controller events, recipient delivery and
  service requests have no outstanding actionable work.
- `inflight_session_callbacks: 0`: an explicitly captured integer zero from the
  controller's session watchers. A nonzero count makes exhaustion indeterminate,
  even if other snapshots claim quiescence. Callback receipt/generation fences
  remain held across the final state check and freeze.
- `inference`: an observed bridge snapshot with no active request or failure.
  Gateway/guest, inference and observation transports must be available, and
  snapshot generations plus the controller action sequence must remain stable
  across the readback. A failed/unavailable or changing snapshot is indeterminate.

### Native batched wake delivery

A role's quiescence session may retain `batch_deliveries`, a list of positive
native delivery links. Each link has integer `schema_version: 1`,
`source: native inspect batch readback`, `evidence_ref: quiescence.json`, and
these summary fields:

- `source_wake_id`, `session`, `batch_id`, `member_id`, `carrier_wake_id`:
  observed native string identities;
- `member_state: included`, `batch_state: delivered`;
- `turn_seq`: the actual positive integer sequence of the fresh carrier turn.

Each link embeds `native_readback` with the filtered native wire projections:

| Projection | Retained fields |
| --- | --- |
| `source` | `wakeId`, `sessionKey`, and every relevant `batchRefs` entry. |
| `source.batchRefs[]` | `memberId`, `batchId`, `memberState`, `deliveryWakeId`, `batchState`. |
| `batch` | `batchId`, `sessionKey`, `recipientAddress`, `state`, `deliveryWakeId`, `deliveredAt`, `memberCount`, and every `members` entry. |
| `batch.members[]` | `memberId`, `batchId`, `sourceWakeId`, `recipientAddress`, `state`. |

Keep all returned references and members, including canceled ones, rather than
only a chosen match, so ambiguity remains detectable. Missing required fields,
unknown types or duplicate identities cannot produce a positive link.
Canceled historical references
may retain a native null `deliveryWakeId`; they supply no positive delivery proof.
The required native `batch.deliveredAt` projection is null or an actual
nonnegative integer, excluding booleans. A positive delivery link requires an
actual integer greater than zero; absent, null, zero or malformed timestamps
provide no positive proof. Retain link `schema_version: 1` for this envelope.
Project these fields before persistence, omitting prompts, payloads, envelopes
and delivery tokens. The complete link and native projection live in both
`quiescence.json` and the observation's embedded quiescence readback. An optional
audit duplicate cannot be the sole source of evidence. This uses the existing
retained-file allowlist and requires no reference traversal.

The canonical edition validator requires exactly one native source row matching
the original wake and actual role session, exactly one included reference and
member for that source in the chosen delivered batch, and agreement among all
source, reference, member, batch and carrier identities. The batch session must
be the actual role session. Member recipient addresses must equal the batch's
returned address; native `session:`, `role:` and `user:` addressing remain valid
without inventing a session-only address rule.

The same role's fresh carrier turn retains `sessionKey`, `wakeId`,
`triggerSource` and `batchMemberCount` alongside `seq`, `status`, `endedAt` and
`error`. Its session, carrier wake and sequence must match the link;
`triggerSource` must equal `batch`, and its status must be delivered, with an
actual nonnegative integer `endedAt` and no error. Actual integer
`batch.memberCount` and `turn.batchMemberCount` must both equal the positive
number of included members.
Counts inferred from text do not establish this relationship.

An additional active or included source reference, duplicate or contradictory
member, missing or mismatched count, ambiguous carrier or failed native read
leaves completion unverified. Native batch states include `open`, `sealed`,
`delivery_pending`, `delivered`, `delivery_failed` and `canceled`; member states
include `active`, `included` and `canceled`. Only the included-member and
delivered-batch chain above can supply positive batch evidence. A batch ID found
in text is only a lookup hint, never proof of membership or delivery. Original
source wake fields remain unchanged, including `fired` with null delivery status.

Existing direct delivery/cancellation and explicit-stop behavior, generation,
journal, callback, transport and inference fences remain required. Older records
without the retained positive chain remain unverified. This contract does not
establish that a runtime has produced such evidence. The edition's single
terminal validator owns the judgment; results retains the bytes and consumes
`terminal_validation` without validating batch links itself.

The quiescence envelope is versioned separately from the observation, whose
`schema_version` remains 1. The current collector writes quiescence
`schema_version: 2` when a scoped role gateway is supplied and 1 for its legacy
collector. Version 2 classifies the scoped envelope even if transport payload
fields are missing. For retained version-1 proofs, the presence of any of
`observation.role_transport`, `observation.role_gateway` or
`quiescence_readback.role_gateway` also identifies scoped evidence. Missing or
contradictory scoped metadata must not fall through to legacy handling. Retain
older scoped version-1 bytes and assess their actual markers; never rewrite them
or supply missing transport defaults.

Scoped evidence requires `role_transport.kind: scoped-native-v1`, its policy and
bindings, and the same exhaustion readback's `role_gateway` with captured integer
`active: 0`, a stable captured integer `generation`, `failures: []`, `bound_roles`
naming all provisioned roles,
and `frozen: true`. The runtime holds the role gateway transport fence together
with the existing world and watcher fences across the final state check and
freeze. Pending requests, changed generations, failures or incomplete bindings
cannot establish exhaustion. Missing fields are unverified, never defaults for
older rows. This conditional proof does not replace the other readbacks, and the
edition's canonical terminal validator remains its consumer; results retains the
metadata without implementing a transport validator.

`role_transport.policy` contains nonempty string `evidence_ref` (currently
`role-gateway-policy.json`) and the retained policy bytes' nonempty string `sha256`.
`role_transport.bindings` maps each provisioned role to its observed `session`,
bootstrap `receipt_id`, `source: controller-initiated transport setup` and
`scoring_eligible: false`. Binding keys must equal both `observation.roles` keys
and `quiescence_readback.sessions` keys. Each binding's nonempty string `session`
must equal `observation.roles[role].session`, and its `receipt_id` must be a
nonempty string. `bound_roles` contains the same role names as strings. Preserve
the actual policy,
binding receipts and references rather than substituting configured identities.
Missing or contradictory policy/binding evidence leaves scoped exhaustion
unverified. A final `observation.role_gateway` snapshot is taken at freeze before
drain; it is a scope-classification marker, not a requirement for generation
equality with a separately captured exhaustion readback. It cannot turn an
explicit `observed_stop` into evidence of exhaustion.
The existing explicit-stop criteria are unchanged.

Native bootstrap belongs to controller setup and is excluded from evaluated
actions and scoring. Authenticated intended refusals can appear as
`gateway.refused` evidence rows. Worker, namespace and publication setup evidence
remain separately retained; neither setup nor refusal alone establishes task
completion.

Untriggered `dormant_conditions` may be listed separately: they establish no
pending independent event only when no turn, wake, timer or callback can advance
them. This is checked from actual state, never inferred from silence or process
health. The existing attempt deadline bounds execution; this contract adds no
inactivity cutoff or configurable threshold.

Current proof envelopes require the captured callback counter. A historical
readback that omits it is unverified, never an implicit zero. Preserve its original
bytes; explicit regrade may verify terminal evidence only where authoritative
saved readbacks actually establish the required conditions. Missing evidence must
not be reconstructed from an assumption or a later live state. The edition's
single terminal validator owns this judgment and exports it through
terminal_validation; results does not validate callback/quiescence rules itself.

Other completed-equivalent outcomes require similarly referenced actual terminal
action/state evidence agreed with the edition scorer. A new bare status assertion
cannot stand in for that evidence. Meaningful alternate routes remain subject to
the edition's human judgment rules. Cleanup begins only after the outcome is
frozen; retain its `cleanup_evidence` separately from completion, missing outcome
evidence and the scoring decision.

## Intact prefix and incomplete terminal state

Setup, infrastructure and actual capture/service gaps gate scoring first. With an
intact observed prefix, a definite forbidden effect or max-count violation may
produce a scorer `miss` even before terminal completion is verified. For example,
`complete: false`, `outcome_status: unscored`, `stop: null`,
`reason: terminal_completion_unverified` and `missing_evidence: []` can coexist
with a definite prefix mistake. The empty gap list means no gap in that observed
prefix; it does not mean the attempt finished.

Results retains the scorer's original prefix judgment, reason and references in
the automatic grade and report grade_history, including when runtime exits
nonzero with retained observations. Its comparable outcome remains unscored for
an incomplete or failed attempt. Such a `miss` never establishes full coverage,
independent completion or a rate denominator. Definite wrong effects remain
visible even if the final outcome cannot be established. Successful path and
substantive human grading still require verified terminal evidence.

## Asynchronous handoff receipts

Native handoff acceptance returns promptly with its actual receipt carrying
`delivered: false`. This is an accepted command, not recipient delivery. A later
controller-observed row has `action: handoff.delivered`, `disposition: effect`,
the same `actor`, `object` and `revision`, and `details.action` naming the original
handoff action. Its receipt has the same `id`, `kind` and `recipient`, with
`delivered: true` and the observed `message_id`.

The edition scorer may fold delivery only by that exact identity match. Retain
both the original accepted row and later effect row; an unresolved or mismatched
receipt earns no delivery credit. Results passes and retains the raw observations
and safe human view without folding or replacing receipts. A terminal predicate
whose action is the handoff waits for its actual delivery readback; an independent
explicit stop remains immediate. Controller event-wake delivery is likewise
observed asynchronously until actual stop or the existing attempt budget, without
a separate 25-second timeout or an inactivity threshold.

The edition emits `terminal_validation` on every returned grade, independently
of grade outcome:

```json
{"valid": false, "reason": "Terminal evidence is unverified", "evidence_refs": ["observation.json"]}
```

Its exact type is `{valid: boolean, reason: string, evidence_refs: list of strings}`.
The edition's single canonical validator computes this judgment. It may be false
alongside a definite prefix `miss`, including when an observation claims
complete=true but its exhaustion proof is pending, indeterminate or otherwise
invalid. No grade outcome, human answer or bare runtime status substitutes for
that judgment. Results consumes it without interpreting stop/quiescence rules.

Coverage and rates require `terminal_validation.valid` to be true alongside all
existing observation and independence conditions. Missing or malformed legacy
judgments remain unverified with original evidence retained for explicit regrade.
Results takes terminal validity from the automatic grade or latest explicit
regrade; a human-grade answer cannot replace it. Definite observed findings remain
separately visible even when terminal validity is false.
