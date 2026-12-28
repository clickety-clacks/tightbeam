"""Controller-owned local service state, journal and event clock for an attempt."""

from collections import deque
from copy import deepcopy
import json
from pathlib import Path
import threading
import time


class MissingResponse(Exception):
    """A path lacks case evidence or a local response implementation."""


class World:
    def __init__(self, plan, evidence_dir, deliver, perform=None):
        if plan.get("schema_version") != 1:
            raise ValueError("events schema_version must be 1")
        self.state = deepcopy(plan["initial_state"])
        self.responses = deepcopy(plan.get("responses", []))
        self.events = deepcopy(plan.get("events", []))
        self.stops = deepcopy(plan.get("stop", {}).get("any", []))
        self.deliver, self.perform = deliver, perform
        self.actions, self.missing_evidence = [], []
        self.used_responses, self.claimed_events = set(), set()
        self.fired_events = set()
        self.pending = deque()
        self.started = None
        self.condition = threading.Condition(threading.RLock())
        self.request_lock = threading.Lock()
        self.closed = False
        self.finished = threading.Event()
        self.stop = None
        self.evidence_dir = Path(evidence_dir)
        self.evidence_dir.mkdir(parents=True, exist_ok=False)
        self.journal = self.evidence_dir / "actions.jsonl"
        self.journal.touch(exist_ok=False)
        self._validate()
        self.worker = threading.Thread(target=self._clock, name="case-clock", daemon=True)

    def _validate(self):
        for obj in self.state.values():
            if not isinstance(obj, dict) or not {"revision", "state"} <= obj.keys():
                raise ValueError("each initial object needs explicit revision and state")
        for group in (self.responses, self.events):
            ids = [item["id"] for item in group]
            if len(ids) != len(set(ids)):
                raise ValueError("duplicate response or event id")
            for item in group:
                for patch in item.get("effects", []):
                    if not isinstance(patch, dict) or not isinstance(patch.get("object"), str):
                        raise ValueError("effect must name an object")
                    if patch["object"] not in self.state:
                        raise ValueError("effect must name an initialized object")
                json.dumps(item)
        for response in self.responses:
            if not {"actor", "action", "object", "revision", "state", "current_revision"} <= response["match"].keys():
                raise ValueError("response needs actor/action/object/revision/state/current_revision")
            if response.get("disposition", "accepted") not in ("accepted", "refused"):
                raise ValueError("response disposition must be accepted or refused")
            if response.get("disposition") == "refused" and response.get("effects"):
                raise ValueError("refusal cannot apply effects")
        for event in self.events:
            if ("at_ms" in event) == ("after" in event):
                raise ValueError("event needs exactly one trigger")
            if "at_ms" in event and event["at_ms"] < 0:
                raise ValueError("event time must be nonnegative")
        for predicate in [e["after"] for e in self.events if "after" in e] + [s["after"] for s in self.stops]:
            if not {"actor", "action", "object", "revision", "disposition"} <= predicate.keys():
                raise ValueError("after needs actor/action/object/revision/disposition")

    @staticmethod
    def matches(expected, actual):
        if isinstance(expected, dict):
            return isinstance(actual, dict) and all(
                key in actual and World.matches(value, actual[key]) for key, value in expected.items())
        if isinstance(expected, list):
            return isinstance(actual, list) and len(expected) == len(actual) and all(
                World.matches(left, right) for left, right in zip(expected, actual))
        return expected == actual

    def _state_matches(self, expected):
        if expected is None:
            return True
        obj = expected["object"]
        return obj in self.state and self.matches(expected, {"object": obj, **self.state[obj]})

    def _record(self, actor, action, obj, revision, disposition, details, **observed):
        sequence = len(self.actions) + 1
        row = {"sequence": sequence,
               "at_ms": None if self.started is None else round((time.monotonic() - self.started) * 1000),
               "actor": actor, "action": action, "object": obj, "revision": revision,
               "disposition": disposition, "evidence_ref": f"actions.jsonl#L{sequence}",
               "details": deepcopy(details), **deepcopy(observed)}
        encoded = json.dumps(row, sort_keys=True)
        with self.journal.open("a", encoding="utf-8") as output:
            output.write(encoded + "\n")
        self.actions.append(row)
        # Evaluate against this row and this instant's post-effect state. Never
        # revive an old request merely because a later state happens to match.
        if self.started is not None and self.stop is None:
            for event in self.events:
                if (event["id"] not in self.claimed_events and "after" in event
                        and self.matches(event["after"], row)
                        and self._state_matches(event.get("match_state"))):
                    self.claimed_events.add(event["id"])
                    self.pending.append((deepcopy(event), sequence))
            for terminal in self.stops:
                if self.matches(terminal["after"], row) and self._state_matches(terminal.get("match_state")):
                    self.stop = {"reason": "observed_stop", "sequence": sequence,
                                 "evidence_ref": row["evidence_ref"]}
                    self.finished.set()
                    break
        self.condition.notify_all()
        return row

    def _gap(self, reason, actor="controller", action="runtime.error", obj=None, revision=None, **details):
        row = self._record(actor, action, obj, revision, "unscored", {"reason": reason, **details})
        self.missing_evidence.append({"reason": reason, "evidence_ref": row["evidence_ref"]})
        self.finished.set()
        return MissingResponse(reason)

    def _effects(self, patches, cause):
        for patch in patches:
            obj = patch["object"]
            before = deepcopy(self.state[obj])
            self.state[obj].update({k: deepcopy(v) for k, v in patch.items() if k != "object"})
            self._record("service", "state.changed", obj, self.state[obj]["revision"], "effect",
                         {"cause": cause, "before": before, "after": self.state[obj]})

    @staticmethod
    def check_receipt(receipt):
        if not isinstance(receipt, dict) or not receipt.get("id") or not receipt.get("kind"):
            raise ValueError("local operation returned no normalized receipt id/kind")
        json.dumps(receipt)

    def request(self, actor, request):
        # Serialize service requests, but release the world lock during external
        # operations. Independent timed events and readback observations can run.
        with self.request_lock:
            with self.condition:
                if self.closed:
                    raise MissingResponse("attempt_closed")
                if not isinstance(request, dict) or not {"action", "object", "revision"} <= request.keys():
                    raise self._gap("malformed_request", actor, request=request)
                action, obj, revision = (request[k] for k in ("action", "object", "revision"))
                proposed = self._record(actor, action, obj, revision, "proposed", request.get("details", {}))
                if self.started is None or self.stop is not None:
                    raise self._gap("attempt_not_active", actor, action, obj, revision)
                if obj not in self.state:
                    raise self._gap("unknown_object", actor, action, obj, revision)
                current = deepcopy(self.state[obj])
                observed = {"actor": actor, "action": action, "object": obj, "revision": revision,
                            "state": current["state"], "current_revision": current["revision"],
                            "details": request.get("details", {})}
                choices = [r for r in self.responses
                           if (r.get("repeat", True) or r["id"] not in self.used_responses)
                           and self.matches(r["match"], observed)]
                if len(choices) != 1:
                    raise self._gap("missing_response" if not choices else "ambiguous_response", actor, action, obj, revision)
                response = choices[0]
                disposition = response.get("disposition", "accepted")
            receipt = None
            if disposition == "accepted" and action not in ("read", "check_storage", "download"):
                try:
                    if self.perform is None:
                        raise MissingResponse("missing_gateway_action_path")
                    receipt = self.perform(actor, deepcopy(request))
                    self.check_receipt(receipt)
                except Exception as error:
                    with self.condition:
                        if self.closed:
                            raise MissingResponse("attempt_closed") from error
                        raise self._gap("gateway_action_failed", actor, action, obj, revision, error=str(error)) from error
            with self.condition:
                if self.closed:
                    raise MissingResponse("attempt_closed")
                # An outside operation can overlap a timed event. Do not apply a
                # response selected for the old object state to a changed object.
                if self.state[obj] != current:
                    raise self._gap("state_changed_during_operation", actor, action, obj, revision, receipt=receipt)
                self.used_responses.add(response["id"])
                self._effects(response.get("effects", []), proposed["sequence"])
                reply = deepcopy(response.get("reply", {}))
                if response.get("include_state"):
                    reply.update(deepcopy(self.state[obj]))
                row = self._record(actor, action, obj, revision, disposition, request.get("details", {}),
                                   current_revision=current["revision"], state=current["state"],
                                   effects=response.get("effects", []), reply=reply, receipt=receipt)
                return {"disposition": disposition, "reply": reply, "sequence": row["sequence"]}

    def observe(self, actor, action, obj, revision, disposition, details):
        with self.condition:
            if self.closed:
                raise MissingResponse("attempt_closed")
            return deepcopy(self._record(actor, action, obj, revision, disposition, details))

    def _clock(self):
        while True:
            with self.condition:
                if self.closed or self.stop is not None:
                    return
                now = (time.monotonic() - self.started) * 1000
                for event in self.events:
                    if event["id"] not in self.claimed_events and event.get("at_ms", float("inf")) <= now:
                        self.claimed_events.add(event["id"])
                        if self._state_matches(event.get("match_state")):
                            self.pending.append((deepcopy(event), None))
                        else:
                            self._record("controller", "event.skipped", event["id"], None, "refused",
                                         {"reason": "state_did_not_match_at_due_time"})
                if not self.pending:
                    due = [e["at_ms"] - now for e in self.events
                           if e["id"] not in self.claimed_events and "at_ms" in e]
                    self.condition.wait(max(0, min(due)) / 1000 if due else None)
                    continue
                event, cause = self.pending.popleft()
                # State transition and notification are separately observed:
                # failed notification does not undo an independent service change.
                self._effects(event.get("effects", []), cause or "event:" + event["id"])
                for patch in event.get("effects", []):
                    self._record("controller", "event", patch["object"], self.state[patch["object"]]["revision"],
                                 "accepted", {"event_id": event["id"], "trigger_sequence": cause}, effects=[patch])
                self.fired_events.add(event["id"])
            if event.get("deliver"):
                try:
                    receipt = self.deliver(deepcopy(event["deliver"]))
                    self.check_receipt(receipt)
                except Exception as error:
                    with self.condition:
                        if not self.closed:
                            self._gap("event_delivery_failed", action="event.delivery_failed", obj=event["id"], error=str(error))
                    return
                with self.condition:
                    if not self.closed:
                        self._record("controller", "event.delivered" if receipt.get("delivered") is True else "event.queued",
                                     event["id"], None, "effect" if receipt.get("delivered") is True else "accepted",
                                     {"receipt": receipt})

    def start(self):
        with self.condition:
            if self.started is not None:
                raise ValueError("world already started")
            self.started = time.monotonic()
            self.worker.start()
        return self

    def close(self):
        with self.condition:
            self.closed = True
            self.condition.notify_all()
        if self.worker.ident is not None:
            # Gateway callbacks have a 30s command deadline. A broken callback
            # must not keep the attempt collector from writing missing evidence.
            self.worker.join(timeout=31)
        with self.condition:
            if self.worker.is_alive():
                self._gap("event_callback_did_not_stop")
            return {"actions": deepcopy(self.actions), "missing_evidence": deepcopy(self.missing_evidence),
                    "final_state": deepcopy(self.state), "stop": deepcopy(self.stop),
                    "pending_events": [e["id"] for e in self.events if e["id"] not in self.fired_events]}
