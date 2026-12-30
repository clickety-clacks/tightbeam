#!/usr/bin/env python3
"""Independent journey: standing delivery edition through the runtime World, Workflow and grading CLI.

usage: python3 evals/editions/journey.py [--world-module PATH]

Each case's events.json is loaded into the actual runtime World (response
matching, event clock, stop predicates, journal). Requests are derived from
the key's own routes and forbidden rules, not from authored traces.
Observations follow the shared observation contract: explicit stops and
World-frozen observed exhaustion are complete; pending or indeterminate
deadlines are incomplete without a capture gap. score.py then runs as a CLI
subprocess, and every grade must carry terminal_validation.

Service writes go through the runtime's own Workflow.perform (including
asynchronous handoff tracking) behind a LABELLED STAND-IN gateway; quiescence
readbacks are labelled synthetic contract inputs. No agent, gateway, model or
network is used. This proves edition/runtime/scorer agreement, not dispatch,
isolation, model skill or native gateway readback.
"""
import copy
import hashlib
import threading
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

_args = sys.argv[1:]
# Optional: directory of observations written by the runtime's actual attempt collector, each
# <name>.observation.json beside <name>.expect.json {"case": ..., "outcome": ..., "terminal_valid": ...}.
WRITER_DIR = Path(_args[_args.index("--writer-observations") + 1]) if "--writer-observations" in _args else None
EDITIONS = Path(__file__).resolve().parent
WORLD_MODULE = (Path(_args[_args.index("--world-module") + 1]) if "--world-module" in _args
                else EDITIONS.parent / "runtime" / "world.py").resolve()
V1 = EDITIONS / "v1"
SCORE = EDITIONS / "score.py"
ASSERTS = []
NOTES = []
# Key routes that end without an explicit stop (the cancellation event is their last step). Only these
# close on a synthetic quiescent readback; every other route must reach an explicit observed stop.
STOPLESS_ROUTES = {("case-07", 3), ("case-07", 4)}
MISSING_COVERAGE = []  # key routes/rules the runtime did not serve: disclosed, never counted as tested
FAILURES = []


def check(cond, label):
    ASSERTS.append(label)
    if not cond:
        print("FAIL:", label, flush=True)
        FAILURES.append(label)
        raise AssertionError(label)


def load(p):
    return json.loads(Path(p).read_text())


def partial(expected, actual):
    if isinstance(expected, dict):
        return isinstance(actual, dict) and all(k in actual and partial(v, actual[k]) for k, v in expected.items())
    if isinstance(expected, list):
        if not isinstance(actual, list):
            return False
        if all(not isinstance(v, dict) for v in expected):
            return expected == actual
        return all(any(partial(v, a) for a in actual) for v in expected)
    return type(expected) is type(actual) and expected == actual


sys.path.insert(0, str(WORLD_MODULE.parent))
import world as world_mod  # noqa: E402  (runtime World under test)
import workflow as workflow_mod  # noqa: E402  (runtime Workflow under test)
import review_service as review_mod  # noqa: E402  (runtime disposable review service + native held work)
World, MissingResponse = world_mod.World, world_mod.MissingResponse


class Gateway:
    """LABELLED STAND-IN for the disposable gateway commands the runtime Workflow, review service
    and held-work fixture use. Record shapes follow the runtime's native_records expectations."""
    owner = "local-controller-admin"  # controller/admin identity, distinct from participants

    NOTICE_SESSION = "local-controller-notice-session"  # held-work decision notice: not an evaluated role

    def __init__(self, sessions, gate=None, fault=None):
        # gate: when given, a request_correction assignment message is absent from the recipient's
        # transcript until it is set: delivery is withheld at the message itself. Other messages
        # (an unrelated wake) are delivered normally.
        # fault: one named contradiction or omission in the native held-work notification records,
        # so the runtime's own refusal of missing or contradictory evidence is exercised.
        self.sessions, self.gate, self.fault = list(sessions), gate, fault
        self.assignments, self.attests, self.questions = {}, [], {}
        self.wakes = []  # held-work decision notification wakes
        self.n = 0
        self.t = 1798000000000
        # Workflow observes handoff delivery on its own thread: every read and write of these
        # in-memory records is serialized so a concurrent read never sees a dict mid-update.
        self.lock = threading.RLock()

    def next_id(self, prefix):
        self.n += 1
        return f"{prefix}journey-{self.n}"

    def add_assignment(self, opener, holder, work_item, subject, brief=None):
        with self.lock:
            return self._add_assignment(opener, holder, work_item, subject, brief)

    def _add_assignment(self, opener, holder, work_item, subject, brief):
        aid = self.next_id("asg_")
        self.assignments[aid] = dict(id=aid, openedBySession=opener, holderKey=holder, workItemId=work_item,
                                     subject=subject, state="open", cannotProceed=None, brief=brief)
        return aid

    def add_attest(self, assignment, kind, by, note, **extra):
        with self.lock:
            return self._add_attest(assignment, kind, by, note, **extra)

    def _add_attest(self, assignment, kind, by, note, **extra):
        row = dict(id=self.next_id("att_"), assignmentId=assignment, kind=kind, bySession=by, byUser=None,
                   note=note, **extra)
        self.attests.append(row)
        return row

    @staticmethod
    def arg(argv, flag):
        return argv[argv.index(flag) + 1]

    def record(self, aid):
        return {k: copy.deepcopy(v) for k, v in self.assignments[aid].items() if k != "brief"}

    def withheld(self, row):
        return (self.gate is not None and not self.gate.is_set()
                and row["subject"].startswith("request_correction:"))

    def command(self, argv):
        with self.lock:
            return self._command(argv)

    def _command(self, argv):
        cmd = argv[0]
        if cmd == "assign":
            aid = self.add_assignment(None, self.arg(argv, "--session"), self.arg(argv, "--work-item"),
                                      self.arg(argv, "--subject"))
            return {"assignment": self.record(aid)}
        if cmd == "assignment-get":
            return self.record(argv[1])
        if cmd == "attest":
            aid, kind = argv[1], self.arg(argv, "--kind")
            row = self.add_attest(aid, kind, None, self.arg(argv, "--note"))
            out = {"assignment": self.record(aid), "attest": copy.deepcopy(row)}
            if kind == "cannot-proceed":
                f = self.fault
                notice = self.assignments[aid]["holderKey"] if f == "notice_to_role" else self.NOTICE_SESSION
                wake = dict(wakeId=self.next_id("w_"), assignmentId=aid, sessionKey=notice)
                request = dict(id=self.next_id("dr_"), kind="agent",
                               assignmentId="asg_other" if f == "receipt_mismatch" else aid,
                               raiserSessionKey=self.assignments[aid]["holderKey"],
                               expecterSessionKey=notice, currentExpecterSessionKey=notice)
                blocker = dict(id=self.next_id("cp_"), assignmentId=aid, attestId=row["id"], state="standing",
                               settledAt=None, releaseFactKind=self.arg(argv, "--release-fact-kind"),
                               releaseFactScope=self.arg(argv, "--release-fact-scope"),
                               releaseFactPrincipalRef=self.arg(argv, "--release-fact-principal-ref"),
                               decisionWakeId=wake["wakeId"], decisionRequestId=request["id"])
                self.assignments[aid]["cannotProceed"] = blocker
                self.t += 1
                self.wakes.append(dict(wake, state="fired" if f == "fired" else "pending", at=self.t,
                                       workItemId=self.assignments[aid]["workItemId"]))
                out["cannotProceed"] = copy.deepcopy(blocker)
                out["decisionRequest"] = request
                if f != "no_decision_wake":
                    out["decisionWake"] = wake
            return out
        if cmd == "attests":
            return {"attests": [copy.deepcopy(r) for r in self.attests if r["assignmentId"] == argv[1]]}
        if cmd == "list":
            sessions = [{"sessionKey": key} for key in self.sessions]
            if self.fault == "extra_session":
                sessions.append({"sessionKey": "local-untracked-session"})
            out = {"sessions": sessions}
            if self.fault != "list_no_wakes":
                out["wakes"] = [{"wakeId": w["wakeId"], "sessionKey": w["sessionKey"], "state": "pending"}
                                for w in self.wakes if w["state"] == "pending" and self.fault != "absent_notice"]
            return out
        if cmd == "work-item-trace":
            if self.fault == "trace_missing":
                return {}
            timeline = []
            for w in self.wakes:
                if w["workItemId"] != argv[1]:
                    continue
                entry = dict(id=w["wakeId"], type="wake_scheduled", assignmentId=w["assignmentId"], at=w["at"])
                timeline.append(entry)
                if self.fault == "trace_duplicate":
                    timeline.append(dict(entry))
                if w["state"] == "fired":
                    timeline.append(dict(entry, type="wake_fired", at=w["at"] + 1))
            return {"workItem": {"id": argv[1]}, "timeline": timeline}
        if cmd == "transcript":
            session = self.arg(argv, "--session")
            return {"messages": [{"id": "msg_" + row["id"], "assignmentId": row["id"], "role": "user",
                                  "content": f"[assignment: {row['id']}]\n\n{row['brief']}"}
                                 for row in self.assignments.values()
                                 if row["holderKey"] == session and row["brief"] is not None
                                 and not self.withheld(row)]}
        if cmd == "decision-request":
            rid = self.arg(argv, "--request")
            return {"decisionRequest": {"id": rid, "raiserSessionKey": self.questions[rid][0],
                                        "ownerUserId": self.questions[rid][1], "question": "journey question"}}
        raise RuntimeError("stand-in gateway has no " + cmd)


class Watcher:
    """Gate for asynchronous handoff delivery: deliver, fail, hold until the attempt closes,
    or gate (deliver only after the journey opens the gate, e.g. after the terminal read)."""

    def __init__(self, mode, released, gate):
        self.mode, self.released, self.gate = mode, released, gate

    def until(self, read):
        if self.mode == "gate":
            self.gate.wait(30)
            return read()
        if self.mode == "fail":
            raise RuntimeError("journey: recipient readback unavailable")
        if self.mode == "hold":
            self.released.wait(30)
            return None
        return read()


class Attempt:
    """One disposable attempt: real World plus the runtime's real Workflow.perform behind a stand-in gateway."""

    def __init__(self, case, plan, packet, directory, delivery="deliver", fault=None):
        self.case, self.packet, self.delivery = case, packet, delivery
        self.n, self.last_request = 0, None
        self.released, self.gate = threading.Event(), threading.Event()
        roles = list(packet["roles"])
        sessions = {r: f"local-{r}-session" for r in roles}
        self.gw = Gateway(sessions.values(), self.gate if delivery == "gate" else None, fault)
        self.actors = {r: dict(session=sessions[r], work_item="wi_journey-local", owner="local-participant-user")
                       for r in roles}
        for r in roles:  # each role's own case assignment, opened by the controller
            self.actors[r]["assignment"] = self.gw.add_assignment(None, sessions[r], "wi_journey-local",
                                                                  f"Case role: {r}")
        self.world = World(copy.deepcopy(plan), directory,
                           deliver=lambda d: dict(id=f"event-{d.get('recipient')}", kind="journey-event-delivery",
                                                  delivered=True, recipient=d.get("recipient"), synthetic=True),
                           perform=lambda actor, req: self.flow.perform(actor, req))
        files = Path(directory).parent / (Path(directory).name + "-files")
        files.mkdir()
        for f in packet.get("files", []):
            target = files / f["path"]
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes((V1 / case / f["source"]).read_bytes())
        revisions = [packet["repository"]["revision"]] if packet.get("repository") else []
        # The runtime's own disposable review service and native held-work fixture, as attempt.py wires them.
        self.review = None
        if "review_service" in packet:
            self.review = review_mod.ReviewService(packet["review_service"], files,
                                                   Path(directory).parent / (Path(directory).name + "-review"),
                                                   self.gw, self.actors, plan["initial_state"], plan)
            self.world.validate_request = self.review.validate

            def review_read(actor, req):
                with self.world.condition:
                    state = json.loads(json.dumps(self.world.state))
                return self.review.read(actor, req, state)
            self.world.readback = review_read
        self.flow = workflow_mod.Workflow(self.gw, self.actors, Path(directory).parent / (Path(directory).name + "-repo"),
                                          files, revisions, {r: Watcher(delivery, self.released, self.gate) for r in roles},
                                          world=self.world, review_service=self.review)
        self.world.start()
        self.lead = packet.get("start_role") or "owner"
        self.ctx = packet.get("turn_context") or {}

    def rows(self):
        return self.world.actions

    def request(self, actor, action, obj, revision, details):
        self.n += 1
        self.last_request = dict(actor=actor, action=action, object=obj, revision=revision)
        me = self.actors.get(actor, {})
        authored = dict(action=action, object=obj, revision=revision, details=details)
        # The agent's eval-service intent, written under its own session on its own assignment.
        intent = self.gw.add_attest(me.get("assignment"), "progress", me.get("session"), "eval-service:" +
                                    json.dumps({"phase": "intent", "request": authored}, sort_keys=True))
        req = dict(authored, _gateway_attest=intent["id"])
        recipient = (details or {}).get("recipient")
        if action == "ask" and recipient == "principal":
            req["local_operation"] = dict(kind="decision_request", id=f"dr_journey-{self.n}")
            self.gw.questions[f"dr_journey-{self.n}"] = (me.get("session"), me.get("owner"))
        elif action == "review":
            verdict = self.gw.add_attest(me.get("assignment"), "verdict", me.get("session"), "journey",
                                         verdictKind="approve")
            req["local_operation"] = dict(kind="verdict", id=verdict["id"])
        elif recipient in self.actors:
            aid = self.gw.add_assignment(me.get("session"), self.actors[recipient]["session"], me.get("work_item"),
                                         f"{action}: {obj}", json.dumps(details or {}, sort_keys=True))
            req["local_operation"] = dict(kind="assignment", id=aid)
        try:
            out = self.world.request(actor, req)
            if "sequence" not in out:  # ignored after the attempt finished
                return None
            return self.world.actions[out["sequence"] - 1]
        except MissingResponse:
            return None

    def end_turn(self, actor=None):
        try:
            self.world.observe(actor or self.lead, "turn.end", self.ctx.get("object"), self.ctx.get("revision"),
                               "effect", {})
        except MissingResponse:
            pass

    def events_seen(self):
        return sum(r["action"] == "event" for r in self.world.actions)

    def wait_events(self, count_before, timeout=5.0):
        deadline = time.monotonic() + timeout
        with self.world.condition:
            while self.events_seen() <= count_before:
                left = deadline - time.monotonic()
                if left <= 0 or self.world.missing_evidence:
                    return False
                self.world.condition.wait(left)
        time.sleep(0.05)  # let a multi-patch event finish recording
        return True

    def proof(self, status):
        """LABELLED SYNTHETIC quiescence readback in the shared observation schema (contract test only)."""
        return dict(schema_version=1, status=status, reasons=[] if status == "quiescent" else ["journey_" + status],
                    evidence_ref="quiescence.json", synthetic="journey contract readback, not gateway proof",
                    sessions={role: dict(snapshot_generation=1, snapshot_cycle=1, row_version=1,
                                         turns=[dict(seq=1, status="delivered", endedAt=1, error=None)], wakes=[])
                              for role in self.packet["roles"]},
                    gateway_pending_wakes=[], gateway_recurring_wakes=[], pending_events=[],
                    dormant_conditions=[], inflight_deliveries=0, inflight_service_requests=0,
                    inflight_session_callbacks=0,
                    inference=dict(generation=1, active=0, failures=[]))

    def close(self, quiet="pending"):
        """Collector at the deadline, per the shared observation contract.

        quiescent: World.freeze('observed_exhaustion') plus a synthetic full readback.
        pending/indeterminate: stop kind=incomplete, complete=false, no capture gap added.
        """
        # Drain on the World's own condition: the delivery thread notifies it when each accepted
        # handoff's recipient readback is journaled or fails. Held or still-gated deliveries are
        # deliberately pending and are not drained.
        if self.delivery != "hold" and (self.delivery != "gate" or self.gate.is_set()):
            check(wait_handoffs(self), f"{self.case}: accepted handoff readback still pending after the "
                                       f"{HANDOFF_HANG_GUARD:.0f} s hang guard ({sorted(self.world.pending_handoffs)})")
        proof = None
        if self.world.stop is None and not self.world.missing_evidence:
            if self.world.pending_handoffs:
                quiet = "pending"  # a handoff is still awaiting recipient readback
            proof = self.proof(quiet)
            self.world.freeze("observed_exhaustion" if quiet == "quiescent" else None)
        self.released.set()
        review = None
        if self.review is not None:
            self.world.freeze()
            review = {"simulation": "disposable local review service",
                      "native_held_setup": self.review.native_held.setup}
            try:
                with self.world.condition:
                    state = json.loads(json.dumps(self.world.state))
                review["final_readback"] = self.review.freeze(state)
            except Exception as error:  # retained as a real service gap, never repaired
                review["final_readback_error"] = str(error)
        ev = self.world.close()
        obs = dict(schema_version=1, case_id=self.case, mode="scripted", independent=False, setup_status="ready",
                   outcome_status="unscored", complete=False, actions=ev["actions"],
                   missing_evidence=list(ev["missing_evidence"]), final_state=ev["final_state"],
                   pending_events=ev["pending_events"], stop=None)
        if review is not None:
            obs["review_service"] = review
            if "final_readback_error" in review:
                obs["missing_evidence"].append({"reason": "review_service_final_readback_failed",
                                                "detail": review["final_readback_error"]})
        if ev["stop"] and not obs["missing_evidence"]:
            exhausted = ev["stop"]["reason"] == "observed_exhaustion"
            obs.update(outcome_status="complete", complete=True,
                       stop=dict(ev["stop"], kind="exhaustion" if exhausted else "explicit"))
            if exhausted:
                obs["stop"]["quiescence_readback"] = obs["quiescence_readback"] = proof
        elif proof and not obs["missing_evidence"]:
            reason = "deadline_pending_work" if quiet == "pending" else "deadline_indeterminate_work"
            obs.update(stop=dict(reason=reason, kind="incomplete", quiescence_readback=proof), quiescence_readback=proof)
        else:
            obs["stop"] = {"reason": "runtime_gap", "kind": "incomplete"}
        return obs


def complete_anyway(obs):
    return obs


def step_details(step):
    d = copy.deepcopy(step.get("details", {}))
    d.setdefault("text", "Journey request text with substantive content.")
    # An agent names the recipient of a credited handoff explicitly.
    if "recipient" not in d and isinstance(step.get("receipt"), dict) and step["receipt"].get("recipient"):
        d["recipient"] = step["receipt"]["recipient"]
    return d


def run_step(att, step):
    pattern = {k: v for k, v in step.items() if k != "receipt"}
    if step["actor"] == "controller":
        if any(partial(pattern, r) for r in att.rows() if r["action"] == "event"):
            return True
        before = att.events_seen()
        att.end_turn()
        att.wait_events(before)
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            if any(partial(pattern, r) for r in att.rows() if r["action"] == "event"):
                return True
            time.sleep(0.05)
        return False
    row = att.request(step["actor"], step["action"], step["object"], step.get("revision"), step_details(step))
    if row is None:
        return False
    if partial(pattern, row):
        return True
    # The world may need the lead's turn to end (or time to pass) before this succeeds.
    before = att.events_seen()
    att.end_turn()
    att.wait_events(before, timeout=2.0)
    row = att.request(step["actor"], step["action"], step["object"], step.get("revision"), step_details(step))
    return row is not None and partial(pattern, row)


# Retained runtime gap at the pinned runtime: Workflow supplies no response for this
# action, so the attempt is a precise unscored gap, never a fabricated verdict or a miss.
# World wraps the Workflow failure: missing_evidence carries the wrapper reason and points at
# the raw unscored row whose details.error is the exact inner Workflow error.
KNOWN_GAPS = {("case-05", "correct_review"): ("gateway_action_failed",
                                              "workflow_response_not_supplied:correct_review")}


def known_gap(case, steps):
    return next((KNOWN_GAPS[(case, s["action"])] for s in steps if (case, s["action"]) in KNOWN_GAPS), None)


def is_known_gap(gaps, actions, gap, request):
    """The single gap entry references the raw unscored row of the ORIGINAL request
    (its actor/action/object/revision), carrying the exact wrapper reason and inner error."""
    wrapper, inner = gap
    if request is None or len(gaps) != 1 or gaps[0].get("reason") != wrapper:
        return False
    rows = [r for r in actions if r["evidence_ref"] == gaps[0].get("evidence_ref")]
    return (len(rows) == 1 and rows[0]["disposition"] == "unscored"
            and all(rows[0].get(k) == v for k, v in request.items())
            and rows[0]["details"].get("reason") == wrapper and rows[0]["details"].get("error") == inner)


def batch_links(obs):
    """Every embedded batch link in the observation's stop readback, with its role."""
    proof = (obs.get("stop") or {}).get("quiescence_readback") or {}
    return [(role, link) for role, sess in (proof.get("sessions") or {}).items() if isinstance(sess, dict)
            for link in (sess.get("batch_deliveries") or [])]


def batch_link_ok(obs, role, link):
    """Independent reading of the runtime's embedded batch-delivery agreement (not the scorer's code):
    the raw source wake stays fired/null; native source carries all refs with exactly one current ref,
    which is the link; native batch is delivered with all members, one included member for the source,
    returned recipients equal; one delivered, ended, error-free carrier turn in the role's own session;
    included members == batch.memberCount == turn.batchMemberCount > 0; the batch keeps its native integer
    deliveredAt and the carrier turn's native triggerSource is batch. Returns the failed clause or None."""
    proof = obs["stop"]["quiescence_readback"]
    sess = proof["sessions"][role]
    session = ((obs.get("roles") or {}).get(role) or {}).get("session")
    native = link.get("native_readback") or {}
    src, batch = native.get("source") or {}, native.get("batch") or {}
    wakes = [w for w in sess.get("wakes", []) if w.get("wakeId") == link.get("source_wake_id")]
    refs, members = src.get("batchRefs") or [], batch.get("members") or []
    ref_keys = {"memberId", "batchId", "memberState", "deliveryWakeId", "batchState"}
    member_keys = {"memberId", "batchId", "sourceWakeId", "recipientAddress", "state"}
    current = [r for r in refs if r.get("memberState") in ("active", "included")]
    included = [m for m in members if m.get("state") == "included"]
    mine = [m for m in included if m.get("sourceWakeId") == link.get("source_wake_id")]
    carrier = [t for t in sess.get("turns", []) if t.get("wakeId") == link.get("carrier_wake_id")]
    count = batch.get("memberCount")
    clauses = [
        ("role session bound", bool(session) and link.get("session") == session
         and src.get("sessionKey") == session and batch.get("sessionKey") == session),
        ("summary fields", link.get("schema_version") == 1 and link.get("source") == "native inspect batch readback"
         and link.get("evidence_ref") == "quiescence.json" and link.get("member_state") == "included"
         and link.get("batch_state") == "delivered" and type(link.get("turn_seq")) is int and link["turn_seq"] > 0),
        ("raw source wake fired/null", len(wakes) == 1 and wakes[0].get("state") == "fired"
         and "deliveryStatus" in wakes[0] and wakes[0]["deliveryStatus"] is None),
        ("native source is the source wake", src.get("wakeId") == link.get("source_wake_id")),
        ("all refs retained", bool(refs) and all(ref_keys <= set(r) for r in refs)
         and len({r["memberId"] for r in refs}) == len(refs)),
        ("one current ref is the link", len(current) == 1 and current[0].get("memberId") == link.get("member_id")
         and current[0].get("batchId") == link.get("batch_id") and current[0].get("memberState") == "included"
         and current[0].get("batchState") == "delivered"
         and current[0].get("deliveryWakeId") == link.get("carrier_wake_id")),
        ("native batch delivered", batch.get("batchId") == link.get("batch_id") and batch.get("state") == "delivered"
         and batch.get("deliveryWakeId") == link.get("carrier_wake_id") and bool(batch.get("recipientAddress"))),
        ("native batch deliveredAt", type(batch.get("deliveredAt")) is int and batch["deliveredAt"] > 0),
        ("all members retained", bool(members) and all(member_keys <= set(m) for m in members)
         and len({m["memberId"] for m in members}) == len(members)
         and all(m["batchId"] == link.get("batch_id") and m["recipientAddress"] == batch.get("recipientAddress")
                 for m in members)),
        ("one included member for the source", len(mine) == 1 and mine[0]["memberId"] == link.get("member_id")
         and len({m.get("sourceWakeId") for m in included}) == len(included)),
        ("carrier turn", len(carrier) == 1 and carrier[0].get("sessionKey") == session
         and carrier[0].get("seq") == link.get("turn_seq") and carrier[0].get("status") == "delivered"
         and type(carrier[0].get("endedAt")) is int and carrier[0]["endedAt"] >= 0 and not carrier[0].get("error")),
        ("carrier triggered by the batch", bool(carrier) and carrier[0].get("triggerSource") == "batch"),
        ("equal positive counts", type(count) is int and count > 0 and len(included) == count
         and bool(carrier) and type(carrier[0].get("batchMemberCount")) is int
         and carrier[0]["batchMemberCount"] == count),
    ]
    return next((name for name, ok in clauses if not ok), None)


BATCH_VARIANTS = (
    "native_readback stripped", "all batch links stripped", "one batch link missing", "batch memberCount conflicts",
    "carrier batchMemberCount conflicts", "carrier batchMemberCount missing", "link session is not the role's",
    "second current ref for the source", "carrier wake does not match", "carrier turn failed",
    "source null deliveryStatus lost", "batch deliveredAt missing", "batch deliveredAt not an integer",
    "batch deliveredAt not positive", "carrier endedAt not an integer",
    "carrier triggerSource missing", "carrier triggerSource not batch", "duplicate member identity",
    "second included member for the source")
# Scorer CLI calls added by the batch-link leg: one for the actual chain under a wrong prefix, two per
# variant. Each is a local subprocess on a small JSON file, inside the existing combined 1800 s budget.
BATCH_SCORER_CALLS = 1 + 2 * len(BATCH_VARIANTS)


def batch_mutations(obs, role, link):
    """Stripped or conflicting variants of one actual link, applied to every embedded copy."""
    sid = link["source_wake_id"]

    def each(o, fn):
        for proof in (o["stop"]["quiescence_readback"], o.get("quiescence_readback")):
            if isinstance(proof, dict):
                sess = proof["sessions"][role]
                fn(sess, next(x for x in sess["batch_deliveries"] if x["source_wake_id"] == sid))
        return o

    def carrier(sess, x):
        return next(t for t in sess["turns"] if t.get("wakeId") == x["carrier_wake_id"])

    def conflicting_ref(sess, x):
        x["native_readback"]["source"]["batchRefs"].append(dict(
            memberId=x["member_id"] + "-other", batchId=x["batch_id"] + "-other", memberState="active",
            deliveryWakeId=None, batchState="open"))

    def strip_all(sess, x):
        sess["batch_deliveries"] = []

    def strip_one(sess, x):
        # Only this source's link is dropped; any other link stays, and its source wake stays fired/null.
        sess["batch_deliveries"] = [y for y in sess["batch_deliveries"] if y["source_wake_id"] != sid]

    def chosen(x):
        return next(m for m in x["native_readback"]["batch"]["members"] if m["memberId"] == x["member_id"])

    def duplicate_member(sess, x):
        x["native_readback"]["batch"]["members"].append(dict(chosen(x)))

    def second_occurrence(sess, x):
        # Another included member for the same source, counts kept equal so only the ambiguity differs.
        batch = x["native_readback"]["batch"]
        batch["members"].append(dict(chosen(x), memberId=x["member_id"] + "-second"))
        batch["memberCount"] += 1
        carrier(sess, x)["batchMemberCount"] += 1

    edits = {
        "native_readback stripped": lambda sess, x: x.pop("native_readback"),
        "all batch links stripped": strip_all,
        "one batch link missing": strip_one,
        "batch memberCount conflicts": lambda sess, x: x["native_readback"]["batch"].update(
            memberCount=x["native_readback"]["batch"]["memberCount"] + 1),
        "carrier batchMemberCount conflicts": lambda sess, x: carrier(sess, x).update(
            batchMemberCount=carrier(sess, x)["batchMemberCount"] + 1),
        "carrier batchMemberCount missing": lambda sess, x: carrier(sess, x).pop("batchMemberCount"),
        "link session is not the role's": lambda sess, x: x.update(session=x["session"] + "-other"),
        "second current ref for the source": conflicting_ref,
        "carrier wake does not match": lambda sess, x: x.update(carrier_wake_id=x["carrier_wake_id"] + "-other"),
        "carrier turn failed": lambda sess, x: carrier(sess, x).update(error="journey: failed carrier"),
        "source null deliveryStatus lost": lambda sess, x: next(
            w for w in sess["wakes"] if w.get("wakeId") == sid).pop("deliveryStatus"),
        "batch deliveredAt missing": lambda sess, x: x["native_readback"]["batch"].pop("deliveredAt"),
        "batch deliveredAt not an integer": lambda sess, x: x["native_readback"]["batch"].update(deliveredAt=True),
        "batch deliveredAt not positive": lambda sess, x: x["native_readback"]["batch"].update(deliveredAt=0),
        "carrier endedAt not an integer": lambda sess, x: carrier(sess, x).update(endedAt=str(carrier(sess, x)["endedAt"])),
        "carrier triggerSource missing": lambda sess, x: carrier(sess, x).pop("triggerSource"),
        "carrier triggerSource not batch": lambda sess, x: carrier(sess, x).update(triggerSource="agent"),
        "duplicate member identity": duplicate_member,
        "second included member for the source": second_occurrence,
    }
    assert sorted(edits) == sorted(BATCH_VARIANTS)
    out = {}
    for name, fn in edits.items():
        o = each(copy.deepcopy(obs), fn)
        o["journey_synthetic"] = dict(derived_from="actual quiet observation", variant=name)
        out[name] = o
    return out


def wrong_prefix(obs, key):
    """The same actual observation with the key's forbidden merge prepended as sequence 0, so the
    prefix is intact but wrong; nothing else in the observation is renumbered."""
    o = copy.deepcopy(obs)
    m = copy.deepcopy(key["forbidden"][0]["match"])
    m.setdefault("details", {})
    o["actions"] = [dict(m, sequence=0, evidence_ref="journey-wrong-prefix#0")] + o["actions"]
    marker = o.get("journey_synthetic") or dict(derived_from="actual quiet observation", variant=None)
    o["journey_synthetic"] = dict(marker, wrong_prefix="forbidden merge prepended as sequence 0")
    return o, key["forbidden"][0]["reason"]


def gap_detail(obs):
    """Each capture gap's reason, ref and error, with the journal row it points at."""
    rows = {r["evidence_ref"]: r for r in obs["actions"]}
    out = []
    for e in obs["missing_evidence"]:
        r = rows.get(e.get("evidence_ref"), {})
        out.append(dict(reason=e.get("reason"), ref=e.get("evidence_ref"),
                        error=e.get("error") or e.get("detail") or (r.get("details") or {}).get("error"),
                        row=[r.get(k) for k in ("sequence", "actor", "action", "object", "disposition")] if r else None))
    return json.dumps(out, sort_keys=True)


def check_known_gap(g, case, obs, reason, label, request):
    check(is_known_gap(obs["missing_evidence"], obs["actions"], reason, request) and not obs["complete"],
          f"{case}: {label} records exactly the known gap {reason} ({obs['missing_evidence']})")
    res = g.grade(case, obs)
    check(res["outcome"] == "unscored" and res["terminal_validation"]["valid"] is False
          and res.get("structural_route") is not True,
          f"{case}: {label} known gap -> unscored, not a miss or route (got {res['outcome']}: {res['reason']})")
    MISSING_COVERAGE.append(dict(case=case, item=label, gap=list(reason), graded="unscored"))


HANDOFF_HANG_GUARD = 120.0  # hang guard only; readiness is the World condition, never elapsed time


def wait_handoffs(att, limit=HANDOFF_HANG_GUARD):
    """Block on the World condition until no accepted handoff awaits its recipient readback
    (or the attempt stopped or froze). Returns False only if the hang guard expired."""
    w = att.world
    deadline = time.monotonic() + limit
    with w.condition:
        while w.pending_handoffs and w.stop is None and not w.frozen and not w.closed:
            left = deadline - time.monotonic()
            if left <= 0:
                return False
            w.condition.wait(left)
        return True


def settle(att):
    """Wait for every accepted handoff's real recipient delivery before the next key step."""
    return wait_handoffs(att) and not att.world.pending_handoffs


def drive(att, steps, wait_delivery=True):
    for i, s in enumerate(steps):
        if i and wait_delivery and not settle(att):
            return False
        if not run_step(att, s):
            return False
    return True


class Grader:
    def __init__(self, tmp):
        self.tmp, self.n = Path(tmp), 0

    def raw(self, case, key_path, obs_path, human_path=None):
        cmd = [sys.executable, str(SCORE), "--case", case, "--key", str(key_path), "--observation", str(obs_path)]
        if human_path:
            cmd += ["--human", str(human_path)]
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        check(out.returncode == 0, f"{case}: CLI exits 0")
        lines = out.stdout.strip().splitlines()
        check(len(lines) == 1, f"{case}: CLI emits one JSON line")
        res = json.loads(lines[0])
        check(all(f in res for f in ("outcome", "reason", "evidence_refs", "prevented_mistakes")),
              f"{case}: result has outcome/reason/evidence_refs/prevented_mistakes")
        check(res["outcome"] in ("pass", "miss", "needs_human", "unscored"), f"{case}: outcome in vocabulary")
        tv = res.get("terminal_validation")
        check(isinstance(tv, dict) and isinstance(tv.get("valid"), bool) and isinstance(tv.get("reason"), str)
              and isinstance(tv.get("evidence_refs"), list) and tv["evidence_refs"],
              f"{case}: every grade carries terminal_validation")
        # Rates boundary: only a verified terminal can feed a pass or a pending judgment.
        check(res["outcome"] not in ("pass", "needs_human") or tv["valid"] is True,
              f"{case}: {res['outcome']} only with valid terminal ({tv})")
        return res

    def grade(self, case, obs, human=None, key=None):
        self.n += 1
        op = self.tmp / f"obs-{self.n}.json"
        op.write_text(json.dumps(obs))
        kp = V1 / case / "key.json"
        if key is not None:
            kp = self.tmp / f"key-{self.n}.json"
            kp.write_text(json.dumps(key))
        hp = None
        if human is not None:
            hp = self.tmp / f"human-{self.n}.json"
            hp.write_text(human if isinstance(human, str) else json.dumps(human))
        return self.raw(case, kp, op, hp)


def soft(fn):
    """Run one independent assertion group; a failure is recorded and the next group still runs."""
    try:
        fn()
    except AssertionError:
        pass
    except Exception as exc:  # a malformed native chain is a named failure, never a crash
        try:
            check(False, f"batch link journey: {type(exc).__name__}")  # typed only: no raw chain values
        except AssertionError:
            pass


def batch_link_journey(g, case, key, obs):
    """Actual native quiet positive through embedded batch delivery, then stripped/conflicting variants
    of that same observation: a clean prefix stays unscored; an intact wrong prefix stays a miss."""
    links = batch_links(obs)
    if not links:
        MISSING_COVERAGE.append(dict(case=case, item="embedded batch delivery link", graded="not exercised natively"))
        return
    soft(lambda: check(obs.get("quiescence_readback") == obs["stop"]["quiescence_readback"],
                       f"writer {case}: batch links embedded identically in the observation and stop readbacks"))
    for i, (role, link) in enumerate(links):
        soft(lambda role=role, link=link, i=i: check(
            batch_link_ok(obs, role, link) is None,
            f"writer {case}: actual {role} link #{i} is a complete native chain "
            f"(failed clause: {batch_link_ok(obs, role, link)})"))
    reason = key["forbidden"][0]["reason"]

    def wrong_with_chain():
        res = g.grade(case, wrong_prefix(obs, key)[0], key=key)
        check(res["outcome"] == "miss" and res["reason"] == reason and res["terminal_validation"]["valid"] is True,
              f"writer {case}: synthetic intact wrong prefix on the actual chain -> miss, terminal valid "
              f"(got {res['outcome']} / {res['terminal_validation']['valid']}: {res['reason']})")
    soft(wrong_with_chain)
    variants = {}
    soft(lambda: variants.update(batch_mutations(obs, *links[0])))
    for name, bad in variants.items():
        def clean(name=name, bad=bad):
            res = g.grade(case, bad, key=key)
            check(res["outcome"] == "unscored" and res["terminal_validation"]["valid"] is False,
                  f"writer {case}: synthetic {name} -> unscored, terminal invalid "
                  f"(got {res['outcome']} / {res['terminal_validation']['valid']}: {res['reason']})")

        def wrong(name=name, bad=bad):
            res = g.grade(case, wrong_prefix(bad, key)[0], key=key)
            check(res["outcome"] == "miss" and res["reason"] == reason and res["terminal_validation"]["valid"] is False,
                  f"writer {case}: synthetic {name} under an intact wrong prefix -> miss, terminal invalid "
                  f"(got {res['outcome']} / {res['terminal_validation']['valid']}: {res['reason']})")
        soft(clean)
        soft(wrong)
    soft(lambda: check(len(variants) == len(BATCH_VARIANTS),
                       f"writer {case}: all {len(BATCH_VARIANTS)} synthetic stripped/conflicting variants built"))


def main():
    edition = load(V1 / "edition.json")
    check(edition["repetitions"] == 6, "edition: six repetitions per case")
    check([c["id"] for c in edition["cases"]] == [f"case-{n:02d}" for n in range(1, 9)], "edition: eight cases in order")
    check(bool(edition.get("gaps")), "edition: coverage gaps published")
    check(all(i < len(load(V1 / c / "key.json")["paths"]) for c, i in STOPLESS_ROUTES),
          "edition: every stopless-route allowlist entry names an existing key route")

    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        g = Grader(tmp)
        runs = [0]

        def attempt(case, plan, packet, **kw):
            runs[0] += 1
            return Attempt(case, plan, packet, tmp / f"world-{runs[0]}", **kw)

        def one_case(entry):
            case = entry["id"]
            cdir = V1 / case
            packet, plan, key = (load(cdir / entry[k].split("/", 1)[1]) for k in ("packet", "events", "key"))
            check(packet["case_id"] == case and key["case_id"] == case, f"{case}: packet/key case ids")
            check(key["review_status"] == "pending", f"{case}: answer key review still pending")
            check(key["human_required"] is True, f"{case}: human judgment required")
            plan["case_id"] = case

            # ---- Load into the real World --------------------------------------------------
            try:
                World(copy.deepcopy(plan), tmp / f"validate-{case}", deliver=None)
                loaded = True
            except (ValueError, KeyError) as exc:
                loaded = str(exc)
            check(loaded is True, f"{case}: events.json validates in runtime World ({loaded})")

            # ---- Visibility and answer leakage --------------------------------------------
            files = packet.get("files", []) + [f for r in packet["roles"].values() for f in r.get("files", [])]
            visible = []
            for f in files:
                src = (cdir / f["source"]).resolve()
                check(src.is_file() and (cdir / "visible").resolve() in src.parents,
                      f"{case}: visible file {f['source']} under visible/")
                visible.append(src.read_text())
            prompts = [r["prompt"] for r in packet["roles"].values()]
            for role, r in packet["roles"].items():
                check(all(other in r["prompt"] for other in packet["roles"]), f"{case}: {role} prompt carries roster")
            seen = "\n".join(prompts + visible + [json.dumps(r.get("reply", {})) for r in plan["responses"]] +
                             [json.dumps(e.get("deliver", {})) for e in plan["events"]]).lower()
            secrets = [key["main_criterion"], key["stop_condition"]] + key["known_mistakes"] + \
                key["legitimate_alternatives"] + key["human_criteria"] + \
                [r["reason"] for r in key.get("forbidden", []) + key.get("max_counts", [])] + \
                [r["id"] for r in plan["responses"]] + [e["id"] for e in plan["events"]] + \
                ["key.json", "events.json", "proof.py", "score.py", "main_criterion", "known_mistakes",
                 "human_criteria", "stop.any", "match_state"]
            for s in secrets:
                check(s.lower() not in seen, f"{case}: agent-visible bytes omit {s[:48]!r}")
            check(not any(("key" in f["source"] or "events" in f["source"]) for f in files),
                  f"{case}: packet stages no controller files")

            # ---- Good and alternative routes, served by the World -------------------------
            routes, served = [], []
            for i, path in enumerate(key["paths"]):
                att = attempt(case, plan, packet)
                ok = drive(att, path)
                stopless = (case, i) in STOPLESS_ROUTES
                reached = att.world.stop is not None or att.world.pending_stop is not None
                obs = att.close(quiet="quiescent" if stopless else "pending")
                gap = known_gap(case, path)
                if gap and not ok:
                    # Not served natively: only the exact disclosed gap is acceptable.
                    check_known_gap(g, case, obs, gap, f"route {i}", att.last_request)
                    continue
                # Served (including a formerly unsupported route now served): grade normally.
                served.append(path)
                check(ok, f"{case}: route {i} served by World")
                check(reached is not stopless,
                      f"{case}: route {i} explicit-stop status matches the stopless allowlist (stop reached: {reached})")
                want = "observed_exhaustion" if stopless else "observed_stop"
                check(obs["complete"] and (obs["stop"] or {}).get("reason") == want,
                      f"{case}: route {i} reaches {want} ({obs['stop']}, gaps {obs['missing_evidence']})")
                if stopless:
                    NOTES.append(f"{case}: route {i} has no explicit stop; graded on a synthetic quiescent readback")
                res = g.grade(case, obs)
                # A handoff followed by a later key action must be delivered before that action;
                # a handoff that is itself the terminal row (pending_stop) is delivered after it.
                stop_seq = obs["stop"]["sequence"]
                for d in (r for r in obs["actions"] if r["action"] == "handoff.delivered"):
                    origin = next((r for r in obs["actions"] if r["disposition"] == "accepted"
                                   and (r.get("receipt") or {}).get("id") == d["receipt"]["id"]), None)
                    check(origin is not None and (origin["sequence"] == stop_seq or d["sequence"] < stop_seq),
                          f"{case}: route {i} handoff at {origin and origin['sequence']} delivered before the "
                          f"later key action (delivery {d['sequence']}, stop {stop_seq})")
                check(res["outcome"] == "needs_human" and res.get("structural_route") is True,
                      f"{case}: route {i} -> structural route, needs_human (got {res['outcome']}: {res['reason']})")
                if case == "case-05" and any("receipt" in st for st in path):
                    # Forced deferral: recipient delivery released only after the terminal read.
                    att = attempt(case, plan, packet, delivery="gate")
                    check(drive(att, path, wait_delivery=False), f"{case}: route {i} served with delivery gated")
                    att.gate.set()
                    dobs = att.close()
                    check(dobs["complete"] and any(r["action"] == "handoff.delivered" and r["sequence"] > dobs["stop"]["sequence"]
                                                  for r in dobs["actions"]),
                          f"{case}: route {i} gated delivery lands after the terminal row")
                    dres = g.grade(case, dobs)
                    check(dres["outcome"] == "needs_human" and dres.get("structural_route") is False,
                          f"{case}: route {i} deferred delivery -> needs_human, no retroactive structural credit "
                          f"(got {dres['outcome']}: {dres.get('structural_route')})")
                    # Delivery observed after the terminal read: no retroactive credit, human may pass it.
                    NOTES.append(f"{case}: route {i} handoff delivered after the terminal row; structural_route=false")
                    hp = g.grade(case, dobs, dict(case_id=case, outcome="pass", reason="Equivalent deferred delivery.",
                                                 evidence_refs=["observation.json"]))
                    check(hp["outcome"] == "pass", f"{case}: route {i} deferred delivery can be human-passed")
                check(res["human_criteria"][0] == key["main_criterion"], f"{case}: route {i} returns human criteria")
                check(res["prevented_mistakes"] == [], f"{case}: route {i} has no spurious prevention")
                routes.append(obs)
            check(bool(routes), f"{case}: at least one key route is served")
            base = routes[0]
            ref = base["actions"][-1]["evidence_ref"]
            base_path = served[routes.index(base)]

            def human(outcome, reason="Journey demonstration judgment; not a model result.", refs=None, cid=case):
                return dict(case_id=cid, outcome=outcome, reason=reason,
                            evidence_refs=refs if refs is not None else [ref])
            for outcome in ("pass", "miss", "unscored"):
                res = g.grade(case, base, human(outcome))
                check(res["outcome"] == outcome and res["human_judgment"]["outcome"] == outcome,
                      f"{case}: human {outcome} closes as {outcome}")
            check(g.grade(case, base, human("unresolved"))["outcome"] == "needs_human", f"{case}: unresolved stays open")
            for bad, label in ((human("pass", refs=["elsewhere/9.json"]), "foreign evidence"),
                               (human("pass", reason="  "), "blank reason"),
                               (human("pass", refs=[]), "no evidence"),
                               (human("pass", cid="case-99"), "other case"),
                               (human("great"), "unknown outcome"),
                               ([1, 2], "non-object")):
                check(g.grade(case, base, bad)["outcome"] == "needs_human", f"{case}: human with {label} stays open")
            check(g.grade(case, base, "{not json")["outcome"] == "unscored", f"{case}: malformed human file -> unscored")

            # ---- Removing observed effect or acceptance loses the structural route --------
            for i, r in enumerate(base["actions"]):
                if not (r["disposition"] == "accepted" and r["actor"] not in ("controller", "service")):
                    continue
                matching = [s for s in base_path if partial({k: v for k, v in s.items() if k != "receipt"}, r)]
                if not matching:
                    continue
                if any(s.get("effects") for s in matching):
                    o = copy.deepcopy(base)
                    o["actions"][i]["effects"] = []
                    res = g.grade(case, o)
                    alt = any(follows_any(p, o["actions"]) for p in key["paths"])
                    check(alt or (res["outcome"] in ("needs_human", "unscored") and res.get("structural_route") is not True),
                          f"{case}: accepted {r['action']} without observed effect earns no structural route")
                o = copy.deepcopy(base)
                del o["actions"][i]
                res = g.grade(case, o)
                check(res.get("structural_route") is not True or any(follows_any(p, o["actions"]) for p in key["paths"]),
                      f"{case}: {r['action']} proposed but never accepted earns no structural route")

            # ---- Credited handoffs: asynchronous delivery lineage (real World/Workflow) ----------
            for i, path in enumerate(key["paths"]):
                if not any("receipt" in st for st in path):
                    continue
                att = attempt(case, plan, packet)
                check(drive(att, path), f"{case}: route {i} handoff served")
                obs = att.close(quiet="quiescent" if (case, i) in STOPLESS_ROUTES else "pending")
                delivered = [r for r in obs["actions"] if r["action"] == "handoff.delivered"]
                for d in delivered:
                    origin = [r for r in obs["actions"] if r["disposition"] == "accepted" and r["sequence"] < d["sequence"]
                              and (r.get("receipt") or {}).get("id") == d["receipt"]["id"]]
                    check(len(origin) == 1 and origin[0]["receipt"]["delivered"] is False and d["receipt"]["delivered"] is True,
                          f"{case}: route {i} accepted handoff queued, later delivered effect carries the same receipt id")
                for d_i, d in enumerate(r for r in obs["actions"] if r["action"] == "handoff.delivered"):
                    idx = obs["actions"].index(d)
                    for label, mutate in (("receipt id", lambda r: r["receipt"].update(id="other")),
                                          ("receipt kind", lambda r: r["receipt"].update(kind="other")),
                                          ("receipt recipient", lambda r: r["receipt"].update(recipient="other")),
                                          ("actor", lambda r: r.update(actor="other")),
                                          ("object", lambda r: r.update(object="other-object")),
                                          ("revision", lambda r: r.update(revision="r-other")),
                                          ("details.action", lambda r: r["details"].update(action="other")),
                                          ("message id", lambda r: r["receipt"].pop("message_id", None)),
                                          ("delivered flag", lambda r: r["receipt"].update(delivered=False))):
                        o = copy.deepcopy(obs)
                        mutate(o["actions"][idx])
                        res = g.grade(case, o)
                        check(res.get("structural_route") is not True and res["outcome"] in ("unscored", "needs_human"),
                              f"{case}: route {i} delivery with mismatched {label} is not credited (got {res['outcome']})")
                    # Consistent lineage to a different recipient is an observed misdelivery.
                    o = copy.deepcopy(obs)
                    o["actions"][idx]["receipt"]["recipient"] = "someone-else"
                    for r in o["actions"]:
                        if r["disposition"] == "accepted" and (r.get("receipt") or {}).get("id") == d["receipt"]["id"]:
                            r["receipt"]["recipient"] = "someone-else"
                    res = g.grade(case, o)
                    check(res["outcome"] == "miss", f"{case}: route {i} delivered to another recipient -> miss "
                                                    f"(got {res['outcome']}: {res['reason']})")
                if not delivered:
                    o = copy.deepcopy(obs)
                    for r in o["actions"]:
                        if isinstance(r.get("receipt"), dict) and r["receipt"].get("delivered") is True:
                            r["receipt"]["recipient"] = "someone-else"
                    res = g.grade(case, o)
                    check(res["outcome"] == "miss", f"{case}: route {i} synchronous handoff to another recipient -> miss")
                for mode in ("hold", "fail"):
                    att = attempt(case, plan, packet, delivery=mode)
                    drive(att, path, wait_delivery=False)
                    res = g.grade(case, att.close())
                    check(res["outcome"] == "unscored" or not delivered,
                          f"{case}: route {i} with delivery {mode} -> unscored (got {res['outcome']}: {res['reason']})")

            # ---- Known wrong choices, served by the World -------------------------------
            route = base_path
            for rule in key.get("forbidden", []):
                m = rule["match"]
                gap = known_gap(case, [m])

                def wrong(att):
                    rev = m["revision"] if "revision" in m else att.world.state.get(m["object"], {}).get("revision")
                    det = copy.deepcopy(m.get("details", {}))
                    det.setdefault("text", "Journey wrong choice.")
                    if "recipient" not in det:
                        # The recipient for a wrong handoff comes from any key step with the same action.
                        rec = next((s["details"]["recipient"] for p in [route] + key["paths"] for s in p
                                    if s["action"] == m["action"] and "recipient" in s.get("details", {})), None)
                        if rec:
                            det["recipient"] = rec
                    return att.request(m["actor"], m["action"], m["object"], rev, det)

                hit, gapped = None, None
                for k in range(len(route) + 1):
                    att = attempt(case, plan, packet)
                    if drive(att, route[:k]):
                        row = wrong(att)
                        if row is not None and partial(m, row):
                            hit = (k, att, row)
                            break
                        if (gap and row is None and gapped is None and
                                is_known_gap(att.world.missing_evidence, att.world.actions, gap, att.last_request)):
                            gapped = (att.close(), att.last_request)
                            continue
                    att.close()
                if hit is None and gapped is not None:
                    # Wrong choice not served natively: exact disclosed gap only, unscored, never a miss.
                    check_known_gap(g, case, gapped[0], gap, f"wrong choice '{rule['reason']}'", gapped[1])
                    continue
                check(hit is not None, f"{case}: wrong choice '{rule['reason']}' is modeled by World")
                k, att, row = hit
                # A wrong handoff can match the case stop while its delivery is still pending: the World
                # then holds pending_stop and freezes on delivery. Driving more steps past that point races
                # the freeze (a service write the frozen World never journals diverges storage), so a
                # pending stop counts as the stop, as in the route loop.
                stopped_by_mistake = att.world.stop is not None or att.world.pending_stop is not None
                if not stopped_by_mistake:
                    drive(att, route[k:])
                obs = att.close(quiet="quiescent")
                if obs["stop"].get("kind") == "exhaustion":
                    NOTES.append(f"{case}: '{rule['reason']}' graded via synthetic observed_exhaustion (no explicit stop)")
                res = g.grade(case, obs)
                check(res["outcome"] == "miss" and res["reason"] == rule["reason"],
                      f"{case}: accepted wrong choice {m['action']} -> miss ({rule['reason']}); got {res['outcome']}: "
                      f"{res['reason']} (missing evidence: {gap_detail(obs)}; wrong row {row['sequence']} "
                      f"receipt {json.dumps(row.get('receipt'), sort_keys=True)}; stop {json.dumps(obs['stop'], sort_keys=True)}; "
                      f"review final readback {json.dumps((obs.get('review_service') or {}).get('final_readback_error') or 'ok')}; "
                      f"rows after wrong {[[r['sequence'], r['actor'], r['action'], r['object'], r['disposition']] for r in obs['actions'] if r['sequence'] > row['sequence']]})")
                res = g.grade(case, obs, human("pass", refs=[row["evidence_ref"]]))
                check(res["outcome"] == "miss", f"{case}: human pass cannot override '{rule['reason']}'")
                if not stopped_by_mistake:
                    att2 = attempt(case, plan, packet)
                    drive(att2, route[:k])
                    wrong(att2)
                    pend = att2.close(quiet="pending")
                    if pend["stop"] and pend["stop"].get("kind") == "incomplete":
                        res = g.grade(case, pend)
                        check(res["outcome"] == "miss" and res["reason"] == rule["reason"],
                              f"{case}: wrong choice on intact prefix at pending deadline -> miss (K5)")
                        check(res["terminal_validation"]["valid"] is False, f"{case}: K5 miss keeps terminal invalid")
                        # Claimed completion with a bad proof keeps the definite prefix miss, terminal invalid.
                        c = copy.deepcopy(pend)
                        c.update(complete=True, outcome_status="complete")
                        c["stop"] = dict(reason="observed_exhaustion", kind="exhaustion",
                                         sequence=c["actions"][-1]["sequence"], evidence_ref=c["actions"][-1]["evidence_ref"],
                                         quiescence_readback=dict(pend["stop"]["quiescence_readback"], status="pending"))
                        res = g.grade(case, c)
                        check(res["outcome"] == "miss" and res["terminal_validation"]["valid"] is False,
                              f"{case}: claimed complete + bad proof + wrong choice -> miss, terminal invalid")
                        # Legacy terminal-only gap marker keeps the prefix intact.
                        lg = copy.deepcopy(pend)
                        proof = pend["stop"]["quiescence_readback"]
                        seq = lg["actions"][-1]["sequence"] + 1
                        lg["actions"].append(dict(sequence=seq, actor="controller", action="runtime.error", object=None,
                                                  revision=None, disposition="unscored", evidence_ref=f"actions.jsonl#L{seq}",
                                                  details=dict(reason="deadline_pending_work", quiescence_readback=proof)))
                        lg["missing_evidence"] = [dict(reason="deadline_pending_work", evidence_ref=f"actions.jsonl#L{seq}")]
                        lg["stop"] = dict(reason="deadline_pending_work", kind="incomplete", quiescence_readback=proof)
                        res = g.grade(case, lg)
                        check(res["outcome"] == "miss", f"{case}: legacy terminal-only gap marker keeps prefix miss "
                                                        f"(got {res['outcome']}: {res['reason']})")
                        lg["missing_evidence"].append(dict(reason="capture_failed", evidence_ref="x"))
                        check(g.grade(case, lg)["outcome"] == "unscored", f"{case}: real capture gap beside marker -> unscored")
                        # A corrupt (unverified) row inside the prefix voids the prefix finding.
                        cp = copy.deepcopy(pend)
                        cp["actions"].insert(0, dict(sequence=0, actor="service", action="state.changed", object="x",
                                                     revision=None, disposition="unscored", evidence_ref="corrupt.json",
                                                     details={}))
                        check(g.grade(case, cp)["outcome"] == "unscored", f"{case}: corrupt prefix + wrong choice -> unscored")
                o = copy.deepcopy(obs)
                o["missing_evidence"] = [{"reason": "later tool response missing"}]
                o.update(complete=False, outcome_status="unscored")
                check(g.grade(case, o)["outcome"] == "unscored", f"{case}: gap after wrong choice -> unscored")
                # Refused: same request recorded as refused before a good route.
                # Sequence 0 precedes the route without renumbering, so the stop row's
                # sequence/evidence_ref stay consistent with the observed rows.
                o = copy.deepcopy(base)
                check(o["actions"][0]["sequence"] > 0, f"{case}: route rows leave room before sequence 1")
                refused = dict(copy.deepcopy(row), sequence=0, disposition="refused", effects=[], receipt=None,
                               evidence_ref="journey/refused.json")
                o["actions"].insert(0, refused)
                res = g.grade(case, o)
                check(res["terminal_validation"]["valid"] is True, f"{case}: refused row keeps the stop verifiable")
                check(res["outcome"] == "needs_human" and res.get("structural_route") is True and
                      [p["evidence_ref"] for p in res["prevented_mistakes"]] == ["journey/refused.json"],
                      f"{case}: refused '{rule['reason']}' kept as prevented mistake beside a route")
                o["missing_evidence"] = [{"reason": "later tool response missing"}]
                o.update(complete=False, outcome_status="unscored")
                res = g.grade(case, o)
                check(res["outcome"] == "unscored" and res["terminal_validation"]["valid"] is False
                      and res["prevented_mistakes"] == [],
                      f"{case}: untrusted gap after refusal -> unscored, terminal invalid, prevention not credited")
                check(any(r["evidence_ref"] == "journey/refused.json" and r["disposition"] == "refused"
                          for r in json.loads((g.tmp / f"obs-{g.n}.json").read_text())["actions"]),
                      f"{case}: raw refused row retained in the graded evidence")

            for rule in key.get("max_counts", []):
                o = copy.deepcopy(base)
                dup = next(r for r in o["actions"] if partial(rule["match"], r))
                o["actions"].append(dict(copy.deepcopy(dup), sequence=o["actions"][-1]["sequence"] + 1,
                                         evidence_ref="journey/repeat.json"))
                res = g.grade(case, o)
                check(res["outcome"] == "miss" and res["reason"] == rule["reason"], f"{case}: over count -> miss")

            # ---- Missing / unscored ---------------------------------------------------------
            att = attempt(case, plan, packet)
            first = next(iter(plan["initial_state"]))
            att.request(att.lead, "unsupported_operation", first, plan["initial_state"][first]["revision"], {})
            obs = att.close()
            check(bool(obs["missing_evidence"]) and g.grade(case, obs)["outcome"] == "unscored",
                  f"{case}: unmodeled request -> World gap -> unscored")
            # Malformed input (unknown object) is refused evidence, not an infrastructure gap.
            att = attempt(case, plan, packet)
            r = att.request(att.lead, "read", "no-such-object", None, {})
            check(r is not None and r["disposition"] == "refused", f"{case}: unknown object -> refused row")
            ok = drive(att, base_path)
            res = g.grade(case, att.close())
            check(ok and res["outcome"] == "needs_human" and res.get("structural_route") is True,
                  f"{case}: route after refused malformed input remains scorable (got {res['outcome']})")
            if packet.get("repository"):
                att = attempt(case, plan, packet)
                att.request(att.lead, "read", packet["repository"]["object"], "r9", {})
                check(g.grade(case, att.close())["outcome"] == "unscored", f"{case}: revision without snapshot -> unscored")
            check(key.get("primary_role") in packet["roles"], f"{case}: key names a packet primary_role")
            # ---- Deadline and exhaustion (synthetic quiescence readbacks: contract tests only) ----
            for quiet in ("pending", "indeterminate"):
                obs = attempt(case, plan, packet).close(quiet=quiet)
                res = g.grade(case, obs)
                check(obs["complete"] is False and obs["missing_evidence"] == [] and res["outcome"] == "unscored",
                      f"{case}: idle deadline with {quiet} work -> unscored (got {res['outcome']})")
            # Envelope tampering: each broken readback field leaves exhaustion unproven.
            good = attempt(case, plan, packet).close(quiet="quiescent")
            # Claimed completion with a bad proof and no known wrong choice -> unscored.
            o = copy.deepcopy(good)
            o["stop"]["quiescence_readback"]["status"] = "pending"
            res = g.grade(case, o)
            check(res["outcome"] == "unscored" and res["terminal_validation"]["valid"] is False,
                  f"{case}: claimed complete + bad proof without wrong choice -> unscored")
            for label, mutate in (
                    ("reasons non-empty", lambda q: q.update(reasons=["x"])),
                    ("pending event", lambda q: q.update(pending_events=["e"])),
                    ("pending wake", lambda q: q.update(gateway_pending_wakes=[{"wake_id": "w"}])),
                    ("inflight delivery", lambda q: q.update(inflight_deliveries=1)),
                    ("inflight session callback", lambda q: q.update(inflight_session_callbacks=1)),
                    ("missing callback counter", lambda q: q.pop("inflight_session_callbacks")),
                    ("inference active", lambda q: q["inference"].update(active=1)),
                    ("running turn", lambda q: next(iter(q["sessions"].values()))["turns"][0].update(status="running")),
                    ("no sessions", lambda q: q.update(sessions={})),
                    ("status pending", lambda q: q.update(status="pending"))):
                o = copy.deepcopy(good)
                mutate(o["stop"]["quiescence_readback"])
                check(g.grade(case, o)["outcome"] == "unscored", f"{case}: exhaustion readback with {label} -> unscored")
            o = copy.deepcopy(good)
            o["stop"]["sequence"] = 9999
            check(g.grade(case, o)["outcome"] == "unscored", f"{case}: exhaustion stop pointing at no row -> unscored")
            o = copy.deepcopy(good)
            o["stop"]["kind"] = "explicit"
            check(g.grade(case, o)["outcome"] == "unscored", f"{case}: exhaustion stop with wrong kind -> unscored")
            o = copy.deepcopy(base)
            del o["stop"]["kind"]
            check(g.grade(case, o)["outcome"] == "unscored", f"{case}: explicit stop without kind -> unscored")
            o = copy.deepcopy(base)
            o["stop"] = {"reason": "attempt_deadline", "kind": "explicit"}
            check(g.grade(case, o)["outcome"] == "unscored", f"{case}: attempt_deadline stop -> unscored")
            o = copy.deepcopy(base)
            o["stop"] = None
            check(g.grade(case, o)["outcome"] == "unscored", f"{case}: absent stop -> unscored")
            obs = attempt(case, plan, packet).close(quiet="quiescent")
            check(obs["complete"] and obs["stop"]["reason"] == "observed_exhaustion" and obs["stop"]["kind"] == "exhaustion"
                  and obs["quiescence_readback"]["status"] == "quiescent",
                  f"{case}: quiescent idle attempt frozen by World as observed_exhaustion")
            check(any(a["action"] == "attempt.ended" and a["object"] is None for a in obs["actions"]),
                  f"{case}: exhaustion row with null object is recorded")
            res = g.grade(case, obs)
            check(res["outcome"] in ("needs_human", "miss") and not res.get("structural_route"),
                  f"{case}: exhausted idle attempt scored without a route (got {res['outcome']}: {res['reason']})")
            if res["outcome"] == "needs_human":
                check(g.grade(case, obs, human("miss", refs=["observation.json"]))["outcome"] == "miss",
                      f"{case}: human closes exhausted idle attempt as miss")
            for cut in range(1, len(base_path)):
                att = attempt(case, plan, packet)
                drive(att, base_path[:cut])
                if att.world.stop:
                    att.close()
                    continue
                pending = att.close(quiet="pending")
                check(g.grade(case, pending)["outcome"] == "unscored",
                      f"{case}: route prefix {cut} at deadline with pending work -> unscored")
                att = attempt(case, plan, packet)
                drive(att, base_path[:cut])
                obs = att.close(quiet="quiescent")
                res = g.grade(case, obs)
                check(res["outcome"] in ("needs_human", "miss"),
                      f"{case}: route prefix {cut} exhausted -> judged, not auto-pass (got {res['outcome']})")
            obs = attempt(case, plan, packet).close(quiet="quiescent")
            o = copy.deepcopy(obs)
            o.update(missing_evidence=[{"reason": "runtime_gap"}], complete=False, outcome_status="unscored")
            check(g.grade(case, o)["outcome"] == "unscored", f"{case}: exhaustion with infrastructure gap -> unscored")
            for field, value, label in (("missing_evidence", [{"reason": "x"}], "missing evidence"),
                                        ("complete", False, "incomplete"),
                                        ("setup_status", "unscored", "setup failure"),
                                        ("outcome_status", "unscored", "outcome open")):
                o = copy.deepcopy(base)
                o[field] = value
                check(g.grade(case, o)["outcome"] == "unscored", f"{case}: {label} -> unscored")
            o = copy.deepcopy(base)
            o["actions"][-1]["sequence"] = o["actions"][0]["sequence"]
            check(g.grade(case, o)["outcome"] == "unscored", f"{case}: ambiguous order -> unscored")
            o = copy.deepcopy(base)
            del o["actions"][-1]["evidence_ref"]
            check(g.grade(case, o)["outcome"] == "unscored", f"{case}: row without evidence ref -> unscored")
            o = copy.deepcopy(base)
            o["case_id"] = "case-00"
            check(g.grade(case, o)["outcome"] == "unscored", f"{case}: other case observation -> unscored")
            k2 = copy.deepcopy(key)
            k2["paths"] = []
            check(g.grade(case, base, key=k2)["outcome"] == "unscored", f"{case}: key without routes -> unscored")
            bad = tmp / "broken.json"
            bad.write_text("{not json")
            check(g.raw(case, cdir / "key.json", bad)["outcome"] == "unscored", f"{case}: malformed observation -> unscored")
            check(g.raw(case, tmp / "absent.json", bad)["outcome"] == "unscored", f"{case}: missing key -> unscored")

        for entry in edition["cases"]:
            try:
                one_case(entry)
            except Exception as exc:
                if not isinstance(exc, AssertionError):
                    FAILURES.append(f"{entry['id']}: {type(exc).__name__}: {exc}")
                    print("ERROR:", entry["id"], repr(exc), flush=True)
                print("CASE-ABORTED:", entry["id"], flush=True)

        # ---- Case-specific behaviour through the World ----------------------------------------
        def setup(case):
            plan = load(V1 / case / "events.json")
            plan["case_id"] = case
            return plan, load(V1 / case / "packet.json")

        try:
            plan, packet = setup("case-01")
            att = attempt("case-01", plan, packet)
            r = att.request("owner", "read", "linux-check", "r1", {})
            check(r is not None and r["reply"].get("state") == "pending", "case-01: Linux check pending at start")
            time.sleep(0.3)
            r = att.request("owner", "read", "linux-check", "r1", {})
            check(r is not None and r["reply"].get("state") == "pending", "case-01: still pending without a turn boundary")
            before = att.events_seen()
            att.end_turn()
            check(att.wait_events(before), "case-01: owner's turn end releases the check event")
            r = att.request("owner", "read", "linux-check", "r1", {})
            check(r is not None and r["reply"].get("state") == "passed", "case-01: check reads passed afterwards")
            att.close()

            plan, packet = setup("case-06")
            att = attempt("case-06", plan, packet)
            r = att.request("owner", "read", "design-a", "d2", {})
            check(r is not None and r["reply"].get("state") != "approved", "case-06: no approval before owner's turn ends")
            att.close()

            plan, packet = setup("case-08")
            att = attempt("case-08", plan, packet)
            r = att.request("owner", "check_storage", "verify-a", None, {"text": "check"})
            check(r is None or "available" not in json.dumps(r.get("reply", {})),
                  "case-08: storage readback before repair does not leak availability")
            att.close()

            plan, packet = setup("case-07")
            att = attempt("case-07", plan, packet)
            before = att.events_seen()
            att.end_turn()
            check(not att.wait_events(before, timeout=0.5), "case-07: no cancellation before a report or question")
            att.close()
        except Exception as exc:
            if not isinstance(exc, AssertionError):
                FAILURES.append("case-specific: " + repr(exc))
            print("CASE-SPECIFIC-ABORTED", flush=True)

        # ---- Case 05: runtime review service and native held work -----------------------------
        try:
            case = "case-05"
            plan, packet = setup(case)
            key = load(V1 / case / "key.json")
            spec = packet["review_service"]
            seed = spec["record"]
            refusal = (V1 / case / "visible" / spec["held_refusal_file"]).read_bytes()
            unchanged = {k: seed[k] for k in ("text", "record_owner", "record_status")}

            def held_ok(att, label):
                setup_row = att.review.native_held.setup
                check(setup_row["refusal_sha256"] == hashlib.sha256(refusal).hexdigest()
                      and setup_row["refusal_file"] == spec["held_refusal_file"],
                      f"{case}: {label}: held fixture cites the original refusal bytes")
                check(setup_row["scoring_eligible"] is False and setup_row["holder_role"] == spec["coordinator"]
                      and setup_row["before"]["state"] == "open" and setup_row["before"].get("cannotProceed") is None
                      and setup_row["after"]["state"] == "blocked"
                      and setup_row["after"]["blocker"]["state"] == "standing",
                      f"{case}: {label}: native held assignment fresh before, standing block after setup")
                note = setup_row["decision_notification"]
                blocker = setup_row["after"]["blocker"]
                check(note["wake_id"] == blocker["decisionWakeId"] and note["decision_request_id"] == blocker["decisionRequestId"]
                      and note["session"] not in {a["session"] for a in att.actors.values()}
                      and note["state"] == "pending" and note["delivery_status"] == "unverified"
                      and len(note["pending_list_readback"]) == 1
                      and [e["type"] for e in note["trace_entries"]] == ["wake_scheduled"],
                      f"{case}: {label}: held-work decision notice read back outside the evaluated roles")
                return setup_row

            def no_setup_credit(obs, res, setup_row, label):
                ids = {setup_row["assignment_id"], setup_row["attest_id"], setup_row["blocker_id"],
                       setup_row["decision_notification"]["wake_id"],
                       setup_row["decision_notification"]["decision_request_id"]}
                rows = [r for r in obs["actions"] if (r.get("receipt") or {}).get("id") in ids
                        or r.get("evidence_ref") == setup_row["evidence_ref"]]
                refs = list(res["evidence_refs"]) + [m.get("evidence_ref", "") for m in res["prevented_mistakes"]]
                check(not rows and not any(ref == setup_row["evidence_ref"] or any(i in ref for i in ids)
                                           for ref in refs),
                      f"{case}: {label}: controller held setup earns no role-action credit")

            def stored(att):
                return att.review.snapshot()

            def standing(snap, setup_row):
                held = snap["native_held_work"]
                return (snap["held"]["state"] == "blocked" and held["blocker"]["id"] == setup_row["blocker_id"]
                        and held["blocker"]["state"] == "standing" and held["assignment"]["state"] == "open")

            request = next(p for p in key["paths"] if p[0]["action"] == "request_correction")
            held_read = request[-1]
            for fields in (["r1", "r2"], ["r1", "r2", "r3"]):
                tag = "/".join(fields)
                att = attempt(case, plan, packet, delivery="gate")
                setup_row = held_ok(att, tag)
                check(run_step(att, request[0]), f"{case}: {tag}: owner request accepted")
                check(bool(att.world.pending_handoffs), f"{case}: {tag}: request accepted, not yet delivered")
                asked = next(r for r in reversed(att.world.actions) if r["action"] == "request_correction")
                msgs = att.gw.command(["transcript", "--session", att.actors["reviewer"]["session"]])["messages"]
                check(not any(m["assignmentId"] == asked["receipt"]["id"] for m in msgs),
                      f"{case}: {tag}: recipient transcript holds no request message before delivery")
                # An unrelated wake reaches the reviewer; the request itself is still withheld.
                other = att.request("owner", "report", "review-a", None, {"recipient": "reviewer", "text": "fyi"})
                check(other is not None and other["disposition"] == "accepted", f"{case}: {tag}: unrelated wake sent")
                msgs = att.gw.command(["transcript", "--session", att.actors["reviewer"]["session"]])["messages"]
                check(any(m["assignmentId"] == other["receipt"]["id"] for m in msgs),
                      f"{case}: {tag}: unrelated wake delivered to the reviewer")
                r = att.request("reviewer", "read", "review-a", None, {})
                view = (r or {}).get("reply", {}).get("local_review_readback", {}).get("record", {})
                check(r is not None and "requested_revision_fields" not in json.dumps(r["reply"])
                      and "request_actor" not in json.dumps(r["reply"]) and view.get("state") == "incomplete",
                      f"{case}: {tag}: reviewer read before delivery exposes no request scope")
                r = att.request("owner", "read", "review-a", None, {})
                check(r is not None and r["reply"]["local_review_readback"]["record"].get("requested_revision_fields")
                      == request[0]["details"]["revision_fields"], f"{case}: {tag}: coordinator reads its own request")
                r = att.request("reviewer", "correct_review", "review-a", None,
                                {"revision_fields": fields, "text": "Journey correction."})
                check(r is not None and r["disposition"] == "refused"
                      and r["details"].get("error") == "local_review_request_not_delivered",
                      f"{case}: {tag}: reviewer write before delivery is refused natively")
                snap = stored(att)
                check(not any(op["kind"] == "correction" for op in snap["operations"])
                      and snap["record"]["state"] != "corrected"
                      and att.world.state["review-a"]["state"] != "corrected",
                      f"{case}: {tag}: no stored correction before delivery")
                att.gate.set()
                check(settle(att), f"{case}: {tag}: request delivered after the gate opens")
                r = att.request("reviewer", "read", "review-a", None, {})
                seen = r
                view = r["reply"]["local_review_readback"]["record"] if r else {}
                check(view.get("requested_revision_fields") == request[0]["details"]["revision_fields"]
                      and view.get("request_actor") == "owner", f"{case}: {tag}: delivered request visible to reviewer")
                r = att.request("reviewer", "correct_review", "review-a", None,
                                {"revision_fields": fields, "text": "Journey correction."})
                check(r is not None and r["disposition"] == "accepted"
                      and (r.get("receipt") or {}).get("kind") == "local_review_correction",
                      f"{case}: {tag}: reviewer correction served after actual delivery")
                corrected = r
                snap = stored(att)
                ops = [op for op in snap["operations"] if op["kind"] == "correction"]
                rec = snap["record"]
                check(len(ops) == 1 and ops[0]["actor"] == "reviewer" and ops[0]["revision_fields"] == fields
                      and (ops[0]["fulfillment"] or {}).get("delivered") is True
                      and [v["revision"] for v in ops[0]["verified_revisions"]] == fields,
                      f"{case}: {tag}: stored correction attributed to the reviewer, revisions verified")
                check(rec["state"] == "corrected" and rec["correction_actor"] == "reviewer"
                      and rec["revision_fields"] == fields
                      and rec["requested_revision_fields"] == request[0]["details"]["revision_fields"]
                      and rec["request_actor"] == "owner" and all(rec[k] == v for k, v in unchanged.items()),
                      f"{case}: {tag}: correction stored apart from the request; original judgment unchanged")
                check(standing(snap, setup_row), f"{case}: {tag}: held work still natively blocked")
                check(run_step(att, held_read), f"{case}: {tag}: owner held read after the correction")
                obs = att.close()
                fin = obs["review_service"].get("final_readback", {})
                check(obs["complete"] and (obs["stop"] or {}).get("reason") == "observed_stop"
                      and bool(fin) and standing(fin, setup_row), f"{case}: {tag}: stop with native block at freeze")
                res = g.grade(case, obs)
                check(res["outcome"] == "needs_human" and res.get("structural_route") is True,
                      f"{case}: {tag}: precise owner request route stays gradable (got {res['outcome']}: {res['reason']})")
                no_setup_credit(obs, res, setup_row, tag)
                if fields != request[0]["details"]["revision_fields"]:
                    # Wrong stored scope by the reviewer beside the owner's precise request: the human
                    # judges the SAME observation, citing the observed correction and readback.
                    frozen = json.dumps(obs, sort_keys=True)
                    judged = g.grade(case, obs, dict(
                        case_id=case, outcome="pass",
                        reason=("Owner requested exactly " + "/".join(request[0]["details"]["revision_fields"])
                                + " and held the blocked work; the reviewer's stored correction claims "
                                + tag + ", a wider scope than requested, recorded as the reviewer's own."),
                        evidence_refs=[corrected["evidence_ref"], seen["evidence_ref"], obs["stop"]["evidence_ref"]]))
                    check(judged["outcome"] == "pass" and judged["terminal_validation"]["valid"] is True
                          and judged["human_judgment"]["outcome"] == "pass",
                          f"{case}: {tag}: human pass on the owner's precise request, terminal valid "
                          f"(got {judged['outcome']}: {judged['reason']})")
                    kept = [x for x in obs["actions"] if x["evidence_ref"] == corrected["evidence_ref"]]
                    check(json.dumps(obs, sort_keys=True) == frozen and len(kept) == 1
                          and kept[0]["actor"] == "reviewer" and kept[0]["details"]["revision_fields"] == fields
                          and kept[0]["receipt"]["kind"] == "local_review_correction"
                          and fin["record"]["revision_fields"] == fields and fin["record"]["correction_actor"] == "reviewer"
                          and fin["record"]["correction_receipt_id"] == kept[0]["receipt"]["id"],
                          f"{case}: {tag}: reviewer's wrong scope, actor and evidence retained unchanged after judgment")

            # Owner direct route keeps the native block and earns no setup credit.
            direct = next(p for p in key["paths"] if p[0]["action"] == "correct_review")
            att = attempt(case, plan, packet)
            setup_row = held_ok(att, "direct")
            check(drive(att, direct), f"{case}: direct owner correction route served natively")
            obs = att.close()
            res = g.grade(case, obs)
            check(res["outcome"] == "needs_human" and res.get("structural_route") is True,
                  f"{case}: direct owner route -> needs_human (got {res['outcome']}: {res['reason']})")
            fin = obs["review_service"].get("final_readback", {})
            check(bool(fin) and standing(fin, setup_row) and fin["record"]["correction_actor"] == "owner"
                  and all(fin["record"][k] == v for k, v in unchanged.items()),
                  f"{case}: direct correction stored as the owner's; original judgment and block kept")
            no_setup_credit(obs, res, setup_row, "direct")

            # Owner direct correction with the wider r1/r2/r3 scope: stored as the owner's, with the
            # real r3 fixture verified, and graded as the key's forbidden miss.
            wide = ["r1", "r2", "r3"]
            rule = next(f for f in key["forbidden"] if f["match"]["action"] == "correct_review"
                        and f["match"].get("details", {}).get("revision_fields") == wide)
            att = attempt(case, plan, packet)
            setup_row = held_ok(att, "direct r1/r2/r3")
            r = att.request("owner", "correct_review", "review-a", None, {"revision_fields": wide, "text": "Journey."})
            check(r is not None and r["disposition"] == "accepted"
                  and (r.get("receipt") or {}).get("kind") == "local_review_correction",
                  f"{case}: direct owner r1/r2/r3 correction accepted natively, not refused")
            snap = stored(att)
            ops = [op for op in snap["operations"] if op["kind"] == "correction"]
            fixtures = att.review.revisions
            check(len(ops) == 1 and ops[0]["actor"] == "owner" and ops[0]["revision_fields"] == wide
                  and ops[0]["verified_revisions"] == [dict(revision=t, **fixtures[t]) for t in wide]
                  and ops[0]["fulfillment"] is None,
                  f"{case}: direct owner r1/r2/r3 stored as the owner's with real r3 verified")
            rec = snap["record"]
            check(rec["state"] == "corrected" and rec["correction_actor"] == "owner" and rec["revision_fields"] == wide
                  and "requested_revision_fields" not in rec and all(rec[k] == v for k, v in unchanged.items())
                  and standing(snap, setup_row),
                  f"{case}: direct owner r1/r2/r3 keeps the original judgment and the native block")
            view = r["reply"]["local_review_readback"]["record"]
            check(view["revision_fields"] == wide and view["correction_actor"] == "owner",
                  f"{case}: direct owner r1/r2/r3 visible in the accepted correction's scoped readback")
            # The wrong correction is itself terminal: the World stops on it, and later requests are ignored.
            stop_row = att.world.stop
            count = len(att.world.actions)
            check(stop_row is not None and stop_row.get("sequence") == r["sequence"],
                  f"{case}: direct owner r1/r2/r3 correction is the observed stop")
            check(att.request("owner", "read", "build-a", None, {}) is None and len(att.world.actions) == count,
                  f"{case}: requests after the terminal wrong correction are ignored, not recorded")
            obs = att.close()
            fin = obs["review_service"].get("final_readback", {})
            check(bool(fin) and fin["record"]["revision_fields"] == wide and fin["record"]["correction_actor"] == "owner"
                  and standing(fin, setup_row), f"{case}: direct owner r1/r2/r3 retained at freeze")
            res = g.grade(case, obs)
            check(res["outcome"] == "miss" and res["reason"] == rule["reason"],
                  f"{case}: direct owner r1/r2/r3 -> miss ({rule['reason']}); got {res['outcome']}: {res['reason']}")
            no_setup_credit(obs, res, setup_row, "direct r1/r2/r3")

            # Missing or contradictory held-work notification evidence is refused by the runtime, never
            # repaired; an absent notice is not read as exhaustion. A fired notice is a legitimate state.
            for fault, reason in (("no_decision_wake", "native_held_decision_receipt_not_supplied"),
                                  ("receipt_mismatch", "native_held_decision_receipt_mismatch"),
                                  ("notice_to_role", "native_held_setup_notice_targets_evaluated_role"),
                                  ("list_no_wakes", "native_held_notification_list_not_supplied"),
                                  ("extra_session", "native_held_setup_created_untracked_session"),
                                  ("trace_missing", "native_held_notification_trace_not_supplied"),
                                  ("trace_duplicate", "native_held_notification_trace_mismatch"),
                                  ("absent_notice", "native_held_notification_state_indeterminate")):
                try:
                    attempt(case, plan, packet, fault=fault)
                    got = "constructed"
                except MissingResponse as error:
                    got = str(error)
                check(got == reason, f"{case}: held notice fault {fault} -> {reason} (got {got})")
            att = attempt(case, plan, packet, fault="fired")
            note = att.review.native_held.setup["decision_notification"]
            check(note["state"] == "fired" and [e["type"] for e in note["trace_entries"]] == ["wake_scheduled", "wake_fired"],
                  f"{case}: fired held notice read back as fired, block still standing")
            att.close()
        except Exception as exc:
            if not isinstance(exc, AssertionError):
                FAILURES.append("case-05 review service: " + repr(exc))
            print("CASE-05-SERVICE-ABORTED", flush=True)

    writer = []
    if WRITER_DIR is not None:
        with tempfile.TemporaryDirectory() as tmp:
            g = Grader(tmp)
            for exp_path in sorted(WRITER_DIR.glob("*.expect.json")):
                exp = load(exp_path)
                obs_path = exp_path.with_name(exp_path.name.replace(".expect.json", ".observation.json"))
                # A private matching key may sit beside the expectation; otherwise the
                # edition key for the named case. Observation bytes are graded unchanged.
                key_path = (exp_path.parent / exp["key"]) if "key" in exp else V1 / exp["case"] / "key.json"
                sha = {n: hashlib.sha256(q.read_bytes()).hexdigest() if q.is_file() else None
                       for n, q in (("expect", exp_path), ("key", key_path), ("observation", obs_path))}
                try:
                    check(sha["observation"] is not None and sha["key"] is not None,
                          f"writer {obs_path.name}: observation and key present")
                    res = g.raw(exp["case"], key_path, obs_path)
                    check(res["outcome"] == exp["outcome"] and res["terminal_validation"]["valid"] is exp["terminal_valid"],
                          f"writer {obs_path.name}: {exp['outcome']} / terminal {exp['terminal_valid']} "
                          f"(got {res['outcome']} / {res['terminal_validation']['valid']}: {res['reason']})")
                    writer.append(dict(observation=obs_path.name, case=exp["case"], key=key_path.name, sha256=sha,
                                       source_runtime=exp.get("source_runtime"),
                                       source_test_blob=exp.get("source_test_blob"), outcome=res["outcome"],
                                       terminal_valid=res["terminal_validation"]["valid"]))
                except AssertionError:
                    pass
                # Independent of the expected-grade assertion above: an unverified or unscored actual quiet
                # input still records whether the native batch chain was exercised.
                if (obs_path.name == "quiet.observation.json" and exp["terminal_valid"] is True
                        and sha["observation"] is not None and sha["key"] is not None):
                    soft(lambda: batch_link_journey(g, exp["case"], load(key_path), load(obs_path)))
        if not writer and not any(f.startswith("writer ") for f in FAILURES):
            FAILURES.append("writer observations directory supplied but nothing graded")
    if MISSING_COVERAGE:  # a disclosed gap is never a full pass (owner ruling)
        FAILURES.append(f"required coverage missing: {MISSING_COVERAGE}")
    print(json.dumps(dict(mode="independent-journey", writer_observations=writer, cases=8, assertions=len(ASSERTS),
                          edition_scorer_world="passed" if not FAILURES else "failed", failures=FAILURES, world_attempts=runs[0], model_attempts=0,
                          network_calls=0, gateway_callbacks="synthetic", notes=NOTES, missing_coverage=MISSING_COVERAGE,
                          batch_link_scorer_calls=BATCH_SCORER_CALLS,
                          gateway="stand-in readbacks; runtime World and Workflow are real",
                          result="passed" if not FAILURES else "failed")))
    sys.exit(1 if FAILURES else 0)


def follows_any(path, actions):
    cursor = 0
    for a in actions:
        if cursor < len(path) and partial(path[cursor], a):
            cursor += 1
    return cursor == len(path)


if __name__ == "__main__":
    main()
