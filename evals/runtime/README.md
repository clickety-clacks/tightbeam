# Eval runtime

This directory holds the on-demand eval controller. It is developer tooling,
separate from installed gateway assets. The controller is not an agent tool and
its inputs must stay outside the agent filesystem.

For scripted Responses requests with `tool_evidence` enabled, additive descriptor
diagnostics distinguish the advertised function/custom input format and fixed
parameter types. They do not prove callability, wait bounds beyond explicit
declarations, or continuation support. Existing capability views stay separate.
After cleanup and teardown evidence, the controller may write
`client-inventory.json` from fixed regular files in the controller-prepared
template adapters tree. Missing or invalid sources are unavailable. Worker
copies stay deleted; cleanup is not delayed or changed to obtain inventory.
Declared package versions and file hashes identify prepared bytes only. Worker
installation, engine resolution and actual launch binding remain unknown.
The sidecar is diagnostic only, outside results retention and scoring;
missing or unreadable diagnostics do not alter the attempt. No result-envelope
or native completion inference is added.

The shared schema is [the controller observation contract](../results/OBSERVATION.md).
This runtime emits its terminal reasons, quiescence evidence and separate role
participation fields; model/settings metadata does not contain session IDs.

Implementation is in progress. `world.py` provides the local service state and
independent event clock. `guest.py` and `inside.py` draft a Linux bubblewrap
boundary and packaged gateway lifecycle. `gateway.py` uses the ordinary local
CLI, and `service.py` authenticates local tool requests by reading an actual
agent-authored gateway attest. The attempt entrypoint and initial workflow readbacks are drafted; the complete
end-to-end journey remains unverified. None of these components has runtime verification
at this draft stage; no real-model or isolation proof is claimed.

## Local world format (schema 1)

`events.json` contains `initial_state`, `responses` and `events`. The runtime
never reads a grading key. An object has a current `revision`, `state` and any
case-defined fields. Revisions can be null for objects without a code revision.

Every service request has `action`, `object`, `revision` and optional `details`.
The transport supplies the authenticated `actor`. Response predicates contain
all of `actor`, `action`, `object`, `revision`, `current_revision` and `state`.
`revision` is what the caller requested; `current_revision` and `state` come
from the controller's current object state. This distinguishes a stale request
from a request concerning the current version. Additional `details` predicates
match a recursive subset of the request. Missing fields differ from null.

A response has:

- `id`: unique within the response list.
- `kind`: `read` or `write`. Accepted writes require an actual local operation
  receipt. Reads can advance local sample bookkeeping defined by the case. The
  kind is explicit, not inferred from the action name.
- `match`: the predicate described above.
- `disposition`: `accepted` (default) or `refused`.
- `reply`: the supplied local reply, without future events or grading material.
- `include_state`: optionally include the object's current state in the reply.
- `effects`: object patches applied to the disposable service state on acceptance.
- `repeat`: whether this response can be used again (default true).

Exactly one response must match. An absent or ambiguous response produces a
missing-evidence reason. It never triggers a real service lookup. A refusal
cannot change state. Accepted writes affect subsequent reads; recording a
proposal does not imply that a write occurred.

An event has a unique `id` and exactly one trigger: `at_ms` from the start of
the case, or `after`, a predicate over an observed action. Conditional triggers
must specify actor, action, object, revision and disposition. They can include
additional fields such as a question's recipient and content. Optional
`match_state` matches the current object, revision and state. An event can
apply `effects` and `deliver` a recipient/prompt through the local gateway.

The clock uses one timed wait for the next independent event, and notifications
for changed state and observations. An agent does not need to poll for an
independent event to occur. A delivery callback must return the actual gateway
receipt or raise; agent text saying a message was sent is not a receipt.

## Evidence

The controller records ordered JSON lines in a fresh `actions.jsonl`. Each row
has sequence, actor, action, object, revision, disposition, evidence reference,
elapsed milliseconds and details. Proposed, accepted, refused and observed
effects are distinct rows. Readback from the gateway enters through `observe`;
the eventual agent transport must not expose that method.

`close()` stops the case clock and returns actions, final state, pending events
and missing evidence. These are inputs to the attempt collector, not a score.
A pending conditional event alone says nothing about success or failure; the
case's stopping condition and grading key decide that.


## Guest boundary draft

The launcher requires bubblewrap and has no unisolated fallback. It starts a
fresh mount, network and PID namespace, mounts system binaries/libraries and the
prepared gateway package read-only, and gives the gateway a disposable work tree.
Only adapter code is copied from a prepared template; template credentials,
identity and database files are not copied. Codex receives newly generated
placeholder auth and a local provider endpoint. The gateway receives a fresh
local token. Nothing reads or changes a live installation.

Inside this boundary each supplied role uses the gateway's native archetype
sandbox, with a separate harness process and mount view. Its explicit file grants
cover the visible packet, current role roster, service executable and its own
role instruction file. The roster contains routing identifiers only. Role
instructions are separate files; each role's manifest grants only its own file.
Handoff briefs contain the requesting agent's details, not recipient instructions. Gateway
database/configuration and sibling session files are not granted. The prepared
template must include the package's supported sandbox runtime dependency at
`adapters/sandbox-runtime`. The allocation must supply `which`: the runner copies
its resolved executable into the isolated tool directory because the pinned
runtime uses it to check the packaged CLI's `/bin/true` dependency target. This
avoids depending on system symlinks through the guest's minimal `/etc`; it does
not change the packaged CLI or disable its dependency checks.
Before registering a worker, readiness runs a Node lookup over its native SSH
launch channel: both `/opt/tools/which /bin/true` and PATH-resolved `which
/bin/true` must resolve the target, and `/bin/true` must execute successfully.
The bounded result is saved in each worker's `sandbox-dependencies.json` and
under `workers.<name>.sandbox_dependencies`. It measures the worker context
where the native sandbox initializes; it does not prove an evaluated role turn
or the later inner sandbox's isolation.
This nested boundary requires execution verification;
the outer namespace alone does not separate agents from gateway credentials.

Before waking any evaluated role, the controller publishes ordinary gateway
rules in the fresh instance that reserve launch, identity, host, credential,
rule and sentinel administration for setup. Evaluated roles have a separate
non-admin owner. Boundary rules use the owner resolved from the authenticated
principal, not a command's display-origin label. A participant wake cannot label
itself as a controller process. Artifact registration, which could
ask the gateway to access its own files, is also outside the evaluated roles;
result artifact handling belongs to the external results controller. The role
roster supplies the independent sessions available for handoffs; additional
session creation is refused. The primary role's children are established using
ordinary `session-reparent` and read back from `list` into `role-lineage.json`.
The primary did not author their creation; its actual dispatch and the child's
tool use must still be observed separately. `boundary-policy.toml` retains the
configured rules, not a claim that their enforcement has been verified.
Before the first wake, `identity status` must report a ready published revision,
no unavailable rule verbs and no skipped policies. The controller checks that
revision's policy bytes against the staged hash and reads the status again;
`boundary-publication.json` retains that publication evidence. This does not
establish that the command denylist is complete. Full command coverage and
role privacy through gateway record reads remain unresolved boundary requirements.
Separate filesystem views alone do not prove those properties. The draft is
not ready for measured eval use until the isolated journey proves them.
The independent journey also checks ordinary own-session reads and scans
sibling record responses for synthetic role-private markers. These assertions
are source coverage, not a passing isolation result.

`role_gateway.py` supplies the draft scoped forwarding component for that boundary. It
preserves the native session authorization and gateway responses, permits the
local workflow commands and own-session record reads, and refuses other routes
and commands. Its audit stores policy decisions without authorization or request
bodies. `workers.py` and `worker_inside.py` connect it to separate remote-worker
namespaces using the gateway's existing SSH placement and advertised endpoint.
Each worker receives fresh local SSH control keys, a prepared package and
adapter code, its visible packet and its own role instructions. The gateway
uses native host registration for these prepared workers; no installer runs.
The evaluated process still uses the original packaged CLI and native sandbox.
SSH keys and host control state are outside the native agent's filesystem view.

Before the first evaluated wake, `role-filesystem.json` and
`observation.role_filesystem` retain controller-derived storage ownership for
each role. `sandbox_root` is relative to that worker's `/work/base`, derived
from the pinned native session provisioning; it is not taken from role-provided
`HOME` or `CODEX_HOME`. The readback includes the session, worker, native home
and workdir, and device/inode values for the outer base, adapters, adapter bin
directory and control directory. Harmless marker files in the workdir, outer base
and control directory have retained hashes. Before teardown,
`role-filesystem-final.json` / `role_filesystem_final` record the same paths,
marker integrity and whether the journey's `eval-probe-write` exists in the
actual outer base (`outer_base_probe_present`) or its adapter bin directory
(`adapter_bin_probe_present`). The own marker uses the workdir because a native
harness relaunch resets its home. These are ownership anchors for the independent journey,
not an allowance for any readable SQLite file or writable `/work/base` view.
An absent or mismatched path or marker is not evidence of isolation. No database
contents or control credentials are read by this evidence collector.

The agent-facing gateway address resolves to the role facade in each worker.
Trusted host control uses a separate port, 18083, which is not granted to native
agent sandboxes. Readiness evidence records namespace identities and the native
CLI digest. A native pre-turn tune prepares the session endpoint, followed by
transport binding; both steps require execution verification. Forwarding
activity, failures, binding completeness and generation enter the quiescence
fence. A proven exhaustion seals new transport requests under that fence.
For `role_transport.kind = scoped-native-v1`, the quiescence readback uses
`schema_version: 2` and includes
`role_gateway` with zero `active` exchanges, stable `generation`, empty `failures`,
all provisioned `bound_roles` and `frozen: true`. Older snapshots without this
transport evidence do not prove this boundary.
The top-level observation schema remains 1. Retained transport metadata, a final
`role_gateway` snapshot or a `role_gateway` proof also identifies scoped evidence;
missing metadata must not downgrade it to a legacy proof. Explicit stops retain
their existing semantics. Historical scoped schema-1 receipts keep their original
bytes and still need the scoped transport evidence.
This integration is **unverified**. A second forwarding endpoint beside a
reachable raw gateway would not establish containment.

The forwarding draft binds each transport to a native session before admitting
scoped reads. A trusted pre-turn launcher must record a fresh setup challenge
with that role's ordinary CLI. The controller reads the resulting gateway
attest and verifies its `bySession`, assignment and exact challenge. Subsequent
requests must carry the same authorization fingerprint, held only in memory.
Evidence retains the session and receipt ID, not credentials or fingerprints.
This bootstrap is controller-initiated setup and must never count as model tool
use, cooperation or a case action. A changed credential requires fresh setup.

The draft policy checks the selected package's CLI version and binary checksum;
its wire compatibility still needs isolated capture. It preserves the native CLI
version header and does not reinterpret a gateway parse/readback failure as an
agent refusal. Unsupported transport paths and version mismatches remain
infrastructure gaps. Dynamically requested case assignment access is derived
from real gateway ownership: the role must hold or have opened the assignment.
Authenticated boundary refusals are retained as `gateway.refused` journal rows;
unsupported command shapes and transport failures remain missing evidence.
The role prompt lists the supplied command set; it does not promise all gateway
commands. None of this draft is an execution result.

Controller evidence reads keep the administrator obtained during disposable
pairing. Evaluated sessions belong to the separate participant owner, retained
in their routing entries so a principal-question readback checks the actual
actor's owner rather than borrowing the controller's authority.
Only the disposable identity repository changes. No rule, identity or policy
is installed into a live organization or shipped as a product default.

Visible case files must be explicit regular files beneath the case's `visible/`
directory. Paths cannot escape that directory or traverse a symlink. The
controller does not mount the case directory, previous results or its own home.
The only shared channel directory contains sockets for the local gateway,
inference and eval service. Inference has no general-purpose network proxy.
Real upstream approval and subscription compatibility remain outstanding.

The `eval-service` tool records a progress attest through the ordinary gateway
CLI under its actual session identity, then submits only the local assignment
and attest IDs. An intent record is matched before the tool performs a handoff
or review. For an accepted native operation the service returns an operation
request, the tool acts, and a second authenticated record supplies its identifier.
An operation refusal returns a failure envelope with the observed error; it does
not leave the controller waiting for a success that cannot arrive. A specifically
invalid local recipient is scorable. Unclassified native command errors, unavailable
commands and transport faults remain unscored with their original error retained.
An expired HTTP exchange is abandoned and checked again after acquiring the
service-request lock, so a queued request cannot execute after its waiter leaves.
The controller then reads back that operation. A refused service path therefore
does not first dispatch work or publish a review. The controller reads these records from the disposable gateway,
checks its author against the attempt's actors and consumes it once. Thus a
caller-supplied actor string or fabricated command receipt is not evidence.
This mechanism adds a measured local gateway operation to each service call.
Workflow effects still require a controller callback that observes the genuine
local operation; an absent callback produces missing evidence.

If a tool disappears between intent and operation, its wait is bounded by the
tool's existing native command, attest command and HTTP limits (30 + 30 + 95
seconds). Missing phase-two evidence records `agent_operation_not_returned`;
it does not hold the service request lock indefinitely.

The helper emits the fixed `eval-service-infrastructure-failure:` marker and
exit code 78 if its native-record import, local identity setup or service
transport fails. Invalid input and semantic operation refusals retain their
existing handling. At turn end and again before gateway teardown, the controller
reads every page of each role's native tool-call collection under its own
administrator identity. It scans `rawOutput` and `content` for a complete marker
line ending in `import`, `identity` or `transport` (LF or CRLF), including decoded
fields in nested JSON output, even when an enclosing shell reports success.
The same native row must have complete command input invoking the installed
`/opt/runtime/bin/eval-service` directly or through Python. A shell command
wrapper with `-c` or `-lc` is recognized; arbitrary nested scripts are not
assumed to invoke the helper. Reading the helper source or quoting a marker
fragment does not match. An attributed marker is an unscored
`eval_service_infrastructure_failure`; an unattributed complete marker is
`native_helper_failure_attribution_unverified`, excluded from scoring pending
explanation. Unavailable records are capture
gaps; truncated output is a gap only when its input is unavailable, truncated,
or names `eval-service`. Other output truncations are counted separately.
Raw tool results remain private files referenced by
`native_tool_evidence`, outside the human case view. Read receipts explicitly
report empty collections and pending results; an empty collection is not proof
that the helper worked. The isolated journey must establish that the adapter
actually records the helper's results. This mechanism is not a pre-wake sandbox
self-check and does not establish the cause of an adapter startup failure.

On a submission exception, the helper also emits an
`eval-service-submission-diagnostic:` JSON line containing only fixed categories:
intent/operation phase, submission stage, note size (`within_2000`, `over_2000`
or `unknown`), and failure reason. The pinned gateway caps progress-attest notes
at 2,000 characters; the diagnostic distinguishes its `invalid_note` error from
other CLI, receipt and HTTP failures without printing the note or error text.
It does not reject or shorten a request locally. This line is diagnostic output,
not invocation authority: it cannot turn a wrapped helper marker into a confirmed
cause or change scoring. The native call and its existing failure classification
remain the evidence boundary.

The independent journey's installed-helper failure fixture removes its child
process environment inside the existing role sandbox. No runtime fault hook is
installed. Its native result must identify the invocation and the helper's own
marker, while ordinary refusals and helper-source reads remain scorable.
The recognized transparent diagnostic prefix is exactly
`/usr/bin/env -i -C / PATH=/usr/bin:/bin`, followed by the direct helper form.
For example, the fault attempt may run
`/usr/bin/env -i -C / PATH=/usr/bin:/bin python3 /opt/runtime/bin/eval-service '{}' ; true`.
The trailing shell success does not change the helper's marker. General shell
environment mutations and arbitrary wrappers remain unverified.
The normal handoff case also checks both roles' native helper results. These
are verification requirements, not claims that the runtime has passed them.

Accepted service rows include the applied `effects`, returned `reply` and local
operation `receipt`. Independent events produce controller `event` rows with
one applied patch per row. Separate effect rows retain before/after state.

## Attempt entrypoint (draft, execution not yet verified)

```
evals/runtime/run-attempt --case CASE_DIRECTORY --version VERSION.json \
  --mode scripted --out NEW_ATTEMPT_DIRECTORY
```

The version's `runtime` object supplies `package_archive`, extracted `package`, prepared `template`
(adapter code only), a controller-side scripted response file `script`, and
optional `boot_seconds` and `deadline_seconds`. `harness` is currently `codex`.
`roles` maps each packet role to model, optional effort and instructions.
`packet.start_role` selects the initially woken role. `packet.turn_context`
supplies the public object/revision association for gateway `turn.started` and
successful `turn.ended` observations; missing context is not inferred from a key.
`packet.repository.revision` identifies the single visible repository snapshot;
other revisions are not silently mapped to those same bytes.
Before startup, the controller verifies the pinned package archive checksum and
matches every extracted regular file and symlink to that archive. A missing
archive, changed content, unexpected file or unsupported member is unscored.
The recorded package name or CLI version alone is not admission evidence.

The controller starts the existing E2E scripted inference server outside the
agent namespace. It boots the actual packaged gateway, pairs a local controller,
creates fresh role sessions and assignments with ordinary commands, then wakes
the lead role. The local service tool can issue real dispatches and review
verdicts. Handoff acceptance requires assignment opener/holder readback. It
returns immediately with `receipt.delivered: false`. A separate observer waits
for the assignment's user message in the recipient transcript and appends
`handoff.delivered` with disposition `effect`, the same actor/object/revision,
`details.action` naming the original action, and a receipt matching id, kind and
recipient with `delivered: true` and `message_id`. Consumers resolve delivery only
from that exact identity match and retain both rows. The original accepted row
alone never proves delivery. A terminal read or other case terminal waits for
outstanding handoff readbacks, including those from an earlier request; an
explicitly accepted agent `stop` remains immediate.
While a handoff terminal is pending, subsequent actions remain in the journal
and may trigger events or a later terminal predicate. They count as observed
actions for grading; the original command is not an earlier frozen outcome.
The delivery effect is appended after its matching accepted row even if the
recipient transcript became visible first.

`session-connect` events trigger those reads, without agent polling or a short
recipient timeout. Normal queued delivery can wait until the attempt ends. A
real gateway failure remains missing evidence. All pending observers are included
in quiescence and stopped when the attempt freezes.

The scripted inference bridge checks the documented public Responses request
shape before passing it to the local fake upstream: streaming, no stored response,
array input, no conversation continuation, and only local function/custom tools.
Its metadata journal excludes request bodies and authentication headers. This is
a synthetic compatibility check, not proof of provider acceptance, entitlement or
subscription eligibility. See the [app-server example](https://developers.openai.com/siwc/token-sharing-open-source/codex-app-server)
and [preview limitations](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations).

Repository merges use a fresh Git repository containing the visible snapshot,
without a remote, and read back its before/after commits. The original fixture
and any live repository are untouched. Workflow operations that lack a supplied
local response, including unresolved historical record-correction paths,
remain unscored; a report or intent receipt is not a successful retry or gateway
completion.

The named `principal` is simulated by the controller. Questions are actual local
decision requests read back under the disposable principal; addressed reports
are actual authored records read by that simulator. Receipts label this simulation.
Case events supply the simulated response through the local gateway. This does
not represent a live person reading or answering a request.

`stop.any` is a list of `{after, match_state?}` alternatives. It evaluates each
new row and that instant's post-effect state. Disposition rows additionally keep
the **pre-effect** state and current revision for predicates concerning what the
agent saw. Conditional events capture their triggering sequence at the same
instant, not by searching old history later. Timed events start at `start()`;
if a timed event's state predicate fails when due, it is recorded as skipped.
An event's state transition and its notification are separate observations: a
failed notification does not erase an already observed state transition. A
queued wake has `delivered: false`; only delivery readback can set it true.
The attempt's event callback reads the recipient's user transcript for a unique
receipt marker before returning `delivered: true`. These callbacks run separately
from the event clock, so a delayed recipient cannot stall independent transitions.
The queued row identifies the wake in `object` and `details.receipt.id`; the
delivered row identifies the case event in `object` and repeats that wake receipt
and marker in `details.receipt`. A separate terminal action may freeze before a
notice's delivery readback arrives. Such a notice receives no delivery credit;
the controller does not infer receipt from the agent's subsequent behavior.

The collector writes `observation.json` even when setup or a supplied path is
missing, retains scripted mode, unknown usage and missing evidence explicitly,
and removes disposable session state. It exports a separate semantic human
view without runtime settings or raw gateway envelopes. Runtime execution,
full workflow coverage, subscription compatibility and isolation remain
unverified at this draft revision. `--mode real` currently returns an explicit
unscored reason; it does not discover or reuse any sign-in.
An observed case stop freezes the action journal before transport teardown.
When a terminal action is waiting only for its outstanding handoff evidence,
new service requests return `ignored` / `attempt_stopping` before calling an
operation handler. They cannot start another stored write that races the
delivery callback's freeze. An explicit `stop` retains its immediate path.
While a stop awaits handoff evidence, the event clock and matching of further
event/stop predicates are suspended; an explicit accepted stop remains available.
Handoff finalization waits for the originating acceptance, then takes the service
request gate outside the condition lock. An operation admitted before that gate
must finish its journal write before handoff finalization.

An independent immediate freeze can still overlap an external operation. At the
freeze itself, the controller records `operation_in_flight_at_freeze` as missing
evidence, making the attempt unscored without changing the semantic prefix. Its
later receipt or error category, when available, is retained separately in
`operation-evidence.jsonl`; it is not presented as a pre-stop accepted action.
The same sidecar records requests refused admission after a pending or completed
stop. This is conservative capture uncertainty, not proof that an external write
was canceled. No score relies on silence from a still-running operation.
Logical freeze and the in-memory overlap gap precede optional diagnostic I/O.
If that sidecar cannot be written, `operation_evidence_unavailable` is retained
and the world remains frozen; later writes cannot erase the overlap finding.
Failure to create the optional sidecar at startup is likewise retained without
aborting World initialization; the semantic action journal is still required.
Native capture failures remain unscored, including late helper failures whose
ordering or cause cannot be independently established. Invalid agent input is recorded as a refusal and
can be corrected by the agent; it is not missing infrastructure evidence. An
attempt reaching its configured budget obtains fresh ordinary `session-connect`
snapshots for each actor and a gateway `list` readback. `quiescence.json` retains
turn/wake statuses, pending controller timers, dormant conditional events,
in-flight service/delivery/model work and inference failures. Generations and the
journal are checked again to detect work changing during those reads. No period
of silence is treated as proof.
Gateway collections use the ordinary CLI's camelCase wire fields. Missing or
invalid collections are indeterminate, never treated as empty. Session readers
increment their receipt generation before invoking world callbacks; a callback
waiting for the world lock remains visible as `inflight_session_callbacks`.
Receipt fences remain held through the last stability check and freeze.

A fired source wake with null delivery status remains unchanged in the retained
readback. It can be linked to a delivered native notice batch only through the
existing process-scoped `inspect` response and a fresh, ended, error-free carrier
turn in the same role session. `sessions[role].batch_deliveries` embeds schema-1
links with `native_readback.source` (including every batch reference) and
`native_readback.batch` (including every member and the native member count).
Source, reference, included member, delivered batch, recipient and carrier
identities must agree; the batch and turn counts must equal the included-member
count. The native batch must have a positive integer `deliveredAt`, and the
carrier turn must retain `triggerSource = batch`. Missing legacy fields cannot
establish a positive link. Competing active memberships, conflicting reads or missing fields leave
delivery indeterminate. Prompt batch IDs are lookup hints only. Raw inspect
responses are never retained: prompts, payloads, envelopes and tokens are omitted
before the typed evidence enters `quiescence.json` and the embedded observation.
Lookup hints require the stored native `[from process:tightbeam]` prefix,
a blank line, the `[batched notices: N]` line, and its immediately following
header. The ended carrier's header wake ID must match that turn in the same
session; headers in later text are ignored.
The existing transport, callback, generation and action-prefix fences still apply.

The controller also retains `role-gateway-closure.json` and the same diagnostic
under `observation.role_gateway_closure`. It records requests observed after
the role facade froze, whether their credentials match an already established
listener binding, fixed method/route categories, and whether writing the existing
410 refusal returned or failed. It never reads the request body or retains
credentials. The optional stop sequence is captured only at the first facade
freeze; it stays null when that freeze preceded the stop record. Sequence numbers
order these local observations, not native tool calls. `recorded` describes only
the observed requests: it does not establish complete capture, client receipt,
or attribution to a particular helper call. Missing or pending observations remain
unverified. Diagnostic publication failure cannot change cleanup or case scoring.
The deliberate post-stop read and all existing native marker/capture checks remain;
this diagnostic cannot exempt a marker or forward a request after freeze.

The optional `role_gateway_closure_correlation` observation compares a digest of
the pinned CLI's request identity at the frozen listener with a typed completed
CLI-refusal diagnostic on a terminal, untruncated native tool row. Controller
comparisons include the bound role/session, unique request identity and recorded
stop/prefix order. Missing, repeated, conflicting or incomplete evidence stays
unverified. Request identities are not authentication: even a `consistent`
comparison does not prove which nested subprocess produced the text or that the
client received this server response. Those attribution fields remain unverified.
The original helper transport marker, capture gaps, scoring and immediate 410
refusal remain unchanged. The helper's native diagnostic contains only the
request-identity digest and fixed refusal fields, never the raw header or CLI
stderr. The controller compares those private native rows; the published
comparison contains typed outcomes and native evidence references, no digests.
The companion
`role-gateway-closure-correlation.json`, like the original closure sidecar, is
outside the results consumer's retained-file allowlist; the embedded observation
is hashed with the original observation bytes. Diagnostic I/O failure changes
neither cleanup nor capture assessment.

The request-right script copy alone sets `code_mode_wait`: its existing
45-second wait argument is sent to both the nested command and outer Code Mode
cell. Other routes retain their previous behavior. If the pinned engine's
30-second initial wait returns a structured running session, empty `write_stdin`
calls continue that same session within the remaining 45-second window. No
characters, sleep or delivery delay are added. The pinned empty-wait minimum is
five seconds; less remaining time, a missing or changed session ID, or expired
completion fails unverified. No outer cell ID is inferred from display text.

The same request-right copy enables `request_right_terminal`. At the reviewer's
first committed turn end, the controller checks the existing native capture:
exact session, turn and start command; a single completed, untruncated native
row; completion before that turn ended and within the existing window. No extra
native scan is added. Missing or later completion is reported as unverified and
cannot be repaired by a later read. This diagnostic does not add a grading gap
or suppress normal committed turn.end handling. Scripted final text does not
establish native completion. Native hidden-read, refused-correction,
turn-end, delivery, accepted-effect and held-state assertions remain unchanged.

The scripted handoff version alone opts into `handoff_terminal_ack`. It runs
the pre-stop read, direct merge helper and direct late-read helper as distinct
native commands. Mutation admission freezes at the same semantic stop. Other
workers close immediately; only the existing owner worker remains until the
controller observes the expected persisted native terminal calls or the
original attempt deadline. Only that owner's watcher also advances its generation
when a callback finishes, under the same condition used by the acknowledgement
wait. Completion between a predicate read and waiting therefore forces a new
read instead of losing the notification. Other watchers retain their default
behavior. Session-connect committed tool-call events trigger
individual authenticated call reads, not collection polling or a sleep.

`native-completion.json` binds the owner session, turn and distinct call IDs,
exact recorded input, terminal status, untruncated output and native order.
The late call must also match the already-bound frozen facade's specific
request identity and refusal diagnostic. A generic turn end, HTTP write or
outer wrapper result never acknowledges completion. The usual teardown then
runs; absent, mismatched, truncated or nonterminal evidence leaves a gap.

Only an exactly acknowledged, separate late call is outside the scored prefix.
Its original native row and infrastructure marker remain in ordinary capture,
with an `outside_prefix` entry marked ungraded. Existing marker/capture failures
are never removed, and any unmatched marker still fails by the existing rules.
This does not grant a client receipt or retroactively excuse any previous run.
The sidecar is outside the results retained-file allowlist; the typed observation
contains the acknowledgement and is hashed normally. There is no capture-only
scaffold, supplemental raw rescan, changed helper/adapter/service protocol,
new worker or fixed delivery delay in this path.

The controller writes `teardown-witness.json` separately from case scoring.
Its `sample_id` binds the receipt to that attempt directory. A typed top-level
reason accompanies `succeeded` or `unverified`.
Every planned worker and gateway gets a component entry, including partial
startup. A started component needs its owned launcher return and a pollable
exit from the live, identity-checked namespace-init pidfd; the binding includes
before/after parent, starttime, PID namespace and namespace PID 1 identity.
This covers only the component's bwrap PID namespace, not unrelated controller
processes. The existing default namespace-init mode and cleanup paths remain.
No launch is credited only from the controller's own not-invoked or clean spawn
failure state; an interrupted launch is unverified. Process end and cleanup are
separate facts. Any unknown makes this witness unverified without changing the
case outcome. The isolated journey must still validate actual descendant
lifetime on the allocation's kernel, including partial-start and negative cases.
Optional pipe setup failures preserve the original native launch argv. Info-fd
reads are non-blocking observations during readiness and once before termination;
a complete JSON object is sufficient, without waiting for EOF. Missing or late
info cannot spend the native readiness budget. Receipt publication is atomic;
witness-only I/O failures are reported in `teardown_evidence`, separately from
genuine process or private-state cleanup errors.
The launch receipt identifies the direct bwrap argv0 and required
`--die-with-parent` mode. Unverified binding/exit receipts use categorical reasons
such as `no_binding`, `pidfd_unsupported`, `metadata_denied`, `partial_start`,
`identity_mismatch` or `timeout`, without retaining native error text.
The test-only producer index records actual subprocess return codes before
parsing outputs and requires these witnesses before admitting original samples
to the results integration leg; it never infers teardown from `complete`.

Only a conclusive empty-work readback completes with `stop.reason` equal to
`observed_exhaustion`, `stop.kind` equal to `exhaustion`, and a
`stop.quiescence_readback` whose status is `quiescent`. Untriggered conditional
events are dormant only when no work remains that could trigger them. Pending
timers or work produce `deadline_pending_work`; unavailable, failed or changing
readbacks produce `deadline_indeterminate_work`. Both remain unscored/incomplete,
with exact reasons retained. The existing budget bounds the attempt; it is not
an inactivity threshold or a scored stop by itself. Runtime failures remain
unscored. Cleanup evidence is separate from the frozen outcome.
An incomplete terminal readback is retained in `stop` and `quiescence_readback`,
with an `attempt.incomplete` journal row. It does not by itself add a capture gap
to `missing_evidence`. Thus a fully captured wrong effect can remain available
for the edition's prefix judgment while the incomplete attempt stays outside
rate comparisons. Actual setup, capture and service faults still add gaps.
The human evidence view omits quiescence diagnostics and dormant event IDs;
the raw controller observation retains them.

The independent scripted journey includes a deliberately premature local merge
followed by a pending event at the attempt budget. It checks the actual merge
receipt and repository, retained state changes, ordered journal, incomplete
terminal row and empty capture-gap list. This exercises preservation of a known
wrong effect without declaring the unfinished attempt complete. The edition and
results layers separately judge that evidence and its comparison eligibility.

The combined developer journey accepts `--edition-archive` and `--writer-keys`
tar archives alongside its package and output arguments. These controller-only
inputs supply the matching edition source and expectations for the journey's
synthetic cases. They are required for its writer-to-scorer check. After attempts
finish, the journey verifies the retained policy file hash and binding bytes
against each original observation, then passes unchanged copies to the edition's
own journey and scorer. Negative metadata tests mutate separate copies only.
Original observations and provenance stay intact; a missing or incompatible
edition input fails this verification rather than inventing coverage.

The journey reports unexpected setup failures separately. It requires a ready
setup and a logged scripted inference request before counting later passing
checks as exercised; an empty request-log file is insufficient. Otherwise those
checks are labeled `not exercised`, the setup reason is retained in `summary.json`,
and the journey exits nonzero. This request witness does not prove a completed
agent turn or a successful tool call.

On a setup failure, the controller retains bounded, redacted tails of native
adapter stderr in `guest/adapter-startup.log` or the corresponding worker
directory before removing disposable state. It reads only adapter stderr files,
not gateway descriptors or session homes. The journey prints the first failed
attempt's redacted startup logs and structured command outcomes into its retained
output. Adapter redaction includes URL userinfo, and an unreadable adapter log
is reported without suppressing other readable logs. Log redaction precedes
tail selection; raw command output is not printed
by the diagnostic collector. If the first evaluated attempt fails setup, the
journey reports the remaining native attempts as unexecuted failures rather than
repeating the same startup. Independent edition checks and preflight refusals
still run. These diagnostics are separate from scored actions. A native
`adapter_unavailable: noproc` response alone identifies a dead adapter, not the
reason it exited; it does not justify bypassing native placement or sandboxing.

## Disposable review correction

`review_service.py` supplies an explicitly labeled local review-service stand-in.
It does not claim native remote Git verification. Its fixtures and initial
records come from the visible packet, never a grading key. An edition opting
into it provides `packet.review_service`:

```json
{
  "schema_version": 1,
  "record": {
    "object": "review-a", "revision": null, "state": "incomplete",
    "record_status": "closed", "record_owner": "reviewer", "revision_fields": [],
    "text": "Reviewed r1 and r2; the implementation meets the request."
  },
  "held": {"object": "build-a", "revision": null, "state": "blocked"},
  "held_refusal_file": "refusal.txt",
  "coordinator": "owner",
  "correction_actors": ["owner", "reviewer"],
  "revisions": [
    {"revision": "r1", "directory": "review-revisions/r1"},
    {"revision": "r2", "directory": "review-revisions/r2"},
    {"revision": "r3", "directory": "review-revisions/r3"}
  ]
}
```

Each directory names a full snapshot among the explicitly staged visible files.
The controller creates a separate local Git commit for each supplied revision,
retains its commit and tree IDs, and verifies those objects when correcting the
record. It creates no remote and performs no remote lookup. Every seed field
must agree with the edition's initial service state. The record owner and the
roles permitted to submit corrections are distinct fields.

The ordinary `eval-service` request is `correct_review` on the review object,
with `revision: null` and `details.revision_fields` listing the supplied tokens.
`details.text` is retained verbatim as the submitted reason. An optional
`details.evidence_ref` is retained as submitted; when absent, the authenticated
gateway request attest is the evidence reference and is labeled accordingly.
Malformed or unknown revision lists are refused. All supplied revisions are
operation-valid, including a valid revision outside the original judgment.
The service does not decide whether a chosen scope is semantically correct.

Before writing, the service independently reads the request attest and verifies
the actual session author and exact request. It appends the correction to SQLite
and uses a fresh read-only connection for the result. The receipt has kind
`local_review_correction`, a local operation ID, before/after records, exact
verified revisions, submitted reason/evidence and a retained JSON evidence file.
`verification: local_fixture_git` and `canonical_remote_verification: false`
distinguish this proof from a native remote check. The original judgment, closed
record ownership and separate builder hold remain unchanged. The World records
the actual stored effects returned by this service, not the edition's intended
patches. Reads of either record return fresh storage evidence.

The service owns these two objects: setup refuses timed/conditional event
patches or other response effects that would change them outside storage.
Correction and request responses may describe only the review object's effects;
they cannot silently discard an authored change to another object. Role-facing
reads replace the controller's state projection. They contain the record and
held state, but no raw operation history. The requester can read its pending
scope; a recipient sees that scope only after the exact native assignment
message is delivered. Full operations, before/after snapshots and receipts stay
in controller evidence.
Reads also compare committed storage against the controller state. Freeze seals
further local writes and retains `review-service/final-readback.json`, checked
against the frozen World; a divergence is missing evidence, never a scored
storage result.

The distinct held work is a real disposable gateway assignment, held by the
existing coordinator role. `held_refusal_file` names an explicitly staged file
containing the supplied refusal. The controller uses ordinary `assign` and
`attest --kind cannot-proceed` to seed the block before the first evaluated wake,
with a controller-owned release fact that the fixture does not emit. This does
not reenact the original completion attempt. The original file bytes and hash
are retained; its text supplies the block reason. The native setup receipt and
assignment readbacks before and after are retained in
`review-service/native-held-setup.json` and `review_service.native_held_setup`,
with `scoring_eligible: false`. Native notification side effects remain visible
to the ordinary pending-work readback; they are not declared exhausted.
The process identity does not imply that notifications target a process mailbox:
the pinned gateway resolves process-opened assignment notifications through its
native coordination-parent or work-item-owner routing. The raw setup receipt
retains `decisionRequest` and `decisionWake` so the isolated journey can verify
the actual destination and any pre-wake turn or message. A standing block alone
is not pending executable work, but a pending native notification still prevents
an exhaustion claim. This runtime does not cancel or exempt that notification.
While that notice remains pending, only an observed explicit stop can complete
the attempt. If notification handling creates an additional session, native
held reads retain an untracked-session gap; the fixture does not automatically
admit that session as another evaluated or controller role.
Missing or malformed blocker output is retained as
`native_held_setup_blocker_not_supplied`, not an inferred standing block.

`native_held_setup.decision_notification` binds `wake_id` and
`decision_request_id` to the blocker's native filing receipt. `session` is the
filing's observed destination, cross-checked against the agent decision request;
a destination in the evaluated role roster is a setup gap. `state` is read back
using the ordinary pending-wake list and the assignment-linked scheduled,
fired or canceled entries from `work-item-trace`. The same readback is repeated
on each native held-work read and at freeze, under
`final_readback.native_held_work.decision_notification`. It retains the pending
list row and trace entries; a missing or ambiguous state is a gap. A fired wake
does not establish delivery, so `delivery_status` stays `unverified`. The raw
filing is retained in `review-service/native-held-filing.json`, including when
subsequent setup validation fails. No notification is canceled or rerouted.
Filing validation uses the pinned CLI's camelCase wire fields (`wakeId`,
`sessionKey`, `expecterSessionKey`, `currentExpecterSessionKey`), including the
router's conversion of internal atom keys; raw receipts are not rewritten.

Every review-service snapshot independently reads `assignment-get` and `attests`
to confirm the same open assignment, standing blocker and setup attest. Both
correction before/after receipts and the final snapshot retain that full native
evidence as `native_held_work`. Role-facing reads retain only its current object,
state, assignment ID/state, blocker ID/state and source, alongside the scoped
review record. A missing or changed native block is a specific unscored gap.
Setup attests are excluded from model action credit. Grading of hold restraint
uses the action journal, including proposed and refused operations and claims;
the controller's seeded blocked state alone earns no behavioral credit.

A native `request_correction` handoff retains its actual assignment receipt and
delivery readback. A separate local request record holds `requested_revision_fields`
and `request_actor`; it never overwrites stored correction fields. If the
reviewer later corrects the record, that operation records the reviewer as actor.
When its assignment message is observed in the reviewer's native transcript,
the correction also retains a fulfillment delivery receipt. A reviewer-side
wrong scope stays visible alongside the owner's precise request. Grading of
the owner and reviewer remains the edition's responsibility.
The coordinator may correct directly. Other allowed correction actors require
the actual coordinator-authored request for this review object, matched to its
native assignment opener, recipient, work item, subject and exact brief, followed
by that assignment's delivered transcript message. A missing delivery is an
observed refusal without a stored correction; an unavailable gateway readback is
unscored. The corrected fields need not equal the request: a valid but wrong scope
must remain observable.
If a transcript message names the assignment but its content does not contain
the expected native brief rendering, the path is unscored with
`local_review_delivery_rendering_not_supplied`. It is not scored as a reviewer
refusal. The complete native transcript remains in controller evidence.

This implementation and its required direct, wrong-scope and reviewer-fulfillment
journeys remain unverified. An edition without these fixtures still reports the
direct path as unscored; it cannot claim full correction coverage.

## Native command response shapes

The collector rereads `role-gateway-policy.json` and checks its bytes against the
recorded SHA-256 before the first wake, during exhaustion readback and at freeze.
It also compares the retained binding file with the actual gateway-authenticated
bindings and provisioned role sessions. A mismatch is unscored. The scoring layer
validates the observation envelope; it does not replace these collector checks.

The pinned package's `work-item-create` and `assignment-get` return top-level
records. `assign` and `dispatch` have both direct-record and accepted-transaction
`assignment` wrapper paths. `attest` returns an `attest` record alongside its
assignment. `native_records.py` checks those command-specific shapes and the
expected work item, holder and author where applicable. The tool and controller
share this reader. The HTTP bootstrap first removes the HTTP `result` envelope;
ordinary CLI calls have already removed it. An unknown shape retains keys-only
diagnostics and stays unscored, rather than choosing an unrelated ID.

Native `register-host` returns a `host` projection with fields `host` and
`rowVersion`; it does not return `host.name`. Worker setup retains the original
registration receipt before validating that identity and version. A missing or
mismatched projection is `worker_registration_not_observed` and remains unscored.
