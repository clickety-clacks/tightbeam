# Eval runtime

This directory holds the on-demand eval controller. It is developer tooling,
separate from installed gateway assets. The controller is not an agent tool and
its inputs must stay outside the agent filesystem.

Implementation is in progress. `world.py` provides the local service state and
independent event clock. Gateway launch, guest isolation, supported agent
execution and `run-attempt` integration are not yet implemented. There is no
claim of runtime or real-model verification from this component alone.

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
