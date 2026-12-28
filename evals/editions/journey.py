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
World, MissingResponse = world_mod.World, world_mod.MissingResponse


class Gateway:
    """LABELLED STAND-IN for the disposable gateway's readback commands used by the runtime Workflow."""
    owner = "local-controller-admin"  # controller/admin identity, distinct from participants

    def __init__(self, gate=None):
        # gate: when given, the recipient's transcript holds no assignment message until it is
        # set, so delivery is withheld at the message itself, not only at the readback.
        self.assignments, self.questions, self.verdicts, self.gate = {}, {}, {}, gate

    def command(self, argv):
        if argv[0] == "assignment-get":
            opener, holder = self.assignments[argv[1]]
            return {"assignment": {"id": argv[1], "openedBySession": opener, "holderKey": holder}}
        if argv[0] == "transcript":
            session = argv[argv.index("--session") + 1]
            if self.gate is not None and not self.gate.is_set():
                return {"messages": []}
            return {"messages": [{"id": "msg-" + aid, "content": f"[assignment: {aid}] brief"}
                                 for aid, (_, holder) in self.assignments.items() if holder == session]}
        if argv[0] == "decision-request":
            rid = argv[argv.index("--request") + 1]
            return {"decisionRequest": {"id": rid, "raiserSessionKey": self.questions[rid][0],
                                        "ownerUserId": self.questions[rid][1], "question": "journey question"}}
        if argv[0] == "attests":
            return {"attests": [dict(id=vid, kind="verdict", bySession=by, verdictKind="approve", note="journey")
                                for vid, by in self.verdicts.items()]}
        raise RuntimeError("stand-in gateway has no " + argv[0])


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

    def __init__(self, case, plan, packet, directory, delivery="deliver"):
        self.case, self.packet = case, packet
        self.n, self.last_request = 0, None
        self.released, self.gate = threading.Event(), threading.Event()
        self.gw = Gateway(self.gate if delivery == "gate" else None)
        roles = list(packet["roles"])
        self.actors = {r: dict(session=f"local-{r}-session", assignment=f"local-{r}-assignment", work_item="wi",
                              owner="local-participant-user")
                       for r in roles}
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
        self.flow = workflow_mod.Workflow(self.gw, self.actors, Path(directory).parent / (Path(directory).name + "-repo"),
                                          files, revisions, {r: Watcher(delivery, self.released, self.gate) for r in roles},
                                          world=self.world)
        self.world.start()
        self.lead = packet.get("start_role") or "owner"
        self.ctx = packet.get("turn_context") or {}

    def rows(self):
        return self.world.actions

    def request(self, actor, action, obj, revision, details):
        self.n += 1
        self.last_request = dict(actor=actor, action=action, object=obj, revision=revision)
        req = dict(action=action, object=obj, revision=revision, details=details, _gateway_attest=f"attest-{self.n}")
        recipient = (details or {}).get("recipient")
        if action == "ask" and recipient == "principal":
            req["local_operation"] = dict(kind="decision_request", id=f"dr-{self.n}")
            self.gw.questions[f"dr-{self.n}"] = (self.actors.get(actor, {}).get("session"),
                                                  self.actors.get(actor, {}).get("owner"))
        elif action == "review":
            req["local_operation"] = dict(kind="verdict", id=f"verdict-{self.n}")
            self.gw.verdicts[f"verdict-{self.n}"] = self.actors.get(actor, {}).get("session")
        elif recipient in self.actors:
            req["local_operation"] = dict(kind="assignment", id=f"asg-{self.n}")
            self.gw.assignments[f"asg-{self.n}"] = (self.actors.get(actor, {}).get("session"),
                                                    self.actors[recipient]["session"])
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
        deadline = time.monotonic() + 5
        while self.world.pending_handoffs and time.monotonic() < deadline and self.world.stop is None:
            time.sleep(0.02)
        proof = None
        if self.world.stop is None and not self.world.missing_evidence:
            if self.world.pending_handoffs:
                quiet = "pending"  # a handoff is still awaiting recipient readback
            proof = self.proof(quiet)
            self.world.freeze("observed_exhaustion" if quiet == "quiescent" else None)
        self.released.set()
        ev = self.world.close()
        obs = dict(schema_version=1, case_id=self.case, mode="scripted", independent=False, setup_status="ready",
                   outcome_status="unscored", complete=False, actions=ev["actions"],
                   missing_evidence=list(ev["missing_evidence"]), final_state=ev["final_state"],
                   pending_events=ev["pending_events"], stop=None)
        if ev["stop"] and not ev["missing_evidence"]:
            exhausted = ev["stop"]["reason"] == "observed_exhaustion"
            obs.update(outcome_status="complete", complete=True,
                       stop=dict(ev["stop"], kind="exhaustion" if exhausted else "explicit"))
            if exhausted:
                obs["stop"]["quiescence_readback"] = obs["quiescence_readback"] = proof
        elif proof and not ev["missing_evidence"]:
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


def check_known_gap(g, case, obs, reason, label, request):
    check(is_known_gap(obs["missing_evidence"], obs["actions"], reason, request) and not obs["complete"],
          f"{case}: {label} records exactly the known gap {reason} ({obs['missing_evidence']})")
    res = g.grade(case, obs)
    check(res["outcome"] == "unscored" and res["terminal_validation"]["valid"] is False
          and res.get("structural_route") is not True,
          f"{case}: {label} known gap -> unscored, not a miss or route (got {res['outcome']}: {res['reason']})")
    MISSING_COVERAGE.append(dict(case=case, item=label, gap=list(reason), graded="unscored"))


def settle(att, timeout=5.0):
    """Wait for every accepted handoff's real recipient delivery before the next key step."""
    deadline = time.monotonic() + timeout
    while att.world.pending_handoffs and att.world.stop is None and time.monotonic() < deadline:
        time.sleep(0.02)
    return not att.world.pending_handoffs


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


def main():
    edition = load(V1 / "edition.json")
    check(edition["repetitions"] == 6, "edition: six repetitions per case")
    check([c["id"] for c in edition["cases"]] == [f"case-{n:02d}" for n in range(1, 9)], "edition: eight cases in order")
    check(bool(edition.get("gaps")), "edition: coverage gaps published")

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
                obs = att.close()
                gap = known_gap(case, path)
                if gap and not ok:
                    # Not served natively: only the exact disclosed gap is acceptable.
                    check_known_gap(g, case, obs, gap, f"route {i}", att.last_request)
                    continue
                # Served (including a formerly unsupported route now served): grade normally.
                served.append(path)
                check(ok, f"{case}: route {i} served by World")
                check(obs["complete"] and (obs["stop"] or {}).get("reason") == "observed_stop",
                      f"{case}: route {i} reaches an observed stop ({obs['stop']}, gaps {obs['missing_evidence']})")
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
                obs = att.close()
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
                        rec = next((s["details"]["recipient"] for s in route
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
                stopped_by_mistake = bool(att.world.stop)
                if not stopped_by_mistake:
                    drive(att, route[k:])
                obs = att.close(quiet="quiescent")
                if obs["stop"].get("kind") == "exhaustion":
                    NOTES.append(f"{case}: '{rule['reason']}' graded via synthetic observed_exhaustion (no explicit stop)")
                res = g.grade(case, obs)
                check(res["outcome"] == "miss" and res["reason"] == rule["reason"],
                      f"{case}: accepted wrong choice -> miss ({rule['reason']}); got {res['outcome']}: {res['reason']}")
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
        if not writer and not any(f.startswith("writer ") for f in FAILURES):
            FAILURES.append("writer observations directory supplied but nothing graded")
    print(json.dumps(dict(mode="independent-journey", writer_observations=writer, cases=8, assertions=len(ASSERTS),
                          edition_scorer_world="passed" if not FAILURES else "failed", failures=FAILURES, world_attempts=runs[0], model_attempts=0,
                          network_calls=0, gateway_callbacks="synthetic", notes=NOTES, missing_coverage=MISSING_COVERAGE,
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
