---
name: tightbeam-cli
description: Work an assigned Tightbeam card through the tightbeam CLI. Use when an external agent holds a Tightbeam session credential in its worktree and must read its assignment, record results, ask its owner for decisions, or contact Main without a served Tightbeam identity.
---

# Work an assigned card through the Tightbeam CLI

Written for Tightbeam 0.1.18. Check `tightbeam --version` and command help against this
edition. If they differ, ask Main which edition applies before using the affected
operation. `tightbeam skill install` copies the installed CLI's bundled edition; do not
use it to overwrite a separately supplied reviewed skill without checking that choice.

Use Tightbeam as the record and coordination layer for the assignment. Run only the
operations that the assignment authorizes. Ask Main to perform broader organization work.
Main is the root session of the human who owns the work.

## Records

A work item is the outcome; an assignment is one session's obligation on it.
Attests record progress, judgments and completion; artifacts point to evidence.
Wakes deliver addressed prompts and decisions ask a named principal for judgment.
Use returned typed identifiers exactly; do not invent them. These records preserve
custody across lost context; recover from them before acting.

## Gateway version and features

`tightbeam gateway-version` reads `GET /version` using normal gateway
discovery. It can run outside a session when the gateway is configured.
It writes a JSON object with the gateway's reported `version`, `build`,
`sha`, `protocolVersion`, and `features`. An omitted `features` field
means the gateway advertised no feature list. A discovery or request
failure exits nonzero. Use `tightbeam --version` for the local CLI version.

## Harklight follows

When the installed Tightbeam release includes `harklight-follow`, use `tightbeam
harklight-follow --message <id>` or `tightbeam harklight-follow --handle <handle>` to
receive wakes about another session's Tightbeam-sent message or conversation. Only
messages and conversations sent through `tightbeam harklight-send` can be followed.
A follow ends when the conversation is finished, or when its message is retracted or
superseded. Use the native commands below to act on entries delivered to this session.

Item commands (`harklight-show`, `harklight-progress`, `harklight-revise`,
`harklight-retract`, `harklight-settle`, `harklight-follow`, `harklight-retry`)
use the default connection for bare item IDs. Add `--account <name>` for a
named connection. Original operation IDs and explicit conversation handles
keep their saved connection.

For decision briefings, use `decision-request --request <id> --harklight-briefings`
to read the request and its saved associations from an active session owned by
the request's owner. In each originating session, use `harklight-read --message
<send-operation-id>` to read the current item. Use the same original send
operation as `--message` with `harklight-revise` or `harklight-retract`.

## Harklight entries

Use the native Tightbeam commands for entries delivered to this session. The handle in the delivered entry belongs to its originating session:

```sh
tightbeam harklight-read --handle <handle>
tightbeam harklight-ack --handle <handle> --event <event-id>
tightbeam harklight-reply --handle <handle> --request <request-id> \
  --in-reply-to <event-id> --body "Here is the requested detail." [--op-id <uuid>]
tightbeam harklight-result --handle <handle> --request <request-id> \
  --in-reply-to <event-id> --status received|applied|refused [--op-id <uuid>]
```

Reading an entry does not acknowledge it. With Harklight Agent 0.2, use `harklight-ack` to confirm handoff of a delivered person chat or answer. `harklight_receipt_refused` means Harklight will never accept that receipt, for example because the answer was an automatic default or was given on the same connection that sent the message; the entry still reached you, so carry on without retrying. Read closed lifecycle notices without acknowledging them. Reply to the request and event from a delivered person chat, or report a result for a delivered answer. Use received when the answer arrived but its effect is not confirmed, applied after applying the authorized outcome, and refused when it cannot be applied. For reply and result, an operation ID is optional. If the outcome is uncertain, retry the same native command with unchanged inputs and the operation ID returned in the response. Do not repeat an effect under a different ID while the first operation is unresolved.

## Harklight Agent capture

The Harklight Agent service invokes `tightbeam harklight-capture --session <full-session-key>`
in the receiving gateway's normal authenticated CLI context. It writes exactly one v1
envelope as a UTF-8 JSON object to stdin and closes stdin.

Capture, `wake --as-process` and `gateway-version` reach the gateway that
`TIGHTBEAM_BASE_DIR` names when it is set, even if a `.tightbeam-session` file sits in
the working directory or above it. `TIGHTBEAM_URL` with `TIGHTBEAM_TOKEN` still wins.

Exit 0 means Tightbeam durably recorded the event with a wake, a held wake obligation,
or a proven closed disposition for that item with no eligible follower. An equivalent
replay also exits 0. A nonzero exit leaves the event queued for the Agent to retry.
Capture itself sends no Server acknowledgment and records no application result.

## Start from the assignment

Run the CLI from the assignment worktree. Let it discover the nearest
`.tightbeam-session`. Do not print, parse, copy, replace, or commit that credential.
`tightbeam identity current` prints this session's key without the credential.

Before the first operation in a session, run `tightbeam --help`. Run it again whenever
you need command or flag syntax; `tightbeam help <command>` prints one command's entry.
The `tightbeam` executable writes JSON results to stdout. A nonzero exit writes the
failure to stderr.

Omit `--as`, `--as-user`, and `--as-process`; the gateway derives the authenticated
session principal from the credential whether the session holds zero, one, or several
roles. A role binding is not a prerequisite, and an attribution flag does not change
that principal or grant assignment authority. If authentication or identity resolution
fails, preserve the refusal and ask the owner or Main through a contact route supplied in the
assignment. Do not guess a role, bind one, replace the credential, or
use `--as-user` to work around a refusal.

Recover the card in this order:

1. Take the assignment and work-item identifiers from the wake.
2. If either is absent, use `tightbeam assignments` to inspect visible open obligations.
   Stop and ask Main when more than one card could be intended.
3. Use `tightbeam work-item-get <work-item-id>` and read its returned assignments.
4. Use `tightbeam attests <assignment-id>` and `tightbeam artifacts --work-item
   <work-item-id>` to read the evidence already on record.
5. Use `tightbeam assignment-get <assignment-id>` when you need the assignment's current
   state or an open cannot-proceed block.
6. Use `tightbeam work-item-trace <work-item-id>` when you need the full durable timeline.
7. Use `tightbeam list` only to inspect the visible organization and current session
   context. Do not derive the owner from it. Read `workItem.ownerUserId` from the named
   `work-item-get` result.

After context loss, repeat this recovery from rows. Do not reconstruct state from chat
memory.

### Read conversation history

Use `tightbeam transcript --session '<exact session key>' --limit 20 --no-notices --format text` from the
assignment worktree. If you only have a display name, use
`tightbeam transcript --name '<display name>'` to find candidate session keys.
Page back with `--before <oldestId>` or catch up with `--after <newestId>`, using
the returned cursor. Never open or query `state.db`. The gateway applies your
transcript access through the CLI.


Recovery keeps all roles; `--no-notices` hides process-authored user notices and
batches whose included members are all process-authored. Mixed agent batches stay.
Use `--role assistant` for just your replies (roles repeat or accept commas).
Text has UTC headers and paging cursors; JSON is the default. Filters precede
`--limit` and require a gateway advertising `transcript-filters-v1` (older gateways
fail clearly). `--since` accepts ISO 8601 with timezone or `30m`, `2h`, `1d`;
keep filters unchanged and use an absolute time for a stable paging boundary.

### Watch one session live

Use `tightbeam session-connect` for a snapshot followed by live updates to one
selected session. It uses Firehose and writes one JSON object per line. Expect
`snapshot.begin`, `snapshot.item` records, `snapshot.end`, then `ready` and live
`event` frames as updates arrive. Reconnects can produce a fresh snapshot.

For a read-only watch, keep stdin open without writing any bytes. The command
can send messages when given input, and stdin EOF ends the connection. This
example holds stdin open for 20 seconds and sends nothing.

```sh
sleep 20 | tightbeam session-connect --session '<exact session key>'
```

### Watch across sessions with Firehose

For broader subscriptions, use an already provisioned Firehose client. Connect
to the configured gateway's WebSocket endpoint `/ws/changes?protocolVersion=2`.
Use `wss://` when the gateway is served over HTTPS. Have the client send the auth
frame using its provisioned credential. Never extract or copy credentials from
Tightbeam files. Ask the gateway operator for client access if needed.

For a bounded example, set a 20-second deadline before connecting. Send the
following JSON text frames in order. Keep the credential inside the client
process and out of command arguments, logs, and output.

1. Send `{"type":"auth","token":"<client credential>"}`. Wait for
   `auth_result` with `success: true`. When using an organization credential,
   include the authorized user's ID in `asUser`.
2. Send
   `{"type":"subscribe","subscriptionId":"messages","filters":{"classes":["message.created"]}}`.
   Wait for `subscription_ready` and close when the deadline expires.

The example watches new-message notices across sessions visible to the client.
`classes` matches class prefixes. Add `sessionKey`, `workItemId`, `origin`,
`principal`, `archetype`, or `sessionSubtree` to narrow the feed.
`sessionSubtree` names a root session and includes its descendants along current
spawn/reparent edges, including retired sessions. It follows topology changes
without reconnecting; `sessionKey` remains an exact-session filter. Filters do not widen access.
Message notices identify changes. Raw Firehose has no replay. After a disconnect,
authenticate and resubscribe first. Once the subscription is ready, buffer live
notices and catch up separately for each watched session, using that session’s
last processed message ID.

```sh
tightbeam transcript --session '<session key>' --after '<that session’s last message ID>'
```

Continue with the returned `newestId` when there are more pages. If you have no
saved cursor for a session, read its transcript normally and page back as
needed. Reconcile buffered notices by message ID.

## Find a user's accounts on other services

Each Tightbeam user has a list of accounts on other services. Read it before you act on
a service where the account matters, or to find where to reach someone:

```sh
tightbeam user-accounts                # your own user; the result names that user
tightbeam user-accounts --user sam     # another user
```

Each entry has a `service`, an `account` and a `default` mark. When a user has several
accounts for one service, use the default unless the task names another. The list guides
you; it does not sign you in or restrict which account you use. Look it up when you need
it, because changes apply to the next lookup.

Use `--user` to change another user's list. Without it, these commands change
your own user's list. Pass `--default` to `user-account-add` to make a new or
already listed account the default for its service.

```sh
tightbeam user-account-add github octocat --default
tightbeam user-account-add jira sam@example.com --user sam
tightbeam user-account-add github octocat-work --default
tightbeam user-account-remove jira sam@example.com --user sam
```

Use the account name the service or its tool uses. Never put a password, key, token or
other secret in the list. `tightbeam accounts` is separate: it manages model provider
logins.

## Perform only the obligation

Read the assignment subject, its attests, the work item, and the named artifacts before
acting. Keep every action inside the assigned outcome and the authority of this session.
Preserve unrelated repository changes and external files.

Do not create or route new work unless the assignment grants coordination authority. Send
new scope to Main with the current work-item and assignment identifiers. Delegate session
spawning and retirement, identity and configuration changes, credential work, kungfu
operation, target choice, integration, merge, release, deployment, and live administration
to Main unless the assignment grants that exact operation.

Discover mechanics from `tightbeam --help`. Do not guess a command, flag, model, role,
session, target, record shape, or identifier.

## External harness limits

The session credential authenticates CLI calls to the gateway; this skill supplies
instructions. Neither installs tool hooks or establishes that an externally started
Codex or Claude session has Tightbeam's managed harness wiring. Gateway rules still
apply to CLI requests, but do not intercept shell or other tool actions that bypass
the gateway. Tightbeam's managed harness hooks are a separate mechanism: command
matching can prevent covered mistakes, but is not a sandbox. Do not infer local tool
enforcement from a credential, an installed skill, or managed-harness support. If the
assignment depends on a fence whose wiring has not been established for this session,
ask Main to resolve that dependency before the affected action.

## Record the result

Use `tightbeam attest <assignment-id> --kind ... --note "..."` for the assignment result:

- File `progress` only for a new material result, exact refusal, or bounded checkpoint.
- File `completion` when the promised output exists, with the required evidence. Under
  the supported `completion-requires-review` remedy, the report can be recorded while
  the assignment stays open pending review and the accountable owner is notified. Read
  the returned assignment state: a recorded completion is not proof of closure. A
  qualifying clean review can close it later; address requested changes. Other refusals
  still require their named remedy; do not treat every refusal as pending review.
- File `cannot-proceed` with the exact reason when the obligation cannot move under current
  authority. The card stays open, you retain custody, and one decision routes to its
  opener. Do not file it merely because an accepted completion is pending review.
- File a `verdict` only when the assignment authorizes that review judgment. A verdict note
  is capped at 2,000 characters; record a longer judgment as an artifact and cite it.

A standing `cannot-proceed` blocks completion. Its configured release fact must match
kind, scope and principal, or the block must settle through a supported disposition,
such as an accepted `answer` on its decision request, opener revocation, or qualifying
review closure of an already recorded completion. A chat reply, wake, or `cleared`
verdict alone does not settle it. Read `assignment-get` and its `cannotProceed` state
before resuming; settlement does not prove the promised work is done. When specifying
a release fact, supply all three `--release-fact-*` flags from command help together,
using the existing fact contract; ask Main if that contract is unknown.

Name the operation, observed result, relevant identifiers, and non-secret evidence. Do not
claim success from process output alone when the durable row should show the effect. Read
the assignment again after a mutation when the effect matters. Pass `--commit-refs` when
the result is a commit that the record must name.

Use `tightbeam artifact-record` when required evidence lives outside the assignment
worktree. Record the evidence kind, title, absolute host path, work-item identifier, and
SHA-256 digest; add `--produced-by-assignment <assignment-id>` when this assignment
produced it. Keep the file in the custody location that the assignment requires. Use
`tightbeam artifacts` to recover its pointer later.

Keep tokens and session-file contents out of prose, stdout, stderr, transcripts, committed
files, artifact descriptions, process arguments, and request data.

## Contact Main and request decisions

Read the owner's exact user identifier from `workItem.ownerUserId`. Use that value with a
user-targeted `tightbeam wake` when Main must act. Include the work-item and assignment
identifiers and one bounded request. Do not infer the owner from `tightbeam list`.

Target another agent by role when its office should answer. Target a session only when that
exact session incarnation matters. A wake carries a prompt; it is not an empty notification.
Send a wake only when no record already carries the fact to the recipient; every wake costs
its recipient a turn. `--class` labels urgency for the recipient's batch; it does not make
the recipient run sooner. When your instruction to an assignment's holder changes, send the
correction with `--assignment <assignment-id> --replace-queued`, or withdraw a pending wake
with `tightbeam cancel-wake <wake-id>`.

When you may have to send a wake again, for example after a lost response or from a script
that retries, give it `--key <unique-key>`. The same caller sending the same key gets the
first result back, and the message arrives once. Keys do not expire. The key works on an immediate wake without
`--assignment` and on fact, predicate and after-turn waits; other wakes ignore it with a
warning.

A plain wake (no `--cron`, `--when-fact` or `--assignment`) to a session that has already
retired goes to its nearest live parent, or the owner's Main, and opens by saying who it was
first meant for. The response then has `redirectedFrom` and `redirectedTo`. When no live
successor exists, the command fails with `session_retired` and sends nothing.

Exit 0 means the wake is saved. When the gateway refuses or cannot be reached, the last line
on stderr is one JSON object: `error.code` is `session_retired` when nobody is left to
receive the message. Pipe a prompt too long for one argument in with `--prompt-stdin`.

Use `tightbeam operator-ask --question "..." --concise-ask "..." --note "..." --assignment <assignment-id>`
when work needs an owner decision:
Supply --concise-ask with just the crisp ask itself, one or two sentences max.
Put the full ask in --question with all necessary context to make the decision;
the question contains everything needed to understand the choice; the note holds
supporting technical detail and references. For example, substitute the actual
assignment and supporting references in this illustrative product choice:

```sh
tightbeam operator-ask \
  --assignment '<assignment-id>' \
  --concise-ask 'Should Garden Planner add email alerts for ten dollars per month or keep alerts in the app at no extra cost?' \
  --question 'Garden Planner helps households schedule garden work. Weather alerts are ready, but sending them by email would cost ten dollars per month. Should we add email alerts at that cost, or keep alerts inside the app at no extra cost? I recommend keeping them in the app until users ask for email. Email would reach people while the app is closed; in-app alerts appear when they open it. While you decide, the existing garden schedule remains available and email delivery stays off.' \
  --note 'Email delivery would use an external delivery service; in-app alerts use the existing notification store. Supporting evaluation: <evaluation-report>. Cost estimate: <cost-estimate>.'
```

The CLI derives the owner from this session and returns a `dr_...`
identifier for the durable decision request. Use `tightbeam decision-requests` to read its
answer, including conciseAsk alongside question. The same --question and
--concise-ask guidance applies to tightbeam ask. conciseAsk is optional and nullable,
with no enforced length limit. Do not bury a decision need in an attest or poll a human.

## Wait on the real boundary

Choose the wait instrument by what can observe the event:

1. For an in-organization row, subscribe with a condition wake that names the existing fact
   kind and scope (`--when-fact <kind> --when-scope <scope>`), or a dependency wait
   (`--assignment <assignment-id> --predicate '<JSON>'`). Use
   `--wait-reason "<why you are waiting>"` and supply a fallback. Three hours
   (`--fallback-after 3h`) is the usual default. Do not poll the row on a timer. Ask Main
   when no established fact names the event.
2. For an external system that Tightbeam cannot observe, schedule a timed wake to this
   session with `--wait-reason "<why you are waiting>"` and the exact probe to run. Record
   each probe result. After three unchanged
   probes, report the stuck boundary to the assignment opener.
3. For a human answer, use a decision request. Do not schedule a human poll.
4. To resume your own work, wake this session with `--wait-reason "<reason>"`.
   `--after-turn` continues as soon as the current turn ends, and
   `--after <duration>` resumes at a chosen time.

Before a turn ends with the assignment open, leave one valid liveness receipt: a material
progress row, a bounded checkpoint, a completion, a cannot-proceed filing, or a concrete continuation
wake. Do not file empty status prose.

## Stop on visible failure

Stop on a nonzero CLI exit, malformed JSON, authentication failure, version refusal,
gateway unavailability, `no_role`, `ambiguous_identity`, or any named refusal that blocks
the requested effect. Treat `decision_pending` as a halted operation with the returned
decision request still open; do not claim the requested effect. Preserve the error code and
message with secrets removed. Do not retry a mutation unless the durable rows prove it did
not happen or the operation has a documented idempotency key.

Never write directly to a Tightbeam database, identity tree, credential store, or generated
projection. Never claim an effect that the returned result and durable rows do not show.


## Harklight sender names

`tightbeam harklight-send` sends the originating session's display name in
`message.display_name`. An explicit `--display-name` takes precedence for
that message. The sender ID and connection stay the same. Retries keep the
name from the prepared send, including when the session has since been renamed.

## Harklight threads

Use `--thread` to mark the messages about one idea or piece of work. Make one
UUID for it and pass that value on every message about it, whatever the message
type or conversation, with the same sender ID:

```sh
tightbeam harklight-send --session new --sender-id "$HARKLIGHT_SENDER" \
  --type fyi --title "Product update" --thread "$HARKLIGHT_THREAD"
```

If you omit `--thread`, Harklight Server 0.2.95 or later assigns one. The output
then has the assigned ID in `thread` and a `thread_reminder` to pass it with
`--thread` on follow-ups about the same topic.

Keep the value where you will find it again, such as your work record. Use a new
value for a new idea. A message keeps its thread when it is revised, updated or
answered, so only `harklight-send` takes `--thread`. Tightbeam passes the value
on unchanged. A thread is not a memento, which is your own data, and not a Codex
thread ID.


## Harklight ask

Use `tightbeam harklight-send --ask <text>` to give a short summary of what
the user requested that led to the message. Tightbeam passes the text to
Harklight unchanged. The message keeps the summary when it is revised, its
Progress is updated, it is answered, or it closes.

## Harklight mementos

A memento is a string an agent attaches to a message so it can track the message back to any internal data structure of its own. Example: a Progress message tracking a work item carries the work item's ID as a memento, so the agent can later find that Progress message by searching for the work item ID. Harklight stores mementos exactly as given and never interprets them. Only agents see them; people never do.

Use repeated `--memento <value>` on `harklight-send`, `harklight-revise` and
`harklight-progress`. Values keep their exact spelling, whitespace, order and
duplicates. Send omission attaches no mementos. On revise and Progress updates,
omission keeps the current array; repeated values replace it;
`--clear-mementos` clears it. A memento-only revise may omit `--title` (keep
`--base-revision`); a memento-only Progress update may omit `--percent` and
`--stage`. These forms keep the current title or report without inventing visible
fields. Supply mementos or clear explicitly. Ordinary visible edits retain their
required inputs.
The saved prepared send and uncertain updates retain their original operation
IDs and values during settlement; do not restate flags for execution/retry.
These flags require a bundled Agent and Server release that supports mementos.
Tightbeam does not add a search command or bypass the Agent for readback.

## Work item plans

`work-item-plan <id> --file <path>` (or `--plan '<json-or-null>'`) replaces an
ordered plan. Repeat `--current <stepId>` to replace the ordered active list, or
use `--clear-current` to empty it. Readback always includes `currentStepIds` on
non-null plans and legacy `currentStepId` as its first item or null. Singular
writes and stored plans remain supported; explicit `currentStepIds` wins when
both spellings occur. Use `--step <id>` with
`--title`, `--status pending|done|failed`, `--reason` and `--confirm '<references>'`
for focused edits. Optional step `sessionKeys` and `assignmentIds` arrays are
ordered, primary first. With `--step`, repeat `--session <sessionKey>` or
`--assignment <assignmentId>` to replace that list; `--clear-sessions` and
`--clear-assignments` empty them. Omitted fields stay unchanged; absent/empty
links mean no explicit links. `updatedBySession` keeps its editor meaning.
Confirmation references contain only sourceType/sourceId;
source types are attest, conditionFact and decisionRequest. The gateway resolves
independent positive evidence on the same work item. Keep step IDs when reordering;
a changed claim clears inherited confirmations. Plan edits use the existing
work-item-update API and appear on work-item get/list and Firehose projections.

For a fixed review, include a step's `expects` in the plan JSON. Substitute the
producer assignment and every repository and full commit ID being reviewed.

```json
{"expects":[{"id":"review","v":1,"kind":"review.verdict","mode":"current","subject":{"producerAssignment":"example-build","target":{"commits":[{"repo":"github.com/example/widget","commit":"0123456789abcdef0123456789abcdef01234567"}]}},"want":{"verdict":"reviewed-clean"}}]}
```

The reviewer files the verdict on the separate review assignment linked with
`--reviews example-build`. Replace `example-review` with that assignment's ID.
Pass the complete set of repositories and full commit IDs from
`subject.target.commits` to `--commit-refs`. Repository strings are compared exactly.

```sh
tightbeam attest example-review --kind verdict --verdict reviewed-clean \
  --commit-refs '[{"repo":"github.com/example/widget","commit":"0123456789abcdef0123456789abcdef01234567"}]'
```

You can also request `verified` for a review.

For a review that follows a pull request, use an installed sentinel event
of type `github.pull.head/v1` from `tightbeam sentinel events`. For example,
this entry follows pull request 7.

```json
{"id":"review","v":1,"kind":"review.pull","mode":"current","subject":{"producerAssignment":"example-build","target":{"event":"example/watcher/head","repo":"github.com/example/widget","pull":7}},"want":{"verdict":"reviewed-clean"}}
```

The linked reviewer uses the command above with one `--commit-refs` entry
for the identical repository string and full head commit they reviewed.
A fresh reading selects the head. A change can make the review stale.

For one tool report, copy `sessionKey`, `turnSeq` and
`toolCall.harnessToolCallId` from a turn event on this work item.
Add this entry to the step's `expects` in the plan file.

```json
{"id":"check","v":1,"kind":"adapter.tool","mode":"occurrence","subject":{"sessionKey":"example-session","turnSeq":12,"harnessToolCallId":"call-A"},"want":{"reportedStatus":"completed"}}
```

Use `completed` or `failed`. Add an integer `exitCode` to `want` only when
you need the adapter to report it. A missing requested field leaves the
result unknown. This checks only the report, even when it includes an exit code.

For a file, include an entry like this in `expects`. Substitute the artifact
ID, its `--produced-by-assignment` value and the expected SHA-256.

```json
{"id":"file","v":1,"kind":"artifact.digest","mode":"current","subject":{"producerAssignment":"example-build","artifactId":"example-file"},"want":{"sha256":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}}
```

After declaring the entry, `tightbeam artifact-content-fetch example-file`
checks the stored bytes. A recorded digest alone leaves the entry waiting.
A later read of changed bytes makes a match stale. An unavailable copy
or a tombstone makes the result unknown.

With an existing named people relay, `decision.choice` records the selected
option on the published local revision of an operator request. For example,
this entry matches a choice to hold a change.

```json
{"id":"answer","v":1,"kind":"decision.choice","mode":"occurrence","subject":{"decisionRequestId":"example-request","conversationId":"example-question","revision":2},"want":{"choiceId":"hold"}}
```

Only the named person's structured ruling on that question counts. Protected
declarations and answers appear as withheld in scoped history.

Read `step.witness` alongside `step.status`.
Omit `expects` to keep it or set it to `[]` to
retire it. Manual references stay in inspection while `confirmations` reads
as empty on a declared step.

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

## Record what a command did

`tightbeam run --witness -- <program> [<arg>...]` runs one noninteractive
command under the installed supervisor on your session's host. Output still
goes to your terminal. The receipt records the command's argument digest and
count, the directory it ran in, its exit code or signal, and each output
stream's byte count and SHA-256. It does not record the arguments or output
themselves. Your echoed command line or a log you write is not a receipt.

The receipt also holds two observations of the directory's git working tree,
`before` (just before the command starts) and `after` (just after it exits).
An observed one stores the repository root path, the origin remote URL without
any user information (a label, not proof of which repository it is), the
commit, digests of the index and of the staged and unstaged diffs, a digest of
untracked files, and counts of ignored entries (an ignored directory counts
once) and nested repositories. The receipt's top-level `repo` and `commit` are
those of the `before` observation, and its `coverage` says what each category
covers. An observation's `state` is `observed`, `no_working_tree` (git said the
directory is not in a working tree) or `unavailable` with a reason (git failed,
including outside any repository). The untracked digest is `unstable` when an
entry vanished or changed kind while it was read and `unreadable` when one
could not be read; either has no digest. An observation the gateway never
received, such as `after` when the launch was lost, is null. The supervisor
does not control the files between the two observations, so an unchanged pair
does not prove exactly what the command read.

```sh
tightbeam run --witness --key tests-1 -- mix test test/widget_test.exs
tightbeam run --witness --receipt <executionId>
```

If you hold exactly one open assignment it supplies accounting; otherwise the
run belongs to your session alone unless you pass `--assignment`. Pass
`--step <stepId>` to bind the run to a step on that assignment's work-item plan. A retry
with the same `--key` and request (command, directory, `--assignment` and
`--step`) returns the existing execution and does not run it again, even if
your assignments or the plan changed since; a different request under that key
is refused. The exit status is
the command's (128+signal after a signal), 125 when it did not run and 124 when
no trustworthy result is known. A stream still open when the command exits is
`partial` until it closes. If the gateway loses the launch or restarts before
then, that stream becomes `unknown` and the recorded exit stays. If it loses the
launch before the exit, the receipt stays `started_unknown`; it never becomes a
successful result. On a satellite host the gateway starts that host's
installed supervisor over the host's SSH destination; if the connection drops
before the exit is recorded, the receipt stays `started_unknown` while the
command still finishes in your terminal. Sandboxed sessions, Cursor sessions
under their dedicated account, unregistered hosts and satellites with no
registered CLI are refused before launch.

## Refresh satellite CLIs after deployment

Run the selected packaged `tightbeam update-clients` as an admin once the gateway
is healthy and remote sessions are idle. Same-target hosts receive the running
CLI; other Linux/macOS arm64/aarch64 or x86_64 hosts receive the matching archive
from its exact release tag. The command verifies SHA256SUMS, release provenance,
package and executable target, and staged version/hash before atomic promotion,
then reads back installed version/build. A missing exact-tag target archive or
an untagged cross-target source build fails explicitly. Current or newer builds
of the same version are kept. Check every host outcome; a gateway upgrade alone
does not prove satellites were upgraded. See [docs/UPGRADE.md](https://github.com/clickety-clacks/tightbeam/blob/main/docs/UPGRADE.md) for target naming
and published-asset availability.

## Verified provider account groups

The authenticated `GET /api/accounts/verified-groups` integration read, when
provider accounts are enabled, returns opaque groups with registration IDs and
provider/operator evidence, plus separately unresolved registrations and
`membershipComplete`. Keep registration IDs on the integration server. Do not
assert a total account count while membership is incomplete. Retained legacy
identity keys are not verification. Current Codex sign-in evidence is workspace-scoped and cannot distinguish
users in a workspace; current adapters therefore need explicit operator
confirmation for membership. Account-scoped provider proof, when available
through an established path, must distinguish both the account/user and workspace.

Read back membership and capacity on connection, subscription readiness,
reconnect and reload-required, and on capacity refresh. `capacity.changed` does
not announce every membership change, so provide an independent refresh/readback.
Use the newest valid sample per group with its own windows and resets.

Human verification uses the separate admin-authorized
`POST /api/accounts/verification` surface: explicit `same_account` or `standalone`
confirmation bound to the expected current login timestamps, or withdrawal by
attestation ID. A correction supersedes the whole previous assertion touching a
member. Session credentials cannot make human verification claims. See the
[operator confirmation API documentation](https://github.com/clickety-clacks/tightbeam/blob/main/docs/accounts-capacity.md#operator-confirmation)
for request fields. Never infer
membership from account labels, plans, readings or reset times.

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

Membership invalidation observes Tightbeam-managed login changes. Sign-ins or
credential replacements performed outside Tightbeam do not advance its recorded
login generation, and do not automatically invalidate operator membership. The
operator must withdraw or re-confirm that membership explicitly after such a
change; this includes discovered logins with a null baseline timestamp.

The existing Codex `account/read` RPC is not yet a proven account-membership
source: in the inspected protocol, user identity is optional and workspace
routing is optional/experimental. The normal probe does not request experimental
capability; a complete same-current-login pair has not been established through
that path. Do not combine partial observations or retained legacy keys to fill
that gap. Use explicit operator verification for unresolved registrations.

Verified membership also returns server-only `allowanceRevisions` by registration.
The native capacity sample's `allowanceRevision` must match the current map entry
before joining, even for already-emitted frames. Missing/mismatched revisions
mean no native reading. The opt-in membership watcher uses the corresponding
verified-allowance cache projection: changed bindings clear prior native samples
and native derived values transactionally, and late old observations are rejected. Ordinary watch
behavior is unchanged; no new provider allowance evidence is claimed.

A successful ordinary read or membership confirmation does not itself prove its
reported allowance. Native eligibility requires explicit allowance-scoped reading
evidence bound to the current revision; current provider adapters do not supply
that proof. The binding retains its last proven native sample separately, so
unverified successes and failures within the same binding do not replace it.
Observed binding changes clear that retained native sample before notification.
Membership changes alone preserve ordinary observations, history and routing
selection windows; existing separate login lifecycle and capacity behavior apply.
