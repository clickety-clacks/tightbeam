# Eval runtime

This directory holds the on-demand eval controller. It is developer tooling,
separate from installed gateway assets. The controller is not an agent tool and
its inputs must stay outside the agent filesystem.

Implementation is in progress. `world.py` provides the local service state and
independent event clock. `guest.py` and `inside.py` draft a Linux bubblewrap
boundary and packaged gateway lifecycle. `gateway.py` uses the ordinary local
CLI, and `service.py` authenticates local tool requests by reading an actual
agent-authored gateway attest. The attempt entrypoint and end-to-end agent
journey are not wired yet. None of these components has runtime verification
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

Visible case files must be explicit regular files beneath the case's `visible/`
directory. Paths cannot escape that directory or traverse a symlink. The
controller does not mount the case directory, previous results or its own home.
The only shared channel directory contains sockets for the local gateway,
inference and eval service. Inference has no general-purpose network proxy.
Real upstream approval and subscription compatibility remain outstanding.

The `eval-service` tool records a progress attest through the ordinary gateway
CLI under its actual session identity, then submits only the local assignment
and attest IDs. The controller reads that record from the disposable gateway,
checks its author against the attempt's actors and consumes it once. Thus a
caller-supplied actor string or fabricated command receipt is not evidence.
This mechanism adds a measured local gateway operation to each service call.
Workflow effects still require a controller callback that observes the genuine
local operation; an absent callback produces missing evidence.

Accepted service rows include the applied `effects`, returned `reply` and local
operation `receipt`. Independent events produce controller `event` rows with
one applied patch per row. Separate effect rows retain before/after state.
