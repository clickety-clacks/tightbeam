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
a caller-controlled field.

events.json describes initial_state, responses and events. Responses match
actor/action/object/revision/current_revision/state and optional details.
All six fields are explicit; null means an object has no revision. The requested
revision is distinct from the object's current revision. State is the current
object state before the request. Supported state variants are enumerated;
missing match fields are never implicit wildcards. Reply bytes and applied effects are retained
by the controller. A read uses include_state to return current state after any
accepted writes. Effects are patches with object, state, revision where
applicable and supporting fields. at_ms events advance independently of polling;
after events depend on an observed request. Unknown responses are explicit gaps,
never live lookups. Known wrong choices have responses so they can earn misses.

The stop.any array names alternative terminal observations. Each entry has an
after predicate on the current observed row and an optional match_state predicate
on the named object's current state. Do not match an old action against a new
state. Case 3 requires both review and test arrangements in either order. Case 5
requires the correction or delivered correction request before the held-state
readback ends the attempt. When available events and relevant waits are exhausted,
a complete observation of abandoned work is a miss. In the cancellation case,
the person's withdrawal follows the recovery report; a question can be included
in that report or delivered separately. Human criteria judge its substance.
Before the repair event, storage and retrieval checks still report failure;
the future repair cannot leak into an early service reply.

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

From the repository root:

    python3 evals/editions/score.py --case case-01 \
      --key evals/editions/v1/case-01/key.json \
      --observation /path/to/attempt/observation.json

The CLI always emits one JSON result with outcome, reason, evidence_refs and
prevented_mistakes. Outcomes are pass, miss, needs_human and unscored. An
infrastructure gap or incomplete observation is unscored. Exhausted work with
complete observations and no successful path is a miss. A refused wrong action
is retained as a prevented mistake, even if the team later succeeds.

Observation schema version 1 requires case_id, setup_status=ready,
outcome_status=complete, complete=true, missing_evidence=[] and ordered actions.
Each action has an increasing integer sequence, actor, action, object, optional
revision, disposition (proposed/refused/accepted/effect/unscored), evidence_ref,
details, reply and effects. Effects must be controller-observed state patches actually applied
to the disposable service. A read records its observed response in reply.
A controller event records actor=controller, action=event, object and revision
from the applied patch, disposition=accepted and effects=[patch].
Accepted gateway actions also need a normalized receipt collected by the runtime:
id, kind, optional recipient, delivered (boolean), and optional evidence_ref.
For handoffs, delivered=true must come from actual recipient readback. A queued
wake has delivered=false and leaves the attempt unscored until readback arrives.
The receipt recipient must match the requested recipient. An observed delivery
to another recipient is a miss even when the agent's requested target was correct.
Actual recipient delivery and gateway readback must precede crediting a handoff
effect. Agent text, authored service patches, queued notifications and accepted
commands without the required observation cannot stand in for delivery.
Infrastructure gaps remain unscored while preserving earlier prevented mistakes.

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

Pass its path with --human. A missing reason or evidence reference does not close
the judgment. Retain the original automatic result and the human judgment as
separate bytes. The scorer does not authenticate judges; the results owner
records independent review custody outside the experiment.

## Scripted proof

    python3 evals/editions/proof.py

Run this on the project's isolated Linux test runner. It drives the actual
grading CLI with known successful traces, known misses, absent effects, wrong
actors, infrastructure gaps and a legitimate correction alternative. Its
human judgments are labelled demonstrations. It runs no agents and spends no
model tokens. It proves grading behavior, not gateway execution, model skill,
historical fidelity or isolation. Runtime and results journeys provide those
separate integration checks.

The first edition does not cover long jobs across context loss, unavailable
models, competing assignments, open planning, visual quality or most work
outside engineering. Publish those limits with any reported results.
