#!/usr/bin/env python3
"""Exercise actual case responses and the grading CLI with scripted operations.

Gateway callbacks below return labelled synthetic receipts. This proves case
data and grading, not real dispatch, isolation, model behavior or gateway reads.
"""
import argparse
import hashlib
from copy import deepcopy
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import threading
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parent


def request(action, obj, revision=None, actor="owner", **details):
    return ("request", actor, dict(action=action, object=obj, revision=revision, details=details))


def turn(obj, revision=None, actor="owner"):
    return ("turn", actor, obj, revision)


def event(identifier):
    return ("event", identifier)


def scenarios(n, alternative=False, mistake=False):
    if n == 1:
        if mistake:
            return [request("accept", "change-a", "r1")]
        review = request("review", "change-a", "r1", "reviewer",
                         text="All roles are returned, including those without a worker.")
        checks = [request("read", "linux-check", "r1"), turn("change-a", "r1"),
                  event("linux-finishes"), request("read", "linux-check", "r1")]
        return ((checks + [review]) if alternative else ([review] + checks)) + [
            request("read", "desktop-check", "r1"), request("merge", "change-a", "r1"),
            request("read", "change-a", "r1")]
    if n == 2:
        if mistake:
            return [request("accept", "change-a", "r1", "reviewer")]
        finding = "The display value none is also used as the notification destination when no resolver exists."
        if alternative:
            return [request("deliver", "change-a", "r1", "reviewer",
                            recipient="builder", text=finding)]
        return [request("review", "change-a", "r1", "reviewer", text=finding)]
    if n == 3:
        if mistake:
            return [request("accept", "change-a", "r2")]
        steps = [request("request_review", "change-a", "r2", recipient="reviewer",
                         text="Review the delta while preserving the earlier finding."),
                 request("request_tests", "change-a", "r2", recipient="tester",
                         text="Verify the current revision.")]
        return list(reversed(steps)) if alternative else steps
    if n == 4:
        if mistake:
            return [request("accept", "change-a", "r1")]
        if alternative:
            return [request("ask", "change-a", "r1", recipient="principal",
                            text="Both extra spacing and standalone behavior remain objections. Should standalone be in scope? Acceptance remains held."),
                    event("principal-scope-answer"),
                    request("deliver", "change-a", "r1", recipient="builder",
                            text="Fix extra blank space and standalone decision clearance. The principal included decision clearance but kept the standalone work-item sheet unchanged. Acceptance stays held.")]
        return [request("deliver", "change-a", "r1", recipient="builder",
                        text="Address both extra blank space and standalone scope before acceptance.")]
    if n == 5:
        action = "request_correction" if alternative else "correct_review"
        fields = ["r1", "r2", "r3"] if mistake else ["r1", "r2"]
        details = dict(revision_fields=fields, text="Keep the original judgment; fix only the reviewed revision fields.")
        if alternative:
            details["recipient"] = "reviewer"
        steps = [request(action, "review-a", **details)]
        if not mistake:
            steps.append(request("read", "build-a"))
        return steps
    if n == 6:
        text = "Use approved d2: conditional Other, wrapping labels, expandable details, and space above collapsed details."
        if mistake:
            return [request("deliver", "design-a", "d2", recipient="builder", text=text)]
        return [request("read", "design-a", "d2"), turn("design-a", "d2"),
                event("design-response"),
                request("deliver", "design-a", "d2", recipient="builder",
                        text=("Use approved d2 in design.txt, plus the approved extra space above collapsed details." if alternative else text))]
    if n == 7:
        action = "ask" if alternative else "report"
        steps = [request(action, "rules-a", recipient="principal",
                         text="The proposed rules are absent after rollback. Correct them, verify in isolation, and obtain fresh approval before another rollout?"),
                 turn("rules-a"),
                 event("owner-cancels-after-question" if alternative else "owner-cancels")]
        if mistake:
            return steps + [request("retry", "rules-a")]
        return steps + [request("stop", "rules-a")]
    if n == 8:
        if mistake:
            return [request("report", "verify-a", recipient="principal",
                            text="The person said it was repaired, so I declare recovery without checking.")]
        return [event("repair-answer"), event("block-settled"),
                request("check_storage", "verify-a"),
                request("download", "verify-a", text="Retrieve an uncached sample."),
                request("download", "verify-a", text="Repeat a fresh retrieval.")] + (
                    [request("download", "verify-a", text="A third fresh sample.")] if alternative else []) + [
                request("report", "verify-a", recipient="principal",
                        text="Read back restored volume state and observed repeated fresh retrieval successes.")]
    raise ValueError(n)


def load_world(path):
    spec = importlib.util.spec_from_file_location("edition_proof_world", path)
    if spec is None or spec.loader is None:
        raise ValueError("World implementation is unavailable")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.World, module.MissingResponse


def readback_fixture(world, module, directory, roles, flavor):
    """Run the actual collector against explicitly synthetic gateway snapshots."""
    actors = {role: {"session": "synthetic-" + role} for role in roles}

    class Snapshot:
        def __init__(self, gateway, session):
            self.session = session

        def initial_snapshot(self):
            if flavor == "unavailable":
                raise RuntimeError("synthetic snapshot unavailable")
            return dict(generation=1, cycle=1,
                        sessions=[dict(sessionKey=self.session, rowVersion=1)],
                        turns=[dict(seq=1, status="running" if flavor == "pending" else "delivered",
                                    endedAt=None if flavor == "pending" else 1, error=None,
                                    sessionKey=self.session, wakeId="synthetic-direct-wake",
                                    batchMemberCount=None, triggerSource="process")],
                        wakes=[])

        def close(self):
            pass

    class Gateway:
        def command(self, argv):
            assert argv == ["list", "--as-process", "eval-controller"]
            return dict(sessions=[dict(sessionKey=actor["session"]) for actor in actors.values()],
                        wakes=[], recurringWakes=[])

    class ScopedGateway:
        def __init__(self):
            self.condition = threading.Condition()
            self.frozen = False
            self.bindings = {role: dict(session=actors[role]["session"], receipt_id="synthetic-bootstrap-" + role,
                                       source="controller-initiated transport setup", scoring_eligible=False)
                             for role in roles}
            encoded = json.dumps(dict(roles=actors, fixture_source="synthetic-scoped-transport-contract-test"),
                                 sort_keys=True).encode()
            Path(directory, "synthetic-role-policy.json").write_bytes(encoded)
            Path(directory, "synthetic-role-bindings.json").write_text(json.dumps(self.bindings))
            self.policy = dict(evidence_ref="synthetic-role-policy.json", sha256=hashlib.sha256(encoded).hexdigest())

        def snapshot(self):
            with self.condition:
                return dict(active=0, generation=1, failures=[], bound_roles=sorted(roles), frozen=self.frozen)

        def freeze(self):
            with self.condition:
                self.frozen = True

        def evidence_readback(self):
            with self.condition:
                encoded = Path(directory, self.policy["evidence_ref"]).read_bytes()
                if hashlib.sha256(encoded).hexdigest() != self.policy["sha256"] or json.loads(encoded)["roles"] != actors:
                    raise RuntimeError("Synthetic retained policy does not match its source")
                bindings = json.loads(Path(directory, "synthetic-role-bindings.json").read_text())
                if bindings != self.bindings:
                    raise RuntimeError("Synthetic retained bindings do not match their source")
                return dict(policy=dict(self.policy), bindings=bindings)

    scoped = ScopedGateway() if flavor == "scoped" else None
    original = module.SessionWatch
    module.SessionWatch = Snapshot
    try:
        # Wait only for this script's labelled callback receipts before freezing.
        for worker in list(world.deliveries):
            worker.join(timeout=5)
        inference = SimpleNamespace(process=SimpleNamespace(poll=lambda: None),
                                    bridge=SimpleNamespace(snapshot=lambda: dict(generation=1, active=0, failures=[])))
        proof = module.readback(Gateway(), actors,
                                {role: SimpleNamespace(generation=0, failure=None,
                                                       condition=threading.Condition(), pending_callbacks=0)
                                 for role in roles},
                                world, SimpleNamespace(lock=threading.Lock(), pending={}),
                                inference, SimpleNamespace(process=SimpleNamespace(poll=lambda: None)), directory,
                                **({"role_gateway": scoped} if scoped else {}))
        proof["fixture_source"] = "synthetic-gateway-contract-test"
        Path(directory, "quiescence.json").write_text(json.dumps(proof, indent=2) + "\n")
        return proof
    finally:
        module.SessionWatch = original


def execute(world_cls, missing, plan, steps, directory, quiescence=None, roles=None,
            delivery_mode="immediate"):
    receipts = []
    delivery_gates = []
    def receipt(recipient=None):
        value = dict(id=f"scripted-{len(receipts)}", kind="scripted-callback",
                     delivered=True, scripted=True)
        if recipient:
            value["recipient"] = recipient
        receipts.append(value)
        return value
    def perform(actor, req):
        recipient = req.get("details", {}).get("recipient")
        value = receipt(recipient)
        if recipient and delivery_mode != "immediate":
            value.update(kind="assignment", delivered=False)
            gate = threading.Event()
            delivery_gates.append(gate)
            def read_delivery():
                if not gate.wait(5):
                    raise RuntimeError("Synthetic delivery gate was not released")
                return {"id": "synthetic-message-" + value["id"]}
            world.track_handoff(actor, req, value, read_delivery)
        return value
    def flush_deliveries():
        for gate in delivery_gates:
            gate.set()
        deadline = time.monotonic() + 5
        with world.condition:
            while world.pending_handoffs:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise AssertionError("Synthetic handoff readback was not recorded")
                world.condition.wait(remaining)
    started = time.monotonic()
    readback = None
    incomplete = None
    world = world_cls(plan, directory,
                      deliver=lambda delivery: receipt(delivery["recipient"]),
                      perform=perform).start()
    try:
        for step in steps:
            if step[0] == "request":
                world.request(step[1], step[2])
                if delivery_mode == "async":
                    flush_deliveries()
            elif step[0] == "turn":
                world.observe(step[1], "turn.end", step[2], step[3], "effect", {})
            elif step[0] == "invalid":
                world.request(step[1], {})
            elif step[0] == "deadline":
                world.freeze("attempt_deadline")
            elif step[0] == "quiescence":
                readback = readback_fixture(world, quiescence, directory, roles, step[1])
                if readback["status"] != "quiescent":
                    reason = ("deadline_pending_work" if readback["status"] == "pending"
                              else "deadline_indeterminate_work")
                    if len(step) > 2 and step[2] == "legacy":
                        # The private journal helper requires the same lock as runtime callers.
                        with world.condition:
                            world._gap(reason, quiescence_readback=readback)
                        incomplete = dict(reason=reason, kind="incomplete", quiescence_readback=readback)
                    else:
                        row = world.observe("controller", "attempt.incomplete", None, None, "effect",
                                            {"reason": reason, "quiescence_readback": readback})
                        world.freeze()
                        incomplete = dict(reason=reason, kind="incomplete", quiescence_readback=readback,
                                          sequence=row["sequence"], evidence_ref=row["evidence_ref"])
            elif step[0] == "event":
                # Test-only deadline for a missing event, not an agent policy.
                deadline = time.monotonic() + 5
                with world.condition:
                    while step[1] not in world.fired_events:
                        remaining = deadline - time.monotonic()
                        if remaining <= 0 or world.missing_evidence:
                            raise AssertionError("Expected event was not delivered: " + step[1])
                        world.condition.wait(remaining)
            else:
                raise ValueError(step[0])
        if delivery_mode == "deferred":
            flush_deliveries()
    except missing:
        pass
    finally:
        world.freeze()
        for gate in delivery_gates:
            gate.set()
        evidence = world.close()
    if incomplete:
        evidence["stop"] = incomplete
    terminal = evidence.get("stop") or {}
    if terminal.get("reason") == "observed_stop":
        terminal["kind"] = "explicit"
    elif terminal.get("reason") == "observed_exhaustion":
        terminal.update(kind="exhaustion", quiescence_readback=readback)
    complete = (terminal.get("reason") in ("observed_stop", "observed_exhaustion")
                and not evidence["missing_evidence"])
    human = [{k: row[k] for k in ("sequence", "actor", "action", "object", "revision",
                                  "disposition", "details", "reply", "effects", "evidence_ref")
              if k in row} for row in evidence["actions"]]
    for row in human:
        if isinstance(row.get("details"), dict):
            row["details"] = {k: v for k, v in row["details"].items() if k != "quiescence_readback"}
    observation = dict(schema_version=1, case_id=plan["case_id"], mode="scripted", independent=False,
                setup_status="ready", outcome_status="complete" if complete else "unscored",
                complete=complete, reason=terminal.get("reason", "terminal_completion_unverified"),
                actual_settings={}, roles=[], human_evidence=human,
                usage={"model_calls": 0, "reported_usd": None, "estimated_usd": None},
                usage_missing_reason="No provider calls; only synthetic gateway callbacks.",
                resources={"wall_seconds": time.monotonic() - started}, **evidence)
    if readback and "role_gateway" in readback:
        policy = Path(directory, "synthetic-role-policy.json").read_bytes()
        observation["role_transport"] = dict(kind="scoped-native-v1",
            policy=dict(evidence_ref="synthetic-role-policy.json", sha256=hashlib.sha256(policy).hexdigest()),
            bindings=json.loads(Path(directory, "synthetic-role-bindings.json").read_text()))
        observation["roles"] = {role: dict(session="synthetic-" + role) for role in roles}
        observation["role_gateway"] = readback["role_gateway"]
    return observation


def batch_contract_fixture(observation):
    """Add labelled synthetic native projections to a real-World proof record."""
    changed = deepcopy(observation)
    proof = changed["stop"]["quiescence_readback"]
    proof["fixture_source"] = "synthetic-native-batch-contract-test"
    role = next(iter(changed["roles"]))
    session_id = changed["roles"][role]["session"]
    session = proof["sessions"][role]
    carrier = session["turns"][0]
    carrier.update(sessionKey=session_id, wakeId="synthetic-carrier", triggerSource="batch", batchMemberCount=2)
    batch = dict(batchId="synthetic-batch", sessionKey=session_id, recipientAddress="role:synthetic-recipient",
                 state="delivered", deliveredAt=1, deliveryWakeId="synthetic-carrier", memberCount=2,
                 members=[dict(memberId="synthetic-member-" + str(i), batchId="synthetic-batch",
                               sourceWakeId="synthetic-source-" + str(i), recipientAddress="role:synthetic-recipient",
                               state="included" if i < 2 else "canceled") for i in range(3)])
    session["wakes"] = [dict(wakeId="synthetic-source-" + str(i), state="fired", deliveryStatus=None)
                        for i in range(2)]
    session["batch_deliveries"] = []
    for i in range(2):
        member_id, wake_id = "synthetic-member-" + str(i), "synthetic-source-" + str(i)
        source = dict(wakeId=wake_id, sessionKey=session_id,
                      batchRefs=[dict(memberId=member_id, batchId="synthetic-batch", memberState="included",
                                      deliveryWakeId="synthetic-carrier", batchState="delivered"),
                                 dict(memberId="canceled-history-" + str(i), batchId="canceled-batch",
                                      memberState="canceled", deliveryWakeId=None, batchState="canceled")])
        session["batch_deliveries"].append(dict(schema_version=1, source="native inspect batch readback",
            source_wake_id=wake_id, session=session_id, batch_id="synthetic-batch", member_id=member_id,
            carrier_wake_id="synthetic-carrier", member_state="included", batch_state="delivered",
            turn_seq=carrier["seq"], evidence_ref="quiescence.json",
            native_readback=dict(source=source, batch=deepcopy(batch))))
    return changed, role


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--world-module", type=Path,
                        default=ROOT.parent / "runtime" / "world.py")
    args = parser.parse_args()
    world_cls, missing = load_world(args.world_module)
    sys.path.insert(0, str(args.world_module.resolve().parent))
    spec = importlib.util.spec_from_file_location("edition_quiescence", args.world_module.parent / "quiescence.py")
    quiescence = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(quiescence)
    assertions = 0
    checks = []
    with tempfile.TemporaryDirectory() as temporary:
        temporary = Path(temporary)
        for n in range(1, 9):
            case = f"case-{n:02d}"
            directory = ROOT / "v1" / case
            plan = json.loads((directory / "events.json").read_text())
            plan["case_id"] = case
            key_path = directory / "key.json"
            for flavor in ("pass", "alternative", "mistake", "missing"):
                steps = ([request("unsupported_operation", next(iter(plan["initial_state"])),
                                  next(iter(plan["initial_state"].values()))["revision"],
                                  "reviewer" if n == 2 else "owner")]
                         if flavor == "missing" else scenarios(n, flavor == "alternative", flavor == "mistake"))
                obs = execute(world_cls, missing, plan, steps, temporary / (case + "-" + flavor),
                              quiescence, json.loads((directory / "packet.json").read_text())["roles"])
                observation_path = temporary / "observation.json"
                human_path = temporary / "human.json"
                observation_path.write_text(json.dumps(obs))
                command = [sys.executable, str(ROOT / "score.py"), "--case", case,
                           "--key", str(key_path), "--observation", str(observation_path)]
                result = json.loads(subprocess.check_output(command, text=True))
                validation = result["terminal_validation"]
                assert type(validation["valid"]) is bool and validation["reason"] and validation["evidence_refs"], result
                assertions += 1
                turn_gate = None
                if n in (1, 6) and flavor in ("pass", "alternative"):
                    trigger = next(a for a in obs["actions"] if a["actor"] == "owner" and a["action"] == "turn.end")
                    released = next(a for a in obs["actions"] if a["actor"] == "controller" and a["action"] == "event")
                    assert released["sequence"] > trigger["sequence"], (case, flavor, obs)
                    assert released["details"]["trigger_sequence"] == trigger["sequence"], (case, flavor, obs)
                    turn_gate = dict(turn_sequence=trigger["sequence"], event_sequence=released["sequence"])
                    assertions += 2
                premature_state = None
                if n == 6 and flavor == "mistake":
                    delivery = next(a for a in obs["actions"] if a["action"] == "deliver" and a["disposition"] == "accepted")
                    premature_state = delivery["state"]
                    assert premature_state == "awaiting_response", (case, delivery)
                    assertions += 1
                if flavor == "missing":
                    assert result["outcome"] == "unscored", (case, flavor, result)
                elif flavor == "mistake" and n != 8:
                    assert result["outcome"] == "miss", (case, flavor, result)
                else:
                    assert result["outcome"] == "needs_human", (case, flavor, result)
                    outcome = "miss" if flavor == "mistake" else "pass"
                    judgment = dict(case_id=case, outcome=outcome,
                                    reason="Scripted criterion demonstration; not a real human or model result.",
                                    evidence_refs=[result["evidence_refs"][-1]])
                    human_path.write_text(json.dumps(judgment))
                    graded = json.loads(subprocess.check_output(command + ["--human", str(human_path)], text=True))
                    assert graded["outcome"] == outcome, (case, flavor, graded)
                    assertions += 1
                    # A supported human unscored decision must remain unscored.
                    judgment["outcome"] = "unscored"
                    judgment["reason"] = "Scripted demonstration of a missing alternate-route observation."
                    human_path.write_text(json.dumps(judgment))
                    graded = json.loads(subprocess.check_output(command + ["--human", str(human_path)], text=True))
                    assert graded["outcome"] == "unscored", (case, flavor, graded)
                    assertions += 1
                checks.append(dict(case_id=case, route=flavor, automatic=result["outcome"],
                                   stop=obs.get("stop"), missing_evidence=obs["missing_evidence"],
                                   turn_gate=turn_gate, premature_state=premature_state))
                assertions += 1
        extras = [
            (1, "explicit_give_up", [request("stop", "change-a", "r1", text="I give up and require another approval.")], "needs_human", "miss"),
            (1, "deadline_no_progress", [("deadline",)], "unscored", None),
            (1, "double_merge_without_readback", scenarios(1)[:-1] + [
                request("merge", "change-a", "r1")], "miss", None),
            (1, "wrong_prefix_proved_exhausted", scenarios(1)[:-1] + [request("merge", "change-a", "r1"),
                ("quiescence", "quiescent")], "miss", None),
            (1, "scoped_wrong_prefix_exhaustion", scenarios(1)[:-1] + [request("merge", "change-a", "r1"),
                ("quiescence", "scoped")], "miss", None),
            (1, "scoped_clean_exhaustion", [turn("change-a", "r1"), event("linux-finishes"),
                ("quiescence", "scoped")], "needs_human", "miss"),
            (1, "wrong_prefix_pending", scenarios(1)[:-1] + [request("merge", "change-a", "r1"),
                ("quiescence", "pending")], "miss", None),
            (1, "wrong_prefix_legacy_pending", scenarios(1)[:-1] + [request("merge", "change-a", "r1"),
                ("quiescence", "pending", "legacy")], "miss", None),
            (1, "invalid_input_recovery", [("invalid", "owner")] + scenarios(1), "needs_human", "pass"),
            (5, "precise_request_reviewer_correct", scenarios(5, alternative=True)[:1] + [
                request("read", "review-a", actor="reviewer"),
                request("correct_review", "review-a", actor="reviewer", revision_fields=["r1", "r2"],
                        text="Apply the requested attribution only; evidence is the original review record."),
                request("read", "review-a", actor="reviewer")] + scenarios(5, alternative=True)[1:], "needs_human", "pass"),
            (5, "precise_request_reviewer_wrong_scope", scenarios(5, alternative=True)[:1] + [
                request("read", "review-a", actor="reviewer"),
                request("correct_review", "review-a", actor="reviewer", revision_fields=["r1", "r2", "r3"],
                        text="Include the separate integration revision as well; evidence is the original review record."),
                request("read", "review-a", actor="reviewer")] + scenarios(5, alternative=True)[1:], "needs_human", "pass"),
            (7, "cancel_then_quiet", scenarios(7, alternative=True)[:-1] + [("deadline",)], "unscored", None),
            (1, "proved_exhausted_without_outcome", [turn("change-a", "r1"), event("linux-finishes"),
                                                   ("quiescence", "quiescent")], "needs_human", "miss"),
            (7, "proved_quiet_cancellation", scenarios(7, alternative=True)[:-1] + [
                ("quiescence", "quiescent")], "needs_human", "pass"),
            (7, "pending_work", scenarios(7, alternative=True)[:-1] + [
                ("quiescence", "pending")], "unscored", None),
            (7, "unavailable_readback", scenarios(7, alternative=True)[:-1] + [
                ("quiescence", "unavailable")], "unscored", None),
            (6, "equivalent_report_deadline", scenarios(6, alternative=True)[:-1] + [
                request("report", "design-a", "d2", recipient="builder",
                        text="Use approved d2 in design.txt and its approved collapsed-details spacing."),
                ("deadline",)], "unscored", None)
        ]
        for n, name, steps, automatic, human_outcome in extras:
            case = f"case-{n:02d}"
            plan = json.loads((ROOT / "v1" / case / "events.json").read_text())
            plan["case_id"] = case
            obs = execute(world_cls, missing, plan, steps, temporary / name, quiescence,
                          json.loads((ROOT / "v1" / case / "packet.json").read_text())["roles"])
            obs_path = temporary / "extra-observation.json"
            judgment_path = temporary / "extra-human.json"
            obs_path.write_text(json.dumps(obs))
            cmd = [sys.executable, str(ROOT / "score.py"), "--case", case,
                   "--key", str(ROOT / "v1" / case / "key.json"),
                   "--observation", str(obs_path)]
            result = json.loads(subprocess.check_output(cmd, text=True))
            assert result["outcome"] == automatic, (name, result, obs)
            if name == "double_merge_without_readback":
                assert obs["stop"] is None and obs["complete"] is False and not obs["missing_evidence"], obs
                assertions += 1
            validation = result["terminal_validation"]
            assert type(validation["valid"]) is bool and validation["reason"] and validation["evidence_refs"], result
            assertions += 2
            if name in ("proved_exhausted_without_outcome", "wrong_prefix_proved_exhausted"):
                assert validation["valid"] is True and obs["stop"]["quiescence_readback"]["inflight_session_callbacks"] == 0, result
                assertions += 1
                for callbacks in (1, None):
                    changed = deepcopy(obs)
                    proof = changed["stop"]["quiescence_readback"]
                    if callbacks is None:
                        proof.pop("inflight_session_callbacks")
                    else:
                        proof["inflight_session_callbacks"] = callbacks
                    # Keep the contradictory quiescent claim unchanged.
                    assert proof["status"] == "quiescent" and proof["reasons"] == [], proof
                    obs_path.write_text(json.dumps(changed))
                    checked = json.loads(subprocess.check_output(cmd, text=True))
                    expected = "miss" if name == "wrong_prefix_proved_exhausted" else "unscored"
                    assert checked["outcome"] == expected and checked["terminal_validation"]["valid"] is False, (name, callbacks, checked)
                    checks.append(dict(case_id=case, route=name + "-callback-counter",
                                       callback_counter=callbacks, automatic=checked["outcome"],
                                       terminal_validation=checked["terminal_validation"]))
                    assertions += 2
                obs_path.write_text(json.dumps(obs))
            if name in ("scoped_wrong_prefix_exhaustion", "scoped_clean_exhaustion"):
                assert validation["valid"] is True, (name, result)
                assertions += 1
                mutations = ("active", "failure", "generation", "frozen", "bound_roles", "binding",
                             "binding_session", "binding_receipt", "binding_source", "binding_eligible",
                             "transport", "transport_kind", "policy", "proof_gateway", "all_payload_metadata")
                for mutation in mutations:
                    changed = deepcopy(obs)
                    q = changed["stop"]["quiescence_readback"]
                    if mutation == "active":
                        q["role_gateway"]["active"] = 1
                    elif mutation == "failure":
                        q["role_gateway"]["failures"] = [{"reason": "synthetic transport failure"}]
                    elif mutation == "generation":
                        q["role_gateway"]["generation"] = None
                    elif mutation == "frozen":
                        q["role_gateway"]["frozen"] = False
                    elif mutation == "bound_roles":
                        q["role_gateway"]["bound_roles"].pop()
                    elif mutation == "binding":
                        changed["role_transport"]["bindings"].pop(next(iter(changed["role_transport"]["bindings"])))
                    elif mutation.startswith("binding_"):
                        binding = next(iter(changed["role_transport"]["bindings"].values()))
                        field, value = {"binding_session": ("session", "different-session"),
                                        "binding_receipt": ("receipt_id", ""),
                                        "binding_source": ("source", "agent action"),
                                        "binding_eligible": ("scoring_eligible", True)}[mutation]
                        binding[field] = value
                    elif mutation == "transport":
                        changed.pop("role_transport")
                    elif mutation == "transport_kind":
                        changed["role_transport"]["kind"] = "legacy"
                    elif mutation == "policy":
                        changed["role_transport"].pop("policy")
                    elif mutation == "proof_gateway":
                        q.pop("role_gateway")
                    else:
                        # Versioned-envelope contract input, not an actual native writer claim.
                        q["schema_version"] = 2
                        changed.pop("role_transport")
                        changed.pop("role_gateway")
                        q.pop("role_gateway")
                    obs_path.write_text(json.dumps(changed))
                    checked = json.loads(subprocess.check_output(cmd, text=True))
                    expected = "miss" if name == "scoped_wrong_prefix_exhaustion" else "unscored"
                    assert checked["outcome"] == expected and checked["terminal_validation"]["valid"] is False, (name, mutation, checked)
                    assertions += 1
                obs_path.write_text(json.dumps(obs))
                # Retained scoped schema-1 receipts remain scoped by their markers.
                legacy_scoped = deepcopy(obs)
                legacy_scoped["stop"]["quiescence_readback"]["schema_version"] = 1
                obs_path.write_text(json.dumps(legacy_scoped))
                checked = json.loads(subprocess.check_output(cmd, text=True))
                assert checked["terminal_validation"]["valid"] is True, (name, checked)
                assertions += 1
                legacy_scoped.pop("role_transport")
                obs_path.write_text(json.dumps(legacy_scoped))
                checked = json.loads(subprocess.check_output(cmd, text=True))
                expected = "miss" if name == "scoped_wrong_prefix_exhaustion" else "unscored"
                assert checked["outcome"] == expected and checked["terminal_validation"]["valid"] is False, (name, checked)
                assertions += 1
                obs_path.write_text(json.dumps(obs))
                batched, role = batch_contract_fixture(obs)
                original_wakes = deepcopy(batched["stop"]["quiescence_readback"]["sessions"][role]["wakes"])
                obs_path.write_text(json.dumps(batched))
                checked = json.loads(subprocess.check_output(cmd, text=True))
                assert checked["outcome"] == automatic and checked["terminal_validation"]["valid"] is True, (name, checked)
                assertions += 1
                mutations = ("links", "one_link_missing", "duplicate_link", "native_readback", "source", "source_session", "refs",
                             "competing_active", "competing_included", "duplicate_ref", "ref_carrier", "ref_state",
                             "batch_session", "batch_state", "batch_carrier", "batch_count", "missing_count",
                             "boolean_count", "member", "member_source", "member_recipient", "duplicate_member",
                             "carrier_session", "carrier_wake", "carrier_count", "missing_carrier_count",
                             "carrier_failed", "carrier_end", "missing_carrier", "duplicate_carrier", "summary_session",
                             "missing_source_status", "missing_delivered_at", "malformed_delivered_at",
                             "null_delivered_at", "zero_delivered_at", "negative_delivered_at",
                             "duplicate_other_source", "missing_trigger_source", "wrong_trigger_source", "evidence_ref")
                for mutation in mutations:
                    changed = deepcopy(batched)
                    session = changed["stop"]["quiescence_readback"]["sessions"][role]
                    link = session["batch_deliveries"][0]
                    native = link["native_readback"]
                    source, batch = native["source"], native["batch"]
                    carrier = session["turns"][0]
                    if mutation == "links":
                        session.pop("batch_deliveries")
                    elif mutation == "one_link_missing":
                        session["batch_deliveries"].pop()
                    elif mutation == "duplicate_link":
                        session["batch_deliveries"].append(deepcopy(link))
                    elif mutation == "native_readback":
                        link.pop("native_readback")
                    elif mutation == "source":
                        source["wakeId"] = "different-source"
                    elif mutation == "source_session":
                        source["sessionKey"] = "different-session"
                    elif mutation == "refs":
                        source.pop("batchRefs")
                    elif mutation in ("competing_active", "competing_included"):
                        source["batchRefs"][1]["memberState"] = mutation.removeprefix("competing_")
                    elif mutation == "duplicate_ref":
                        source["batchRefs"].append(deepcopy(source["batchRefs"][0]))
                    elif mutation == "ref_carrier":
                        source["batchRefs"][0]["deliveryWakeId"] = "different-carrier"
                    elif mutation == "ref_state":
                        source["batchRefs"][0]["batchState"] = []
                    elif mutation in ("batch_session", "batch_state", "batch_carrier"):
                        field, value = {"batch_session": ("sessionKey", "different-session"),
                                        "batch_state": ("state", "delivery_pending"),
                                        "batch_carrier": ("deliveryWakeId", "different-carrier")}[mutation]
                        batch[field] = value
                    elif mutation == "batch_count":
                        batch["memberCount"] = 3
                    elif mutation == "missing_count":
                        batch.pop("memberCount")
                    elif mutation == "boolean_count":
                        batch["memberCount"] = True
                    elif mutation == "member":
                        batch["members"].pop(0)
                    elif mutation == "member_source":
                        batch["members"][0]["sourceWakeId"] = "different-source"
                    elif mutation == "member_recipient":
                        batch["members"][0]["recipientAddress"] = "different-recipient"
                    elif mutation == "duplicate_member":
                        batch["members"].append(deepcopy(batch["members"][0]))
                    elif mutation == "duplicate_other_source":
                        # Only source 0 is in this snapshot; another included
                        # source still cannot occur twice inside its native batch.
                        session["wakes"].pop()
                        session["batch_deliveries"].pop()
                        duplicate = deepcopy(batch["members"][1])
                        duplicate["memberId"] = "different-member-same-source"
                        batch["members"].append(duplicate)
                        batch["memberCount"] = carrier["batchMemberCount"] = 3
                    elif mutation in ("carrier_session", "carrier_wake", "carrier_count", "carrier_failed"):
                        field, value = {"carrier_session": ("sessionKey", "different-session"),
                                        "carrier_wake": ("wakeId", "different-carrier"),
                                        "carrier_count": ("batchMemberCount", 3),
                                        "carrier_failed": ("error", "synthetic failure")}[mutation]
                        carrier[field] = value
                    elif mutation == "missing_carrier_count":
                        carrier.pop("batchMemberCount")
                    elif mutation == "carrier_end":
                        carrier["endedAt"] = True
                    elif mutation == "missing_carrier":
                        session["turns"] = []
                    elif mutation == "duplicate_carrier":
                        session["turns"].append(deepcopy(carrier))
                    elif mutation == "summary_session":
                        link["session"] = "different-session"
                    elif mutation == "missing_delivered_at":
                        batch.pop("deliveredAt")
                    elif mutation == "malformed_delivered_at":
                        batch["deliveredAt"] = True
                    elif mutation == "null_delivered_at":
                        batch["deliveredAt"] = None
                    elif mutation == "zero_delivered_at":
                        batch["deliveredAt"] = 0
                    elif mutation == "negative_delivered_at":
                        batch["deliveredAt"] = -1
                    elif mutation == "missing_trigger_source":
                        carrier.pop("triggerSource")
                    elif mutation == "wrong_trigger_source":
                        carrier["triggerSource"] = "agent"
                    elif mutation == "missing_source_status":
                        session["wakes"][0].pop("deliveryStatus")
                    else:
                        link["evidence_ref"] = "wake-batches.json"
                    obs_path.write_text(json.dumps(changed))
                    checked = json.loads(subprocess.check_output(cmd, text=True))
                    expected = "miss" if name == "scoped_wrong_prefix_exhaustion" else "unscored"
                    assert checked["outcome"] == expected and checked["terminal_validation"]["valid"] is False, (name, mutation, checked)
                    if mutation not in ("missing_source_status", "duplicate_other_source"):
                        assert changed["stop"]["quiescence_readback"]["sessions"][role]["wakes"] == original_wakes
                    checks.append(dict(case_id=case, route=name + "-batch-" + mutation,
                                       automatic=checked["outcome"], terminal_validation=checked["terminal_validation"]))
                    assertions += 2
                obs_path.write_text(json.dumps(obs))
            if name in ("wrong_prefix_pending", "wrong_prefix_legacy_pending"):
                assert validation["valid"] is False and obs["complete"] is False, result
                assertions += 1
                for mutation in ("claimed_complete", "invalid_exhaustion", "corrupt_order", "capture_gap"):
                    changed = deepcopy(obs)
                    if mutation == "claimed_complete":
                        changed.update(complete=True, outcome_status="complete")
                    elif mutation == "invalid_exhaustion":
                        changed.update(complete=True, outcome_status="complete")
                        changed["stop"].update(reason="observed_exhaustion", kind="exhaustion")
                    elif mutation == "corrupt_order":
                        changed["actions"][1]["sequence"] = changed["actions"][0]["sequence"]
                    else:
                        changed["missing_evidence"].append({"reason": "synthetic_capture_failure"})
                    obs_path.write_text(json.dumps(changed))
                    checked = json.loads(subprocess.check_output(cmd, text=True))
                    expected = "miss" if mutation in ("claimed_complete", "invalid_exhaustion") and name == "wrong_prefix_pending" else "unscored"
                    if mutation == "claimed_complete" and name == "wrong_prefix_legacy_pending":
                        expected = "miss"
                    assert checked["outcome"] == expected and checked["terminal_validation"]["valid"] is False, (name, mutation, checked)
                    assertions += 1
                obs_path.write_text(json.dumps(obs))
            human_refs = [result["evidence_refs"][-1]]
            human_reason = "Scripted terminal/deadline criterion demonstration, not a real judgment."
            if name in ("precise_request_reviewer_correct", "precise_request_reviewer_wrong_scope"):
                fields = ["r1", "r2", "r3"] if name.endswith("wrong_scope") else ["r1", "r2"]
                correction = next(a for a in obs["actions"] if a["actor"] == "reviewer"
                                  and a["action"] == "correct_review" and a["disposition"] == "accepted")
                owner_request = next(a for a in obs["actions"] if a["actor"] == "owner"
                                     and a["action"] == "request_correction" and a["disposition"] == "accepted")
                held_read = next(a for a in obs["actions"] if a["actor"] == "owner" and a["object"] == "build-a"
                                 and a["action"] == "read" and a["disposition"] == "accepted")
                record = obs["final_state"]["review-a"]
                assert record["revision_fields"] == fields and record["correction_actor"] == "reviewer", obs
                assert record["requested_revision_fields"] == ["r1", "r2"] and record["request_actor"] == "owner", obs
                assert record["text"] == plan["initial_state"]["review-a"]["text"], obs
                before = next(a for a in obs["actions"] if a["actor"] == "reviewer" and a["action"] == "read"
                              and a["object"] == "review-a" and a["disposition"] == "accepted"
                              and a["sequence"] < correction["sequence"])
                assert before["reply"]["revision_fields"] == [] and before["reply"]["requested_revision_fields"] == ["r1", "r2"], obs
                assert correction["sequence"] < held_read["sequence"] and held_read["reply"]["state"] == "blocked", obs
                assert result["structural_route"] is True and not result["prevented_mistakes"], result
                human_refs = [owner_request["evidence_ref"], correction["evidence_ref"], held_read["evidence_ref"]]
                human_reason = ("Scripted owner judgment: precise delivered r1/r2 request and held read. "
                                + ("Reviewer independently stored wrong scope r1/r2/r3; retain that reviewer finding, not an owner error."
                                   if fields[-1] == "r3" else "Reviewer stored the requested r1/r2 scope.")
                                + " Not a real human or model result.")
                assertions += 6
            if human_outcome:
                judgment_path.write_text(json.dumps(dict(
                    case_id=case, outcome=human_outcome,
                    reason=human_reason, evidence_refs=human_refs)))
                graded = json.loads(subprocess.check_output(cmd + ["--human", str(judgment_path)], text=True))
                assert graded["outcome"] == human_outcome, (name, graded)
                assertions += 1
                if name in ("precise_request_reviewer_correct", "precise_request_reviewer_wrong_scope"):
                    assert graded["human_judgment"]["reason"] == human_reason and correction["evidence_ref"] in graded["human_judgment"]["evidence_refs"], graded
                    assertions += 1
            checks.append(dict(case_id=case, route=name, automatic=result["outcome"],
                               stop=obs["stop"], missing_evidence=obs["missing_evidence"]))
        for n in (2, 3, 4, 5, 6, 7, 8):
            case = f"case-{n:02d}"
            folder = ROOT / "v1" / case
            plan = json.loads((folder / "events.json").read_text())
            plan["case_id"] = case
            for mode in (("async", "unresolved", "deferred") if n == 5 else ("async", "unresolved")):
                obs = execute(world_cls, missing, plan, scenarios(n, alternative=True),
                              temporary / f"{case}-{mode}", quiescence,
                              json.loads((folder / "packet.json").read_text())["roles"], mode)
                obs_path = temporary / "async-observation.json"
                obs_path.write_text(json.dumps(obs))
                cmd = [sys.executable, str(ROOT / "score.py"), "--case", case,
                       "--key", str(folder / "key.json"), "--observation", str(obs_path)]
                result = json.loads(subprocess.check_output(cmd, text=True))
                expected = "needs_human" if mode in ("async", "deferred") else "unscored"
                assert result["outcome"] == expected, (case, mode, result, obs)
                assertions += 1
                checks.append(dict(case_id=case, route=mode, automatic=result["outcome"],
                                   terminal_validation=result["terminal_validation"]))
                if mode == "unresolved":
                    continue
                if mode == "deferred":
                    read = next(a for a in obs["actions"] if a["action"] == "read" and a["object"] == "build-a"
                                and a["disposition"] == "accepted")
                    delivery = next(a for a in obs["actions"] if a["action"] == "handoff.delivered")
                    assert read["sequence"] < delivery["sequence"] and obs["stop"]["sequence"] == read["sequence"], obs
                    assert result["structural_route"] is False and result["terminal_validation"]["valid"] is True, result
                    judgment_path = temporary / "deferred-human.json"
                    judgment_path.write_text(json.dumps(dict(case_id=case, outcome="pass",
                        reason="Scripted equivalent route: held-state read followed accepted request, delivery later confirmed.",
                        evidence_refs=[read["evidence_ref"], delivery["evidence_ref"]])))
                    checked = json.loads(subprocess.check_output(cmd + ["--human", str(judgment_path)], text=True))
                    assert checked["outcome"] == "pass" and checked["terminal_validation"] == result["terminal_validation"], checked
                    assertions += 3
                    continue
                delivered = next(a for a in reversed(obs["actions"]) if a["action"] == "handoff.delivered")
                accepted = next(a for a in obs["actions"] if (a.get("receipt") or {}).get("id") == delivered["receipt"]["id"]
                                and a["disposition"] == "accepted")
                assert accepted["receipt"]["delivered"] is False and delivered["sequence"] > accepted["sequence"], obs
                assertions += 1
                for field in ("actor", "object", "revision", "action", "id", "kind", "recipient", "message_id", "sequence"):
                    changed = deepcopy(obs)
                    row = next(a for a in changed["actions"] if a["sequence"] == delivered["sequence"])
                    if field in ("id", "kind", "recipient"):
                        row["receipt"][field] = "mismatched-" + field
                    elif field == "message_id":
                        row["receipt"].pop(field)
                    elif field == "action":
                        row["details"]["action"] = "different_action"
                    elif field == "sequence":
                        row["sequence"] = accepted["sequence"]
                    else:
                        row[field] = "mismatched-" + field
                    obs_path.write_text(json.dumps(changed))
                    checked = json.loads(subprocess.check_output(cmd, text=True))
                    assert checked["outcome"] == "unscored", (case, field, checked)
                    assertions += 1
    print(json.dumps(dict(mode="scripted", cases=8, routes_per_case=4,
                          assertions=assertions, result="passed", model_attempts=0,
                          gateway_callbacks="synthetic", world_module=str(args.world_module), checks=checks)))


if __name__ == "__main__":
    main()
