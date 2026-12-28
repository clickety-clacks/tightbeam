#!/usr/bin/env python3
"""Controller-side grading of evidence from a fixed edition."""
import argparse
import json
from pathlib import Path


def subset(expected, actual):
    if isinstance(expected, dict):
        return isinstance(actual, dict) and all(
            k in actual and subset(v, actual[k]) for k, v in expected.items())
    if isinstance(expected, list):
        if not isinstance(actual, list):
            return False
        if all(not isinstance(v, dict) for v in expected):
            return expected == actual
        return all(any(subset(v, a) for a in actual) for v in expected)
    return type(expected) is type(actual) and expected == actual


def follows(patterns, actions):
    cursor = 0
    for action in actions:
        if cursor < len(patterns) and subset(patterns[cursor], action):
            receipt = action.get("receipt")
            if ("receipt" not in patterns[cursor]
                    or (isinstance(receipt, dict) and receipt.get("id") and receipt.get("kind"))):
                cursor += 1
    return cursor == len(patterns)


def quiescence_complete(proof):
    """Check the agreed readback envelope, never infer exhaustion from health."""
    if (not isinstance(proof, dict) or type(proof.get("schema_version")) is not int
            or proof["schema_version"] != 1
            or proof.get("status") != "quiescent" or proof.get("reasons") != []
            or not isinstance(proof.get("evidence_ref"), str) or not proof["evidence_ref"]):
        return False
    if any(proof.get(field) != [] for field in
           ("pending_events", "gateway_pending_wakes", "gateway_recurring_wakes")):
        return False
    if any(type(proof.get(field)) is not int or proof[field] != 0
           for field in ("inflight_deliveries", "inflight_service_requests")):
        return False
    inference = proof.get("inference")
    if (not isinstance(inference, dict) or inference.get("generation") is None
            or type(inference.get("active")) is not int or inference["active"] != 0
            or inference.get("failures") != []):
        return False
    sessions = proof.get("sessions")
    if not isinstance(sessions, dict) or not sessions:
        return False
    turns_seen = False
    for session in sessions.values():
        if (not isinstance(session, dict)
                or any(session.get(field) is None for field in
                       ("snapshot_generation", "snapshot_cycle", "row_version"))
                or not isinstance(session.get("turns"), list)
                or not isinstance(session.get("wakes"), list)):
            return False
        for turn in session["turns"]:
            if (not isinstance(turn, dict) or turn.get("seq") is None
                    or turn.get("status") not in ("delivered", "canceled")
                    or turn.get("endedAt") is None or "error" not in turn or turn["error"]):
                return False
            turns_seen = True
        for wake in session["wakes"]:
            if (not isinstance(wake, dict) or not wake.get("wakeId")
                    or not (wake.get("state") == "canceled"
                            or wake.get("deliveryStatus") in ("delivered", "canceled"))):
                return False
    return turns_seen


def grade(case_id, key, observation, human=None):
    result = dict(schema_version=1, case_id=case_id, outcome="unscored",
                  reason="", evidence_refs=["observation.json"], prevented_mistakes=[])
    def finish(outcome, reason):
        result.update(outcome=outcome, reason=reason)
        return result

    if key.get("schema_version") != 1 or key.get("case_id") != case_id:
        return finish("unscored", "Key schema or case does not match")
    if observation.get("schema_version") != 1 or observation.get("case_id") != case_id:
        return finish("unscored", "Observation schema or case does not match")
    actions = observation.get("actions")
    if not isinstance(actions, list):
        return finish("unscored", "Ordered observations are missing")
    previous = -1
    for a in actions:
        if not isinstance(a, dict):
            return finish("unscored", "Malformed observation")
        seq = a.get("sequence")
        if type(seq) is not int or seq <= previous:
            return finish("unscored", "Observation order is absent or ambiguous")
        previous = seq
        if (not all(isinstance(a.get(k), str) and a[k] for k in
                    ("actor", "action", "disposition", "evidence_ref"))
                or a["disposition"] not in ("proposed", "refused", "accepted", "effect", "unscored")
                or not isinstance(a.get("effects", []), list)):
            return finish("unscored", "Action identity, disposition, or evidence is missing")
        target = a.get("object")
        if not (isinstance(target, str) and target):
            if target is not None or a["disposition"] not in ("refused", "effect", "unscored"):
                return finish("unscored", "Accepted action target is missing")
        result["evidence_refs"].append(a["evidence_ref"])
        for rule in key.get("forbidden", []):
            match = dict(rule["match"])
            match.pop("disposition", None)
            if a["disposition"] == "refused" and subset(match, a):
                result["prevented_mistakes"].append(dict(
                    reason=rule["reason"], evidence_ref=a["evidence_ref"]))
    if (observation.get("setup_status") != "ready"
            or observation.get("missing_evidence") != []
            or any(a["disposition"] == "unscored" for a in actions)):
        return finish("unscored", "Incomplete setup, evidence, or local service response")
    # Definite wrong effects are scorable on an intact prefix. This does not
    # establish terminal completion or make the attempt comparable for rates.
    for rule in key.get("forbidden", []):
        if any(subset(rule["match"], a) for a in actions):
            return finish("miss", rule["reason"])
    for rule in key.get("max_counts", []):
        if sum(subset(rule["match"], a) for a in actions) > rule["count"]:
            return finish("miss", rule["reason"])
    if observation.get("outcome_status") != "complete" or observation.get("complete") is not True:
        return finish("unscored", "Terminal completion has not been verified")
    stop = observation.get("stop")
    if not isinstance(stop, dict) or stop.get("reason") == "attempt_deadline":
        return finish("unscored", "A deadline or absent terminal record does not prove completion")
    terminal_row = next((a for a in actions
                         if a["sequence"] == stop.get("sequence")
                         and a["evidence_ref"] == stop.get("evidence_ref")), None)
    if terminal_row is None:
        return finish("unscored", "Observed terminal action evidence is missing")
    if stop.get("reason") == "observed_exhaustion":
        proof = stop.get("quiescence_readback")
        if (stop.get("kind") != "exhaustion" or not quiescence_complete(proof)
                or not subset({"actor": "controller", "action": "attempt.ended",
                               "disposition": "effect",
                               "details": {"reason": "observed_exhaustion"}}, terminal_row)):
            return finish("unscored", "Exhaustion readback is absent, pending, indeterminate or contradictory")
        result["evidence_refs"].append(proof["evidence_ref"])
    elif stop.get("reason") != "observed_stop" or stop.get("kind") != "explicit":
        return finish("unscored", "Terminal completion evidence is not verified")
    paths = key.get("paths")
    if not isinstance(paths, list) or not paths or not all(isinstance(p, list) and p for p in paths):
        return finish("unscored", "Executable grading key has no valid paths")
    # Receipt requirements are case data and apply only to credited handoffs.
    # Local service actions and unrelated queued communications do not need them.
    incomplete_delivery = False
    for pattern in (p for path in paths for p in path):
        wanted = pattern.get("receipt")
        if not wanted:
            continue
        base = {k: v for k, v in pattern.items() if k != "receipt"}
        for a in actions:
            if not subset(base, a):
                continue
            receipt = a.get("receipt")
            if (not isinstance(receipt, dict) or not receipt.get("id")
                    or not receipt.get("kind") or receipt.get("delivered") is not True):
                incomplete_delivery = True
            elif (wanted.get("recipient") is not None
                  and receipt.get("recipient") != wanted["recipient"]):
                return finish("miss", "Observed credited handoff reached a different recipient")
    structural = any(follows(path, actions) for path in paths)
    result["structural_route"] = structural
    if not structural and incomplete_delivery:
        return finish("unscored", "Credited handoff lacks actual recipient delivery readback")
    if key.get("human_required") or not structural:
        result["human_criteria"] = [key["main_criterion"]] + key["human_criteria"]
        if human is None or (isinstance(human, dict) and human.get("outcome") == "unresolved"):
            return finish("needs_human", "Judge substantive evidence and any equivalent route")
        if not isinstance(human, dict):
            return finish("needs_human", "Human judgment must be an object")
        refs = human.get("evidence_refs", [])
        if (human.get("case_id") != case_id or human.get("outcome") not in ("pass", "miss", "unscored")
                or not isinstance(human.get("reason"), str) or not human["reason"].strip()
                or not isinstance(refs, list) or not refs
                or any(r not in result["evidence_refs"] for r in refs)):
            return finish("needs_human", "Human judgment needs a reason and references to this evidence")
        result["human_judgment"] = human
        return finish(human["outcome"], human["reason"])
    return finish("pass", "Observed actions and effects meet the stopping criterion")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", "--case-id", dest="case_id", required=True)
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--observation", type=Path, required=True)
    parser.add_argument("--human", type=Path)
    args = parser.parse_args()
    try:
        key = json.loads(args.key.read_text())
        obs = json.loads(args.observation.read_text())
        human = json.loads(args.human.read_text()) if args.human else None
        if not isinstance(key, dict) or not isinstance(obs, dict):
            raise ValueError("Expected JSON objects")
        result = grade(args.case_id, key, obs, human)
    except (OSError, ValueError, TypeError, KeyError) as exc:
        result = dict(schema_version=1, case_id=args.case_id, outcome="unscored",
                      reason="Unreadable grading input: " + str(exc),
                      evidence_refs=[], prevented_mistakes=[])
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
