"""Controller-owned local service state, journal and event clock for an attempt."""

from collections import deque
from copy import deepcopy
import json
from pathlib import Path
import threading
import time


class MissingResponse(Exception):
    """A path lacks case evidence or a local response implementation."""


class OperationRefused(Exception):
    """The agent tool returned an observed refusal of its native operation."""


class World:
    def __init__(self, plan, evidence_dir, deliver, perform=None):
        if plan.get("schema_version") != 1:
            raise ValueError("events schema_version must be 1")
        self.state = deepcopy(plan["initial_state"])
        self.responses = deepcopy(plan.get("responses", []))
        self.events = deepcopy(plan.get("events", []))
        self.stops = deepcopy(plan.get("stop", {}).get("any", []))
        self.deliver, self.perform = deliver, perform
        self.validate_request = self.readback = None
        self.actions, self.missing_evidence = [], []
        self.used_responses, self.claimed_events = set(), set()
        self.fired_events = set()
        self.pending = deque()
        self.deliveries = []
        self.pending_handoffs = {}
        self.pending_stop = None
        self.external_operation = None
        self.operation_gaps = set()
        self.started = None
        self.condition = threading.Condition(threading.RLock())
        self.request_lock = threading.Lock()
        self.closed = False
        self.frozen = False
        self.finished = threading.Event()
        self.stop = None
        self.evidence_dir = Path(evidence_dir)
        self.evidence_dir.mkdir(parents=True, exist_ok=False)
        self.journal = self.evidence_dir / "actions.jsonl"
        self.journal.touch(exist_ok=False)
        self.operation_journal = self.evidence_dir / "operation-evidence.jsonl"
        self.operation_rows = 0
        self.operation_journal_failed = False
        try:
            self.operation_journal.touch(exist_ok=False)
        except OSError as error:
            # Optional diagnostics must not prevent the semantic world from
            # initializing. Their absence remains explicit capture uncertainty.
            self.operation_journal_failed = True
            self.missing_evidence.append({"reason": "operation_evidence_unavailable",
                                          "error_kind": type(error).__name__})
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
            if response.get("kind") not in ("read", "write"):
                raise ValueError("response kind must be read or write")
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
            for event in (self.events if self.pending_stop is None else ()):
                if (event["id"] not in self.claimed_events and "after" in event
                        and self.matches(event["after"], row)
                        and self._state_matches(event.get("match_state"))):
                    self.claimed_events.add(event["id"])
                    self.pending.append((deepcopy(event), sequence))
            voluntary_stop = action == "stop" and disposition == "accepted"
            for terminal in (self.stops if self.pending_stop is None or voluntary_stop else ()):
                if self.matches(terminal["after"], row) and self._state_matches(terminal.get("match_state")):
                    terminal_evidence = {"reason": "observed_stop", "sequence": sequence,
                                         "evidence_ref": row["evidence_ref"]}
                    # A terminal read or other observed route can depend on an
                    # earlier handoff. Preserve its pending delivery evidence
                    # too; only an explicitly accepted stop ends voluntarily
                    # without waiting for that evidence.
                    if self.pending_handoffs and not voluntary_stop:
                        self.pending_stop = terminal_evidence
                    else:
                        self.stop = terminal_evidence
                        self._seal()
                    break
        self.condition.notify_all()
        return row

    def _operation_record(self, status, **fields):
        """Controller diagnostics outside the frozen semantic action prefix."""
        if self.operation_journal_failed:
            return None
        reference = f"operation-evidence.jsonl#L{self.operation_rows + 1}"
        try:
            with self.operation_journal.open("a", encoding="utf-8") as output:
                output.write(json.dumps({"status": status, "evidence_ref": reference,
                                         **deepcopy(fields)}, sort_keys=True) + "\n")
        except (OSError, TypeError, ValueError) as error:
            # A partial write also makes later line references unreliable.
            self.operation_journal_failed = True
            self.missing_evidence.append({"reason": "operation_evidence_unavailable",
                                          "error_kind": type(error).__name__})
            return None
        self.operation_rows += 1
        return reference

    def _inflight_at_freeze(self):
        operation = self.external_operation
        if operation is not None and operation["sequence"] not in self.operation_gaps:
            self.operation_gaps.add(operation["sequence"])
            # The gap and logical freeze do not depend on diagnostic storage.
            gap = {"reason": "operation_in_flight_at_freeze",
                   "evidence_ref": f"actions.jsonl#L{operation['sequence']}",
                   "operation": deepcopy(operation)}
            self.missing_evidence.append(gap)
            reference = self._operation_record("in_flight_at_freeze", operation=operation)
            if reference is not None:
                gap["diagnostic_evidence_ref"] = reference

    def _seal(self):
        self.frozen = True
        self.finished.set()
        self.condition.notify_all()
        self._inflight_at_freeze()

    def _finish_external(self, *, receipt=None, error=None):
        if self.external_operation is not None and (self.frozen or self.closed):
            self._inflight_at_freeze()
            self._operation_record("returned_after_freeze", operation=self.external_operation,
                                   receipt=receipt, error_kind=type(error).__name__ if error else None)
        self.external_operation = None

    def _gap(self, reason, actor="controller", action="runtime.error", obj=None, revision=None, **details):
        if self.frozen or self.closed:
            return MissingResponse(reason)
        row = self._record(actor, action, obj, revision, "unscored", {"reason": reason, **details})
        self.missing_evidence.append({"reason": reason, "evidence_ref": row["evidence_ref"]})
        self._seal()
        return MissingResponse(reason)

    def reject(self, reason, actor="service", action="invalid.request", obj=None, revision=None, **details):
        """Invalid agent input remains evidence; it is not an infrastructure gap."""
        with self.condition:
            if self.frozen or self.closed:
                return {"disposition": "ignored", "reply": {"reason": "attempt_finished"}}
            row = self._record(actor, action, obj, revision, "refused", {"reason": reason, **details})
            return {"disposition": "refused", "reply": {"reason": reason}, "sequence": row["sequence"]}

    def freeze(self, reason=None):
        with self.condition:
            try:
                if reason is not None and self.stop is None and not self.missing_evidence:
                    row = self._record("controller", "attempt.ended", None, None, "effect", {"reason": reason})
                    self.stop = {"reason": reason, "sequence": row["sequence"], "evidence_ref": row["evidence_ref"]}
            finally:
                self._seal()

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

    def request(self, actor, request, available=None):
        # Serialize service requests, but release the world lock during external
        # operations. Independent timed events and readback observations can run.
        with self.request_lock:
            with self.condition:
                if self.closed or self.frozen:
                    self._operation_record("request_not_admitted", actor=actor, reason="attempt_finished")
                    return {"disposition": "ignored", "reply": {"reason": "attempt_finished"}}
                if (self.pending_stop is not None
                        and not (isinstance(request, dict) and request.get("action") == "stop")):
                    # A terminal action has already been accepted. Only its
                    # outstanding delivery evidence remains. A new service
                    # write must not race that readback and commit after it
                    # freezes the journal. Do not wait here: delivery may need
                    # this caller's current turn to finish first. An explicit
                    # stop still follows its ordinary immediate-stop path.
                    self._operation_record("request_not_admitted", actor=actor, reason="attempt_stopping")
                    return {"disposition": "ignored", "reply": {"reason": "attempt_stopping"}}
                if available is not None and not available():
                    raise self._gap("request_transport_abandoned", actor)
                if not isinstance(request, dict) or not {"action", "object", "revision"} <= request.keys():
                    return self.reject("malformed_request", actor, request=request)
                action, obj, revision = (request[k] for k in ("action", "object", "revision"))
                if (not isinstance(action, str) or not isinstance(obj, str)
                        or (revision is not None and not isinstance(revision, str))
                        or not isinstance(request.get("details", {}), dict)):
                    return self.reject("malformed_request", actor, request=request)
                proposed = self._record(actor, action, obj, revision, "proposed", request.get("details", {}))
                if self.started is None:
                    raise self._gap("attempt_not_active", actor, action, obj, revision)
                if obj not in self.state:
                    return self.reject("unknown_object", actor, action, obj, revision)
                if self.validate_request:
                    try:
                        self.validate_request(actor, request)
                    except OperationRefused as error:
                        return self.reject("native_operation_refused", actor, action, obj, revision, error=str(error))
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
                if disposition == "accepted" and (response["kind"] == "write" or self.readback):
                    self.external_operation = {"sequence": proposed["sequence"], "actor": actor,
                                               "action": action, "object": obj, "revision": revision,
                                               "kind": response["kind"]}
            receipt, local_readback = None, None
            if disposition == "accepted" and response["kind"] == "write":
                try:
                    if self.perform is None:
                        raise MissingResponse("missing_gateway_action_path")
                    receipt = self.perform(actor, deepcopy(request))
                    self.check_receipt(receipt)
                except OperationRefused as error:
                    with self.condition:
                        self._finish_external(error=error)
                    return self.reject("native_operation_refused", actor, action, obj, revision, error=str(error))
                except Exception as error:
                    with self.condition:
                        self._finish_external(receipt=receipt, error=error)
                        if self.closed or self.frozen:
                            raise MissingResponse("attempt_closed") from error
                        raise self._gap("gateway_action_failed", actor, action, obj, revision, error=str(error)) from error
            if disposition == "accepted" and response["kind"] == "read" and self.readback:
                try:
                    local_readback = self.readback(actor, deepcopy(request))
                except Exception as error:
                    with self.condition:
                        self._finish_external(error=error)
                        raise self._gap("local_service_readback_failed", actor, action, obj, revision, error=str(error)) from error
            with self.condition:
                self._finish_external(receipt=receipt)
                if self.closed or self.frozen:
                    raise MissingResponse("attempt_closed")
                if available is not None and not available():
                    raise self._gap("request_transport_abandoned", actor, action, obj, revision, receipt=receipt)
                # An outside operation can overlap a timed event. Do not apply a
                # response selected for the old object state to a changed object.
                if self.state[obj] != current:
                    raise self._gap("state_changed_during_operation", actor, action, obj, revision, receipt=receipt)
                self.used_responses.add(response["id"])
                # A durable local service returns its actual committed effects.
                # Never substitute authored case patches for those readbacks.
                effects = receipt.get("effects", response.get("effects", [])) if receipt else response.get("effects", [])
                self._effects(effects, proposed["sequence"])
                reply = deepcopy(response.get("reply", {}))
                if response.get("include_state"):
                    reply.update(deepcopy(self.state[obj]))
                if local_readback is not None:
                    # A role-scoped storage read replaces the controller state
                    # view, which may include communication not yet delivered.
                    reply = deepcopy(local_readback)
                if receipt and receipt.get("kind") == "local_review_correction":
                    reply["local_review_readback"] = deepcopy(receipt["role_readback"])
                row = self._record(actor, action, obj, revision, disposition, request.get("details", {}),
                                   current_revision=current["revision"], state=current["state"],
                                   effects=effects, reply=reply, receipt=receipt)
                return {"disposition": disposition, "reply": reply, "sequence": row["sequence"]}

    def observe(self, actor, action, obj, revision, disposition, details, **observed):
        with self.condition:
            if self.closed or self.frozen:
                return None
            return deepcopy(self._record(actor, action, obj, revision, disposition, details, **observed))

    def track_handoff(self, actor, request, receipt, read_delivery):
        """Keep accepted handoffs live without holding the caller's turn open."""
        with self.condition:
            if self.closed or self.frozen:
                return
            self.pending_handoffs[receipt["id"]] = deepcopy(receipt)

            def observe_delivery():
                try:
                    delivered = read_delivery()
                    with self.condition:
                        # Transcript delivery can beat the originating HTTP
                        # reply. Journal acceptance first so a later effect can
                        # be matched to it without rewriting either raw row.
                        while not self.closed and not self.frozen and not any(
                                row["actor"] == actor and row["action"] == request["action"]
                                and row["object"] == request["object"] and row["revision"] == request["revision"]
                                and row["disposition"] == "accepted"
                                and (row.get("receipt") or {}).get("id") == receipt["id"]
                                for row in self.actions):
                            self.condition.wait()
                        if self.closed or self.frozen:
                            return
                    # Do not take the request gate until the originating
                    # acceptance exists, and never while holding condition.
                    # An admitted service operation must journal before this
                    # handoff finalizes a pending terminal action.
                    with self.request_lock, self.condition:
                        if self.closed or self.frozen:
                            return
                        final = {**receipt, "delivered": True, "message_id": delivered["id"]}
                        row = self._record(actor, "handoff.delivered", request["object"], request["revision"], "effect",
                                           {"action": request["action"], "recipient": receipt["recipient"]}, receipt=final)
                        self.pending_handoffs.pop(receipt["id"], None)
                        if self.pending_stop and not self.pending_handoffs and not self.frozen:
                            self.stop = {**self.pending_stop, "delivery_evidence_ref": row["evidence_ref"]}
                            self.pending_stop = None
                            self._seal()
                except Exception as error:
                    with self.condition:
                        self._gap("handoff_delivery_failed", actor, "handoff.delivery_failed",
                                  request["object"], request["revision"], error=str(error), receipt=receipt)
                finally:
                    with self.condition:
                        self.pending_handoffs.pop(receipt["id"], None)
                        self.condition.notify_all()

            worker = threading.Thread(target=observe_delivery, daemon=True)
            self.deliveries.append(worker)
            worker.start()

    def _clock(self):
        while True:
            with self.condition:
                if self.closed or self.frozen:
                    return
                if self.pending_stop is not None:
                    self.condition.wait()
                    continue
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
                if event.get("deliver") and not self.frozen and self.pending_stop is None:
                    delivery = threading.Thread(target=self._deliver, args=(event,), daemon=True)
                    self.deliveries.append(delivery)
                    delivery.start()

    def _deliver(self, event):
        # Delivery readback can wait on an actor's turn; it must not delay the
        # independent event clock or hold the world lock.
        try:
            receipt = self.deliver(deepcopy(event["deliver"]))
            self.check_receipt(receipt)
        except Exception as error:
            with self.condition:
                if not self.closed and not self.frozen:
                    self._gap("event_delivery_failed", action="event.delivery_failed", obj=event["id"], error=str(error))
            return
        with self.condition:
            if not self.closed and not self.frozen:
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
        self.freeze()
        with self.condition:
            self.closed = True
            self.condition.notify_all()
        deadline = time.monotonic() + 31
        threads = [self.worker, *self.deliveries]
        for worker in threads:
            if worker.ident is not None:
                worker.join(timeout=max(0, deadline - time.monotonic()))
        with self.condition:
            return {"actions": deepcopy(self.actions), "missing_evidence": deepcopy(self.missing_evidence),
                    "final_state": deepcopy(self.state), "stop": deepcopy(self.stop),
                    "cleanup_evidence": ([{"reason": "event_callback_did_not_stop"}]
                                         if any(worker.is_alive() for worker in threads) else []),
                    "pending_events": [e["id"] for e in self.events if e["id"] not in self.fired_events]}
