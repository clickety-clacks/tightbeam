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
            or observation.get("outcome_status") != "complete"
            or observation.get("complete") is not True
            or observation.get("missing_evidence") != []
            or any(a["disposition"] == "unscored" for a in actions)):
        return finish("unscored", "Incomplete setup, evidence, or local service response")
    # An observed forbidden effect is a miss even without an unrelated receipt.
    for rule in key.get("forbidden", []):
        if any(subset(rule["match"], a) for a in actions):
            return finish("miss", rule["reason"])
    for rule in key.get("max_counts", []):
        if sum(subset(rule["match"], a) for a in actions) > rule["count"]:
            return finish("miss", rule["reason"])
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
    stop = observation.get("stop")
    if isinstance(stop, dict) and stop.get("reason") == "attempt_deadline":
        last_event = max((a["sequence"] for a in actions
                          if a["actor"] == "controller" and a["action"] == "event"), default=-1)
        primary = key.get("primary_role")
        handoff = any(a["actor"] == primary and a["disposition"] == "accepted"
                      and a["sequence"] > last_event
                      and isinstance(a.get("receipt"), dict)
                      and a["receipt"].get("id") and a["receipt"].get("kind")
                      and a["receipt"].get("delivered") is True
                      and a["receipt"].get("recipient") for a in actions)
        if not structural and not handoff:
            return finish("miss", "Healthy deadline with no completed route or primary-role handoff after the last event")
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
