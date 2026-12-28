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

events.json describes initial_state, responses and events. Responses match
actor/action/object/revision/state and optional details. State is the current
object state before the request. Reply bytes and applied effects are retained
by the controller. Effects are patches with object, state, revision where
applicable and supporting fields. at_ms events advance independently of polling;
after events depend on an observed request. Unknown responses are explicit gaps,
never live lookups. Known wrong choices have responses so they can earn misses.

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
revision, disposition (proposed/refused/accepted), evidence_ref, details, reply
and effects. Effects must be controller-observed state patches actually applied
to the disposable service. A read records its observed response in reply.
A controller event records actor=controller, action=event, object and revision
from the applied patch, disposition=accepted and effects=[patch].
Agent text, requested commands and accepted commands without effects cannot
stand in for those observations.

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
