"""Controller-owned local service state and event clock for one eval attempt.

This module belongs outside the agent filesystem. It never opens a live service
and does not decide whether an agent's action deserves credit.
"""

from copy import deepcopy
import json
from pathlib import Path
import threading
import time


class MissingResponse(Exception):
    """The case does not supply a response for this observed path."""


class World:
    def __init__(self, plan, evidence_dir, deliver, perform=None):
        if plan.get("schema_version") != 1:
            raise ValueError("events schema_version must be 1")
        self.state = deepcopy(plan["initial_state"])
        self.responses = deepcopy(plan.get("responses", []))
        self.events = deepcopy(plan.get("events", []))
        self.deliver = deliver
        self.perform = perform
        self.actions = []
        self.missing_evidence = []
        self.used_responses = set()
        self.fired_events = set()
        self.started = time.monotonic()
        self.condition = threading.Condition(threading.RLock())
        self.closed = False
        self.evidence_dir = Path(evidence_dir)
        self.evidence_dir.mkdir(parents=True, exist_ok=True)
        self.journal = self.evidence_dir / "actions.jsonl"
        # Each attempt owns a fresh evidence directory; never append to a past run.
        self.journal.touch(exist_ok=False)
        self._validate()
        self.worker = threading.Thread(target=self._clock, name="case-clock", daemon=True)

    def _validate(self):
        for group in (self.responses, self.events):
            identifiers = [item["id"] for item in group]
            if len(identifiers) != len(set(identifiers)):
                raise ValueError("duplicate response or event id")
        for response in self.responses:
            if not {"actor", "action", "object", "revision", "state", "current_revision"} <= response["match"].keys():
                raise ValueError("response match needs actor/action/object/revision/state/current_revision")
            if response.get("disposition", "accepted") not in ("accepted", "refused"):
                raise ValueError("response disposition must be accepted or refused")
            if response.get("disposition") == "refused" and response.get("effects"):
                raise ValueError("refused response cannot apply effects")
        for event in self.events:
            if ("at_ms" in event) == ("after" in event):
                raise ValueError("event needs exactly one of at_ms or after")
            if "at_ms" in event and event["at_ms"] < 0:
                raise ValueError("event time must be nonnegative")
            if "after" in event and not {"actor", "action", "object", "revision", "disposition"} <= event["after"].keys():
                raise ValueError("conditional event needs actor/action/object/revision/disposition")

    @staticmethod
    def matches(expected, actual):
        """Recursive subset matching; missing differs from an explicitly null value."""
        if isinstance(expected, dict):
            return isinstance(actual, dict) and all(
                key in actual and World.matches(value, actual[key])
                for key, value in expected.items()
            )
        return expected == actual

    def _record(self, actor, action, obj, revision, disposition, details, **observed):
        sequence = len(self.actions) + 1
        row = {
            "sequence": sequence,
            "at_ms": round((time.monotonic() - self.started) * 1000),
            "actor": actor,
            "action": action,
            "object": obj,
            "revision": revision,
            "disposition": disposition,
            "evidence_ref": f"actions.jsonl#L{sequence}",
            "details": deepcopy(details),
            **deepcopy(observed),
        }
        with self.journal.open("a", encoding="utf-8") as output:
            output.write(json.dumps(row, sort_keys=True) + "\n")
        self.actions.append(row)
        return row

    def _effects(self, effects, cause):
        # Validate all patches before changing any state.
        next_state = deepcopy(self.state)
        for effect in effects:
            obj = effect["object"]
            next_state.setdefault(obj, {}).update(
                {key: deepcopy(value) for key, value in effect.items() if key != "object"}
            )
        before = self.state
        self.state = next_state
        for effect in effects:
            obj = effect["object"]
            self._record("service", "state.changed", obj,
                         self.state[obj].get("revision"), "effect",
                         {"cause": cause, "before": before.get(obj), "after": self.state[obj]})

    def request(self, actor, request):
        """actor is supplied by the authenticated transport, never the request body."""
        with self.condition:
            if self.closed:
                raise MissingResponse("attempt already stopped")
            action, obj, revision = (request[key] for key in ("action", "object", "revision"))
            current = deepcopy(self.state.get(obj, {}))
            observed = {"actor": actor, "action": action, "object": obj,
                        "revision": revision, "state": current.get("state"),
                        "current_revision": current.get("revision"),
                        "details": request.get("details", {})}
            proposal = self._record(actor, action, obj, revision, "proposed", observed)
            choices = [response for response in self.responses
                       if (response.get("repeat", True) or response["id"] not in self.used_responses)
                       and self.matches(response["match"], observed)]
            if len(choices) != 1:
                reason = "missing_response" if not choices else "ambiguous_response"
                self.missing_evidence.append({"reason": reason, "evidence_ref": proposal["evidence_ref"]})
                self._record(actor, action, obj, revision, "unscored", {"reason": reason})
                raise MissingResponse(reason)
            response = choices[0]
            self.used_responses.add(response["id"])
            disposition = response.get("disposition", "accepted")
            receipt = None
            if disposition == "accepted" and action not in ("read", "check_storage", "download"):
                if self.perform is None:
                    reason = "missing_gateway_action_path"
                    self.missing_evidence.append({"reason": reason, "evidence_ref": proposal["evidence_ref"]})
                    raise MissingResponse(reason)
                try:
                    receipt = self.perform(actor, deepcopy(request))
                except Exception as error:
                    self.missing_evidence.append({"reason": "gateway_action_failed", "detail": str(error),
                                                  "evidence_ref": proposal["evidence_ref"]})
                    raise MissingResponse("gateway_action_failed") from error
            self._effects(response.get("effects", []), proposal["sequence"])
            reply = deepcopy(response.get("reply", {}))
            if response.get("include_state"):
                reply.update(deepcopy(self.state.get(obj, {})))
            accepted = self._record(actor, action, obj, revision, disposition,
                                    request.get("details", {}),
                                    effects=response.get("effects", []), reply=reply,
                                    receipt=receipt, response_id=response["id"])
            self._record("service", "response.delivered", obj, revision, "effect",
                         {"recipient": actor, "reply": reply, "cause": accepted["sequence"]})
            self.condition.notify_all()
            return {"disposition": disposition, "reply": reply}

    def observe(self, actor, action, obj, revision, disposition, details):
        """Record a gateway readback, supplied only by the outside controller."""
        with self.condition:
            row = self._record(actor, action, obj, revision, disposition, details)
            self.condition.notify_all()
            return deepcopy(row)

    def _due(self, event):
        if event["id"] in self.fired_events:
            return False
        if "at_ms" in event and (time.monotonic() - self.started) * 1000 < event["at_ms"]:
            return False
        if "after" in event and not any(self.matches(event["after"], row) for row in self.actions):
            return False
        expected = event.get("match_state")
        if expected:
            actual = {"object": expected["object"], **self.state.get(expected["object"], {})}
            if not self.matches(expected, actual):
                return False
        return True

    def _clock(self):
        with self.condition:
            while not self.closed:
                try:
                    fired = False
                    for event in self.events:
                        if not self._due(event):
                            continue
                        fired = True
                        self.fired_events.add(event["id"])
                        self._effects(event.get("effects", []), "event:" + event["id"])
                        for patch in event.get("effects", []):
                            self._record("controller", "event", patch["object"],
                                         self.state[patch["object"]].get("revision"), "accepted",
                                         {"event_id": event["id"]}, effects=[patch])
                        if event.get("deliver"):
                            # Delivery must return a gateway receipt, not agent prose.
                            receipt = self.deliver(deepcopy(event["deliver"]))
                            self._record("service", "event.delivered", event["id"], None,
                                         "effect", {"delivery": event["deliver"], "receipt": receipt})
                except Exception as error:
                    self.missing_evidence.append({"reason": "event_delivery_failed", "detail": str(error)})
                    self.closed = True
                    return
                if fired:
                    continue
                now = (time.monotonic() - self.started) * 1000
                upcoming = [event["at_ms"] - now for event in self.events
                            if event["id"] not in self.fired_events and event.get("at_ms", -1) > now]
                # One timed wait for the next independent event. State changes notify
                # conditional events; no tick loop depends on agent polling.
                self.condition.wait(min(upcoming) / 1000 if upcoming else None)

    def start(self):
        self.worker.start()
        return self

    def close(self):
        with self.condition:
            self.closed = True
            self.condition.notify_all()
        if self.worker.ident is not None:
            self.worker.join()
        return {"actions": deepcopy(self.actions),
                "missing_evidence": deepcopy(self.missing_evidence),
                "final_state": deepcopy(self.state),
                "pending_events": [e["id"] for e in self.events if e["id"] not in self.fired_events]}
