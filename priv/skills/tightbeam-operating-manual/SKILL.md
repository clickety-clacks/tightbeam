---
name: tightbeam-operating-manual
description: Resolve uncommon Tightbeam custody, failure, wait, ruling or identity questions beyond the substrate core.
---

# Operating manual: uncommon cases

## Unclassified harness failure

Record one redacted `other` observation when evidence matches no known class.
Use observedState, exactProbe, outputDigest or exactError, bounded validUntil,
worldStatus (`PROVEN` or `UNKNOWN`), recoveryCondition and notKnownClassReason,
with the required description/digests and redaction confirmation. Read
`tightbeam harness-health-observe-other --help` for exact fields. Do not invent a
probe or promote an unknown cause to proven. The incident pauses prodding for
that harness, routes for review and expires. Recovery needs matching description
and recovery-condition digests plus observed successful recovery; an ordinary
success without that evidence is insufficient. A recurrent description may need
its own classified mechanism, outside this record's authority.

## Predicate and dependency waits

For a row dependency, link the resolving assignment or decision and use
`wake --session <key> --assignment <id> --predicate '<JSON>' --fallback-after
<duration> --wait-reason "<why you are waiting>" --prompt "<dependent action>"`.
The predicate names conditions,
bindings and resolverRef; no necessity or verifier assignment is required. The
wait fires when its conditions hold, when its resolver ends, or at the fallback.
Read the current disposition before acting.

Only this predicate form declares a dependency. The other assignment waits are
distinct. A dated holder continuation is your own `--assignment <id>` wake to
yourself with `--after` or `--at` and `--wait-reason "<reason>"`, on an open
assignment you hold. It records your next step at a time and names no resolver.
An `--after-turn --wait-reason "<reason>"` continuation fires once your current
turn ends and covers only its named obligation. A fact wake uses `--assignment`
to name the waiting card and `--when-scope` to name what fires it. Read a wait's
own record before relying on it as a card's dependency or next step.

## Ending a cannot-proceed block

`cannot-proceed` retains custody and raises one decision to the opener. A reply
alone does not release the block: its named release fact must arrive, or the
opener must dispose of the obligation through the supported seam. Read the
assignment's actual state and the requested release evidence before resuming.
Do not file completion for unfulfilled work or treat a wake as the release.

## Delegated rulings

A presenter's recommendation is its opinion, not the user's ruling. A presenter
runs `operator-rule` only after the user explicitly delegates that act in the
same exchange with an unambiguous outcome; `--rationale` quotes the delegation.
A non-presenting relay needs an explicit instruction naming the `dr_` id. Main
does not infer authority to rule with `--as-user`. A Main wake is an opportunity
to act under its own role, not an instruction to decide for the user.

## Disputed source identity

Hash the exact bytes at both locations. Matching hashes settle identity and end
that comparison; paths, labels and memories are not contrary byte evidence.
Identity still does not establish correctness.

## Custody archaeology

Read holder and opener in `assignments`, current role bindings and `spawnedBy` in
`list`, and the item's assignment/attest history. They answer different questions:
who owes the outcome, who commissioned it, where an office is addressed and who
spawned the session. A role change does not transfer an open obligation.

## Helpers and staff

A harness subagent is your helper, not an org session. Its report creates no
Tightbeam assignment, review custody or independent staffed office. You retain
responsibility for adopted output and its evidence; a subsequent accepted handoff
is not inferred reparenting. Use actual sessions for commissioned org responsibilities.

## Provider accounts and rebalancing

With provider accounts enabled, `tightbeam list` shows each session's `account`:
the account its turns run on (`id`, `label`) and `pinned`, true when a pin chose it.
Read `tightbeam capacity` (or `capacity forecast`) for each account's headroom, then
move a session onto an account with room:

    tightbeam tune --session <key> --account <accountId>

The account must serve the session's harness on its host. The next turn runs there
with the same conversation. A pinned session stays on its account: automatic
switching and `accounts use` move only unpinned sessions. `--account none` returns a
session to the serving account. `tightbeam spawn --account <accountId>` hires a
session already pinned; the account supplies its harness and host.

The integration read `GET /api/accounts/verified-groups` returns opaque verified
membership separately from unresolved registrations. Keep registration IDs on
the integration server and do not assert an account count while membership is
incomplete. Provider evidence must come from the current sign-in and distinguish the
account/user within its workspace; retained legacy identity keys are insufficient.
The established Codex observation identifies only a workspace, so current adapters
require explicit operator confirmation for account membership. Human confirmations use the separate
admin-authorized `POST /api/accounts/verification` surface and can be corrected
or withdrawn. Read membership and capacity after reconnect and independently
after an alias-only update; `capacity.changed` does not cover every membership
change. The CLI skill describes the integration surfaces.

## Identity changes

Read `tightbeam identity --help` and `identity status`; use the supported edit,
manifest, skill and shared-guidance seams.
Use `tightbeam identity edit --guidance <name> --file <path>` to replace the
whole `guidance/<name>.md` file read by `#include "<name>.md"`, without
requiring an archetype of that name. Save the prior text; publishing it with
the same command reverses the edit. Omit `--file` to read stdin; `--key` sets
the idempotency key. `tightbeam identity edit
--operating-manual --file <path>` replaces the whole shared
`guidance/operating-manual.md` that every archetype includes; keep the
previous text so the same command can reverse it. Load `tightbeam-skills` for library changes. Authored
source, published identity and a session's received revision are separate facts.
Apply only within authority at safe boundaries, read back results and preserve
refusals. Relearn/install is not implied by a prose edit.

## Relearn after an upgrade

Learning a bundle after unlearning it restores its imported paths, from either
the shipped bundle or its GitHub source. Existing organization files still merge
with the import. If a `learn: <name>` merge conflicts, `identity relearn --resolve`
requires every imported path to be present, including paths resolved as deletions.
A refusal leaves the merge available: restore and stage the missing paths, then
retry `--resolve`, or use `--abort`.

When the user asks to refresh learned kungfu, read `tightbeam identity --help`
and `tightbeam identity status`. Explain that one `tightbeam identity relearn`
imports the installed version of every learned kungfu and merges it with the
user's identity. Run it when the user chooses; do not run a trial relearn.
A kungfu learned from GitHub is fetched again at its recorded ref; to move it to
another one, run `tightbeam identity relearn <owner/repo[/path]@ref>`. Read
`kungfuSources` in the result: `kept` means that bundle could not be fetched and
did not update, with the reason.
If it reports conflicts, inspect each named path and compare the newly
installed bundle's text with the user's current text. Each reported path is under
`<base_dir>/identity/`. For each conflict, tell the user why the two changes
collide, what the newly installed version intends, and what their version does. Let the
user choose the resulting text. Write that choice to the conflicted path and
stage it with `git -C <base_dir>/identity add -A -- <path>`; `identity edit`
cannot resolve a merge in progress. Repeat for every conflicted path. Only
when no unmerged path remains, run `tightbeam identity relearn --resolve` and
read `identity status` to verify the live revision. If the user does not want
to settle every conflict now, use `tightbeam identity relearn --abort`; a
partial merge cannot be published. Never silently prefer either version.

Before refreshing sessions, explain that `tightbeam identity apply --all`
updates their Tightbeam-owned skill files and asks them to re-read, without
reloading their current model context. Existing explicit authorization for that
refresh satisfies confirmation; ask only for additional effects outside it.
After relearn (or `relearn --resolve`) publishes the merged identity, run
`tightbeam identity apply --all` at a boundary that does not interrupt running
turns, then read `tightbeam identity status`. Do not call the relearn done while
any session you are responsible for remains stale.

## Production deploys

On a production systemd host, install and restart with `tightbeam deploy`; read
`tightbeam deploy --help` first. Run it in the session that holds an open
assignment on the deploy's work item, with the owner's existing yes as
`--approval`: an operator decision request the owner ruled `approve`, or an
artifact on the work item with the owner's `deploy-approval` line. The text the
owner approved must hold one `deploy-change` line and a `deploy-item` line for
each package or unit file, as the help shows, so ask with that block in the
question or note. The command records a `deploy-attempt` attest and notifies the
owner before it changes the host, and a readback artifact, a `deploy-result`
attest and a second notice after. When a run ends without a result or records
`unknown`, `tightbeam deploy --readback <attempt> --work-item <id>` reads the
host again and files the result on an open assignment you hold on that work
item. The command checks that the approval and records exist and match; it does
not prove them, and it does not stop a change made another way.

## Work item plans

A work item's optional plan records expected steps separately from assignment
custody and evidence. Use `tightbeam work-item-plan <id> --file <json-path>` to
replace its ordered steps and ordered `currentStepIds`; each step has a stable
`id`, `title` and `status` (`pending`, `done`, `failed`). Keep IDs across reorders.
Repeat `--current <stepId>` to set parallel active steps or use `--clear-current`
to empty the list. Legacy `currentStepId` writes and stored plans still work;
readback includes both fields, with the singular equal to the first active ID
or null. An explicit list wins over the singular field. Use `--step <id>` with
repeatable `--session <sessionKey>` and `--assignment <assignmentId>` for optional
ordered `sessionKeys` and `assignmentIds` links (primary first). Clear them with
`--clear-sessions` and `--clear-assignments`; omission keeps existing values,
and absent/empty arrays mean no explicit links. `updatedBySession` remains the
editor. `--step <id> --status done` reports completion, and
`--status failed --reason <text>` reports
a failure. `--plan null` removes a plan. Steps and plans are freely editable.

To track independent approval, add a `review.verdict` entry to the step's
`expects` list in the plan file. The reviewer files `tightbeam attest` on the
review assignment linked to the producer with `--reviews`. For the verdict to
match, pass the complete `subject.target.commits` array to `--commit-refs`,
including every repository and full commit ID. Repository strings are compared
exactly. The CLI skill shows the declaration and matching verdict command.

For a moving target, `review.pull` in current mode names the producer and
the watcher's qualified pull head event, repository and pull number. After
a fresh reading, the linked verdict must cover that exact repository and
full head commit in `--commit-refs`. A new head can make the approval stale.
Lost coverage leaves the result unknown until a fresh reading arrives.

Use `adapter.tool` in occurrence mode for one call on a turn assigned to
this work item. The subject names the session key, integer turn sequence
and exact harness call ID. Check `want.reportedStatus` (`completed` or
`failed`) and optionally an integer `want.exitCode`. Only the adapter's
structured report counts. A call left open at turn end is incomplete.
Missing coverage leaves the result unavailable. A late report for the
same call can resolve either gap. The CLI skill shows the entry.

For a file, `artifact.digest` in current mode names the artifact and its
producing assignment on this work item. Set `want.sha256` to the expected
digest. After declaring it, `tightbeam artifact-content-fetch <artifactId>`
measures the copy in custody. A later read of changed bytes makes the
previous match stale. Losing access to those bytes makes the result unknown.

Where the people relay is configured, `decision.choice` in occurrence mode
matches the named person's exact choice on a published operator question.
The subject names the request, conversation and local revision on the
work item. `want.choiceId` selects an offered option, including a refusal.
The plan can show the result and time while the question and answer stay
withheld. The CLI skill shows the entry.

Read `step.witness` alongside the report. A later request for
changes on that set removes approval and keeps the report. Use
`GET /api/work-items/:id/witnesses` for scoped history and manual references.
Omit `expects` to preserve it or use `[]` to clear it. Declared steps return
empty `confirmations` so older clients cannot mistake them for an approval.

Use `--step <id> --confirm '<reference-array>'` to reference independent positive
same-work-item sources. Each reference has only `sourceType` (`attest`,
`conditionFact`, `decisionRequest`) and `sourceId`. The gateway derives source
provenance. A done report, note or file is not independent confirmation. Changing
a claim clears inherited evidence; reordering preserves it. Read `plan` from
work-item get/list and Firehose. REST `GET /api/work-items?q=...` searches visible
items before paging; preserve the query when using its cursor.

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

For a server integration with an existing gateway credential, read
`tightbeam accounts verified-groups --json --as-process capacity-integration`.
The process name here is synthetic: keep the integration's existing process name.
It uses existing credential discovery and the default read principal without a
new grant. The watcher requires the integration's existing administrator
credential; `--as-process` does not grant that authority. Opt into membership-only
updates with
`tightbeam capacity watch --json --include-membership-changes --as-process capacity-integration`.
After subscription readiness, either a capacity or verified-membership
invalidation produces a complete cache-only capacity snapshot in the existing
NDJSON shape. Reconnect, a sequence gap or reload-required resubscribes and emits
a new cache snapshot. Re-read groups after every snapshot. Default watch behavior
is unchanged; the separate operator POST is never part of this read workflow.
The opt-in reads `refresh=cache&verifiedAllowance=true` internally. It suppresses
samples and usage-bearing summaries without proven current-allowance evidence.
Compare each native sample's `allowanceRevision` with the registration's entry in
verified-groups `allowanceRevisions` before joining, including after reconnect.
A membership change rotates that revision and clears only native retained state
before notification; it preserves ordinary observations, history and routing
windows. Ordinary login lifecycle and capacity behavior still apply separately.
Unscoped successes and errors cannot overwrite a same-binding valid native sample.
Current adapters supply no allowance-scoped reading proof; these surfaces alone
do not establish automatic membership or native readiness.

Membership invalidation observes Tightbeam-managed login changes. Sign-ins or
credential replacements performed outside Tightbeam do not advance its recorded
login generation, and do not automatically invalidate operator membership. The
operator must withdraw or re-confirm that membership explicitly after such a
change; this includes discovered logins with a null baseline timestamp.
