#!/usr/bin/env python3
"""Exercise actual case responses and the grading CLI with scripted operations.

Gateway callbacks below return labelled synthetic receipts. This proves case
data and grading, not real dispatch, isolation, model behavior or gateway reads.
"""
import argparse
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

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


def execute(world_cls, missing, plan, steps, directory):
    receipts = []
    def receipt(recipient=None):
        value = dict(id=f"scripted-{len(receipts)}", kind="scripted-callback",
                     delivered=True, scripted=True)
        if recipient:
            value["recipient"] = recipient
        receipts.append(value)
        return value
    world = world_cls(plan, directory,
                      deliver=lambda delivery: receipt(delivery["recipient"]),
                      perform=lambda actor, req: receipt(req.get("details", {}).get("recipient"))).start()
    try:
        for step in steps:
            if step[0] == "request":
                world.request(step[1], step[2])
            elif step[0] == "turn":
                world.observe(step[1], "turn.end", step[2], step[3], "effect", {})
            elif step[0] == "invalid":
                world.request(step[1], {})
            elif step[0] == "deadline":
                world.freeze("attempt_deadline")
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
    except missing:
        pass
    finally:
        evidence = world.close()
    terminal = evidence.get("stop") or {}
    complete = terminal.get("reason") == "observed_stop" and not evidence["missing_evidence"]
    return dict(schema_version=1, case_id=plan["case_id"], setup_status="ready",
                outcome_status="complete" if complete else "unscored",
                complete=complete, reason="observed_stop" if complete else "terminal_completion_unverified",
                **evidence)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--world-module", type=Path,
                        default=ROOT.parent / "runtime" / "world.py")
    args = parser.parse_args()
    world_cls, missing = load_world(args.world_module)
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
                obs = execute(world_cls, missing, plan, steps, temporary / (case + "-" + flavor))
                observation_path = temporary / "observation.json"
                human_path = temporary / "human.json"
                observation_path.write_text(json.dumps(obs))
                command = [sys.executable, str(ROOT / "score.py"), "--case", case,
                           "--key", str(key_path), "--observation", str(observation_path)]
                result = json.loads(subprocess.check_output(command, text=True))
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
            (1, "invalid_input_recovery", [("invalid", "owner")] + scenarios(1), "needs_human", "pass"),
            (7, "cancel_then_quiet", scenarios(7, alternative=True)[:-1] + [("deadline",)], "unscored", None),
            (6, "equivalent_report_deadline", scenarios(6, alternative=True)[:-1] + [
                request("report", "design-a", "d2", recipient="builder",
                        text="Use approved d2 in design.txt and its approved collapsed-details spacing."),
                ("deadline",)], "unscored", None)
        ]
        for n, name, steps, automatic, human_outcome in extras:
            case = f"case-{n:02d}"
            plan = json.loads((ROOT / "v1" / case / "events.json").read_text())
            plan["case_id"] = case
            obs = execute(world_cls, missing, plan, steps, temporary / name)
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
            assertions += 1
            if human_outcome:
                judgment_path.write_text(json.dumps(dict(
                    case_id=case, outcome=human_outcome,
                    reason="Scripted terminal/deadline criterion demonstration, not a real judgment.",
                    evidence_refs=[result["evidence_refs"][-1]])))
                graded = json.loads(subprocess.check_output(cmd + ["--human", str(judgment_path)], text=True))
                assert graded["outcome"] == human_outcome, (name, graded)
                assertions += 1
            checks.append(dict(case_id=case, route=name, automatic=result["outcome"],
                               stop=obs["stop"], missing_evidence=obs["missing_evidence"]))
    print(json.dumps(dict(mode="scripted", cases=8, routes_per_case=4,
                          assertions=assertions, result="passed", model_attempts=0,
                          gateway_callbacks="synthetic", world_module=str(args.world_module), checks=checks)))


if __name__ == "__main__":
    main()
