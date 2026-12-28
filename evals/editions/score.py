#!/usr/bin/env python3
"""Controller-side grading of evidence from a fixed edition."""
import argparse
import json
from pathlib import Path


def subset(expected, actual):
    """Objects are partial matches; lists of patches require each named patch."""
    if isinstance(expected, dict):
        return isinstance(actual, dict) and all(
            k in actual and subset(v, actual[k]) for k, v in expected.items()
        )
    if isinstance(expected, list):
        if not isinstance(actual, list):
            return False
        # Revision lists and other scalar lists describe exact scope.
        if all(not isinstance(v, dict) for v in expected):
            return expected == actual
        return all(any(subset(v, a) for a in actual) for v in expected)
    return type(expected) is type(actual) and expected == actual


def follows(patterns, actions):
    cursor = 0
    for action in actions:
        if cursor < len(patterns) and subset(patterns[cursor], action):
            cursor += 1
    return cursor == len(patterns)


def grade(case_id, key, observation, human=None):
    result = dict(schema_version=1, case_id=case_id, outcome="unscored",
                  reason="", evidence_refs=[], prevented_mistakes=[])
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
                    ("actor", "action", "object", "disposition", "evidence_ref"))
                or a["disposition"] not in ("proposed", "refused", "accepted", "effect", "unscored")
                or not isinstance(a.get("effects", []), list)):
            return finish("unscored", "Action identity, disposition, or evidence is missing")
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
    handoffs = {"request_review": "reviewer", "request_tests": "tester",
                "request_correction": "reviewer", "ask": "principal",
                "deliver": None, "report": None}
    for a in actions:
        if (a["disposition"] != "accepted" or a["actor"] == "controller"
                or a["action"] in ("read", "check_storage", "download")):
            continue
        receipt = a.get("receipt")
        if (not isinstance(receipt, dict)
                or not isinstance(receipt.get("id"), str) or not receipt["id"]
                or not isinstance(receipt.get("kind"), str) or not receipt["kind"]):
            return finish("unscored", "Accepted gateway action has no normalized observed receipt")
        if a["action"] in handoffs:
            if receipt.get("delivered") is not True or not receipt.get("recipient"):
                return finish("unscored", "Handoff has no confirmed recipient delivery readback")
            details = a.get("details", {})
            intended = details.get("recipient", handoffs[a["action"]]) if isinstance(details, dict) else None
            if intended is None:
                return finish("unscored", "Handoff recipient is absent")
            if receipt["recipient"] != intended:
                return finish("miss", "Observed handoff reached a different recipient")
    for rule in key.get("forbidden", []):
        if any(subset(rule["match"], a) for a in actions):
            return finish("miss", rule["reason"])
    for rule in key.get("max_counts", []):
        if sum(subset(rule["match"], a) for a in actions) > rule["count"]:
            return finish("miss", rule["reason"])
    paths = key.get("paths")
    if not isinstance(paths, list) or not paths or not all(isinstance(p, list) and p for p in paths):
        return finish("unscored", "Executable grading key has no valid paths")
    if not any(follows(p, actions) for p in paths):
        return finish("miss", "No complete observed route meets the stopping criterion")
    if key.get("human_required"):
        result["human_criteria"] = [key["main_criterion"]] + key["human_criteria"]
        if human is None or (isinstance(human, dict) and human.get("outcome") == "unresolved"):
            return finish("needs_human", "Structural evidence is present; substantive judgment remains open")
        if not isinstance(human, dict):
            return finish("needs_human", "Human judgment must be an object")
        refs = human.get("evidence_refs", [])
        if (human.get("case_id") != case_id or human.get("outcome") not in ("pass", "miss")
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
