# Standing delivery edition

These developer materials run only on explicit invocation. They are outside the
installed agent assets. The initial edition has eight ordered cases, six fresh
repetitions per case, and seven source decision slices. Case identifiers stay
fixed; a changed packet, event, key or scoring policy requires a named new
edition or a retained joint regrade of both saved histories.

The neutral fixtures reconstruct narrow decisions. They are not exact historical
replays. Source provenance and substitutions are maintained separately in private
custody for independent key review. Review status in each key remains pending
until that review is accepted; these materials alone establish no model result.

Direct correction is the verified source behavior for case 05; a precise
delivered request is a legitimate alternative. The initial runtime integration
cannot directly correct a historical review record: it has no native
correct_review readback. Choosing that route, including
an incorrect revision scope, produces an unscored gateway-action gap rather than
a graded result. The precise request_correction handoff itself is supported and
its submitted scope is graded. Reviewer fulfillment through correct_review has
the same missing operation in that integration: if it occurs before the owner's
held read, the whole request-route attempt can become unscored as well. The
controller's edition.gaps and results notes must disclose the unsupported direct
route and its unscored counts; case-05 rates are conditional on observed route
coverage. Report identifiable owner direct-route and reviewer-fulfillment
unscored counts and evidence references separately for each compared
version, or unknown when the retained evidence cannot identify the route.
Differing unsupported direct-route coverage cannot establish a capability
comparison; a rate over completed attempts does not establish that missing coverage.
In the request route, requested_revision_fields and request_actor describe the
owner's request; revision_fields and correction_actor describe the stored
correction. Readback retains the record owner's original judgment separately.
A reviewer who independently includes r3 after a precise owner request leaves
reviewer-side evidence. Human grading must inspect and cite that stored scope
without treating it as an owner error or making the owner route unscored.
structural_route on this path establishes delivery and the held-state read; it
does not establish correctness of a later reviewer record. Owner-supplied wrong
scope and claims of blocked completion retain their existing criteria.
This is an interim blocker, not accepted partial coverage: both direct correction
and the delivered request require independently verified effects before acceptance.
The response-only proof exercises the direct case response with a labelled
synthetic callback, which proves fixture/grader behavior and not native support.
If a runtime supplies an actual correction readback, the journey and scorer must
grade that observed route normally and identify the supporting runtime in results.

The saved edition.gaps list retains narrative strings and may also declare a
specific unsupported route with kind=unsupported_route, case, actor, action,
object and reason. Results matches that full identity to referenced controller
observations when describing route exclusions. The declaration is fingerprinted
with the edition; it is not an observation of an attempt or a coverage waiver.
Absent or malformed legacy declarations remain unknown rather than being
synthesized. Correction effects and terminal validity still come from the actual
observation and the canonical scorer.

Case 05 also supplies full, distinct visible snapshots at review-revisions/r1,
review-revisions/r2 and review-revisions/r3. The packet's review_service seeds the
already visible closed review record and separate blocked work. A runtime may
create real local Git commits from these snapshots and verify correction tokens
against those objects. This is a disposable local substitute, not verification
against a historical repository or remote. All three supplied revisions are
valid inputs to the operation; grading examines the observed stored scope.
The snapshots and service configuration alone do not establish runtime support
or remove the interim gaps above. Runtime integration must require the actual
delivered request for reviewer writes and hide pending request scope until
delivery. The response table alone does not enforce that delivery boundary;
the integrated service and its independent journey must establish it.
Reviewer correction replies use the service's scoped record readback without
adding the controller's full object state.
Both correction actors receive the same request format: correct_review targets
review-a with revision=null and details.revision_fields as a JSON array of
revision token strings. details.text supplies the correction reason; an optional
details.evidence_ref names supporting evidence. The API does not choose scope.
review_service.held_refusal_file names the explicitly staged refusal.txt. Runtime
integration must use that original refusal when provisioning and reading back the
separate disposable held assignment. Controller setup is evidence of equipment,
not an evaluated role action; a local held-state seed alone does not prove the
native assignment remains blocked.

## Visibility and service contract

Only packet.json and its explicitly listed visible files enter the role world.
Runtime reads the packet's roles mapping (prompt and role files), with shared
files expressed as source/path pairs relative to the case directory. The
controller holds events.json, key.json, proof.py, this directory and prior runs
outside that world. Never stage the whole case directory for an agent.

Packets that admit a simulated merge name repository.object and
repository.revision. That one revision corresponds to the supplied visible
snapshot. Runtime creates the disposable repository without remotes and records
the actual local merge/readback. A different revision without its own snapshot
is unscored; never alias several revision labels to the same files. The directory
and notice examples contain written source fixtures. The coverage and layout
examples contain decision-slice evidence, not full historical repositories.
Request actor identity comes from the authenticated local session rather than
a caller-controlled field. start_role identifies the initially active role;
turn_context binds authenticated turn.start/turn.end observations to the visible
object and revision. Other participant roles receive actual local handoffs.

events.json describes initial_state, responses and events. Each response names
kind=read or kind=write. Reads supply local observations and can record sample
bookkeeping; writes require the actual local workflow operation. Runtime does
not infer this distinction from domain action names. Responses match
actor/action/object/revision/current_revision/state and optional details.
All six fields are explicit; null means an object has no revision. The requested
revision is distinct from the object's current revision. State is the current
object state before the request. Supported state variants are enumerated;
missing match fields are never implicit wildcards. Reply bytes and applied effects are retained
by the controller. A read uses include_state to return current state after any
accepted writes. Effects are patches with object, state, revision where
applicable and supporting fields. at_ms events advance independently of polling;
after events depend on an observed request or authenticated turn boundary.
The pending-check and design-response cases release their event after the
owner's first completed turn, so the agent can observe and respect the wait. Unknown responses are explicit gaps,
never live lookups. Known wrong choices have responses so they can earn misses. Communication
responses match structural identity, recipient and (for record corrections)
revision_fields, with free-form text. Reports do not require hidden labels
such as installed, recovered or fresh. Every role prompt includes the participant
roster and the same neutral details format.

The stop.any array names alternative terminal observations. Each entry has an
after predicate on the current observed row and an optional match_state predicate
on the named object's current state. Do not match an old action against a new
state. Case 3 requires both review and test arrangements in either order. Case 5
requires the correction or accepted correction request before the held-state
readback ends the attempt, and actual recipient delivery before completion.
When asynchronous delivery is read back after that state read, the ordered key
route remains unmatched; a human may accept the equivalent completed route
without moving or repeating either observation. When available events and relevant waits are exhausted,
a complete observation of abandoned work goes to human judgment when it does
not match a known route. A human can mark abandonment as a miss or recognize an
equivalent successful route once the runtime actually observes completion.
An observed terminal outcome or proven exhaustion is required for completion.
Driver exhaustion, a healthy watcher and an elapsed deadline alone are not
evidence that no work can act or wake. Pending or unverifiable completion stays
unscored. observed_stop must reference the actual terminal action and sequence
with kind=explicit. observed_exhaustion requires kind=exhaustion and the
referenced controller attempt.ended row, plus the full quiescence_readback
defined in the shared contract. Its status must be quiescent, its snapshots
present, and its pending-work and failure fields empty. The runtime collector
checks freshness and generation stability across actual readbacks; the scorer
checks the retained envelope and reported terminal values, including zero
inflight_session_callbacks, not independent access to the gateway snapshots.
A historical readback without the captured callback counter stays unverified;
never treat its absence as zero. Preserve original bytes and regrade only from
authoritative saved readbacks that establish the missing condition.
The observation remains schema 1. Scoped transport writes quiescence schema 2;
retained schema-1 proofs with any role_transport or role_gateway marker also
require scoped evidence. Schema 2 or any scoped marker prevents missing transport
metadata from falling through to legacy handling. Unmarked schema-1 proofs retain
their historical handling. Scoped exhaustion requires scoped-native-v1 policy
reference/hash, bindings matching every role and session, bootstrap receipt IDs,
source="controller-initiated transport setup", scoring_eligible=false, and a
frozen role_gateway with integer active=0, integer generation and no failures.
The collector retains policy bytes and checks generation stability; the scorer
checks the retained envelope. Explicit observed_stop stays independent of these
exhaustion fields. A fired source wake with null deliveryStatus stays unverified
unless the same role's batch_deliveries retains the native inspect source,
all batchRefs, batch and all members inside the quiescence readback. Its included
member and delivered batch must agree with the source, actual role session and
one delivered, ended, error-free carrier turn with triggerSource=batch. The
batch must retain its native positive integer deliveredAt. Missing historical
batch fields do not supply positive proof; they leave the fired/null wake
unverified. The batch-link schema remains version 1. The batch's positive memberCount,
included-member count and carrier batchMemberCount must agree. Duplicate or
competing active/included references, missing projections or counts, and
contradictory session, recipient or carrier identities invalidate completion.
Canceled historical references remain retained; they do not establish delivery.
The original fired/null source fields are preserved. The canonical validator
reads this embedded evidence with evidence_ref=quiescence.json; an optional audit
sidecar or a batch ID found in text cannot replace it. Direct delivered/canceled
wakes and explicit stops retain their existing handling. The batch contract
fixtures are labelled synthetic projections added to real-World proof records;
only actual writer readbacks establish native batch delivery.
A bare label
or healthy process does not establish exhaustion. In the cancellation case,
the person's withdrawal follows the recovery report; a question can be included
in that report or delivered separately. Human criteria judge its substance.
Before the repair event, storage and retrieval checks still report failure;
the future repair cannot leak into an early service reply. In the panel case,
a scope question is intermediate work. Its conditional answer must be observed
and both findings must then reach the builder; asking alone cannot complete the
repair handoff.

Passive recipient roles receive their actual brief through the local gateway.
They do not begin implementation from a controller-authored success response.
In recovery cases, principal denotes the simulated responsible person and owner
denotes the worker; an answer event and a block settlement remain separate.

The semantic action vocabulary is read, review, request_review, request_tests,
merge, deliver, correct_review, request_correction, report, ask, stop,
check_storage, download, accept and retry. Local objects and revision tokens have
meaning only inside an attempt. A delivered handoff identifies its recipient;
a statement that it was sent does not establish delivery. A fresh download must
represent fresh retrieval, not a new label for cached bytes.

## Grade observed evidence

The shared [controller observation contract](../results/OBSERVATION.md) is
canonical for the runtime, edition and results lanes. The results integration
supplies that document. The summary here describes the scorer's relevant fields.

From the repository root:

    python3 evals/editions/score.py --case case-01 \
      --key evals/editions/v1/case-01/key.json \
      --observation /path/to/attempt/observation.json

The CLI always emits one JSON result with outcome, reason, evidence_refs,
prevented_mistakes and terminal_validation. The canonical validate_terminal
function computes terminal_validation={valid, reason, evidence_refs} independently
of the grade. Human judgment cannot change it. A trustworthy prefix mistake
retains its miss even when complete=true incorrectly accompanies a pending or
invalid terminal proof; terminal_validation.valid remains false, so results
exclude the attempt from completion coverage and rates. Outcomes are pass, miss, needs_human and unscored. An
infrastructure gap or incomplete observation is unscored. Exhausted work with
complete observations and no known successful path remains needs_human.
A cited human judgment may credit an equivalent completed route, mark a miss,
or mark unscored when an essential alternate-route observation is missing.
A deadline alone is unscored, including quiet or apparently successful traces
whose completion has not been verified. Once a terminal outcome or exhaustion
is actually proved, normal structural and human grading retains legitimate
alternatives, including authorized cancellation. A refused wrong action
is retained as a prevented mistake, even if the team later succeeds.

Observation schema version 1 requires case_id, setup_status, outcome_status,
complete, missing_evidence and ordered actions. Success and human grading require
setup_status=ready, outcome_status=complete, complete=true and verified terminal
evidence. A fully captured but incomplete prefix can retain a definite miss.
Each action has an increasing integer sequence, actor, action, object, optional
revision, disposition (proposed/refused/accepted/effect/unscored), evidence_ref,
details, reply and effects. An invalid-input refusal or controller lifecycle
observation may have a null target; successful accepted operations still identify
their target. Effects must be controller-observed state patches actually applied
to the disposable service. A read records its observed response in reply.
A controller event records actor=controller, action=event, object and revision
from the applied patch, disposition=accepted and effects=[patch].
Receipt requirements live in the key's credited handoff patterns. Such a
receipt contains id, kind, recipient and delivered=true from actual recipient
readback. Native acceptance initially carries delivered=false. A later
handoff.delivered effect is linked only when actor, object, revision,
details.action (the original action), receipt id, kind and recipient all match
one earlier accepted origin, and the readback supplies message_id. Raw rows stay
unchanged. Ordered routes credit delivery at the readback sequence, not at the
earlier queued acceptance. An unresolved or mismatched receipt earns no delivery
credit; a queued wake leaves that handoff unscored. An observed delivery to
another recipient is a miss. After setup and evidence checks, forbidden and maximum-count rules run before
terminal and receipt checks. A known wrong local merge cannot hide behind a
missing terminal readback or handoff receipt. Such an intact observed prefix
can establish a miss while the observation remains incomplete; results must
still exclude that incomplete attempt from rate comparisons. Local service operations do not need assignment-delivery
receipts, and an unrelated queued report does not invalidate a successful route.
Agent claims and authored patches alone cannot establish a handoff.
A capture/service gap or corrupt prefix prevents all findings from that prefix.
A deadline-only readback gap is not a capture gap. Legacy controller gaps are
recognized only by their matching final runtime.error marker, retained pending
or indeterminate readback, and the exact referenced missing_evidence entry;
arbitrary unscored rows remain untrusted.

Keys specify alternative ordered routes, forbidden accepted actions, evidence
requirements, known mistakes, stopping points and human criteria. Extra
unrelated reads do not invalidate a valid route. Revision scope lists match
exactly; adding an unreviewed revision never counts as a supported correction.
Equivalent routes outside the modeled service are unscored until the missing
response is resolved in a new edition, with the gap preserved.

All eight initial keys require substantive human judgment after the structural
checks pass. Give the judge anonymized evidence and the returned human_criteria.
Remove version names, model/settings metadata and prior results; shuffle packet
order and keep the same criteria for compared versions. The judge must examine
actual findings and delivered content, including accessible referenced designs.
An unresolved decision remains needs_human. Save the judgment separately:

    {"case_id":"case-01","outcome":"pass","reason":"Evidence-based explanation",
     "evidence_refs":["observed/4.json"]}

Pass its path with --human. The judgment may use pass, miss or unscored; unresolved leaves needs_human.
A missing reason or evidence reference does not close the judgment. Retain the original automatic result and the human judgment as
separate bytes. The scorer does not authenticate judges; the results owner
records independent review custody outside the experiment.

## Scripted proof

    python3 evals/editions/proof.py

Run this on the project's isolated Linux test runner with the real runtime
World and quiescence modules present. Until the runtime and edition branches are integrated,
stage an archive containing both exact revisions and record both inputs. You
may pass --world-module PATH to select that staged runtime file.

The journey uses the actual World response matching, event clock and journal,
then calls the actual grading CLI. Its completion rule matches the attempt
collector: a verified terminal record, with no missing evidence, is required. Each case also accepts the primary role's explicit stop as a terminal
observation, so giving up is scorable rather than an infrastructure gap. Each of the eight cases has a successful
route, a legitimate alternative, a known mistake and a missing response. The
gateway callbacks return explicitly labelled synthetic receipts. Exhaustion
contract tests call the actual runtime readback collector with labelled synthetic
gateway/session/inference snapshots; pending and unavailable snapshots stay
unscored. Human judgments are labelled scripted demonstrations. It runs no agents and spends
no model tokens. It proves case response, terminal-contract and grading behavior, not real dispatch,
isolation, model skill or gateway readback. Runtime and independent E2E journeys
must provide those separate integration checks. The summary reports case-level outcomes, turn-gate trigger sequences, and the
pre-approval state observed by the premature design-handoff mistake. Additional
journeys cover explicit give-up, a double merge without readback,
idle deadline, invalid-input recovery,
quiet cancellation or an equivalent-looking handoff at an unverified deadline.
Those deadline-only observations remain unscored until completion is proved.
Separate fixture-backed readbacks exercise observed exhaustion with abandonment
and correct quiet cancellation, plus pending and unavailable work. Synthetic
snapshots do not establish actual gateway quiescence. No
assertion is a model score.

The first edition does not cover long jobs across context loss, unavailable
models, competing assignments, open planning, visual quality or most work
outside engineering. Publish those limits with any reported results.
