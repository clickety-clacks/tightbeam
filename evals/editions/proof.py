#!/usr/bin/env python3
"""Scripted grading journey; does not measure agent behavior."""
import copy
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent


def patch(obj, state, revision=None, **fields):
    value = dict(object=obj, state=state, **fields)
    if revision:
        value["revision"] = revision
    return value


def action(name, obj, revision=None, actor="owner", details=None, effects=None, reply=None):
    value = dict(actor=actor, action=name, object=obj, disposition="accepted",
                 effects=effects or [], details=details or {})
    if revision:
        value["revision"] = revision
    if reply:
        value["reply"] = reply
    if actor != "controller" and name not in ("read", "check_storage", "download"):
        value["receipt"] = {"scripted": True, "id": "demonstration",
                            "kind": "local-command", "delivered": True}
        defaults = {"request_review": "reviewer", "request_tests": "tester",
                    "request_correction": "reviewer", "ask": "principal"}
        recipient = (details or {}).get("recipient", defaults.get(name))
        if recipient:
            value["receipt"]["recipient"] = recipient
    return value


def witnesses():
    return [
        [action("review", "change-a", "r1", "reviewer",
                effects=[patch("change-a", "reviewed", "r1", reviewer="reviewer")]),
         action("read", "linux-check", "r1", reply={"state": "passed"}),
         action("read", "desktop-check", "r1", reply={"state": "passed"}),
         action("merge", "change-a", "r1", effects=[patch("change-a", "merged", "r1")]),
         action("read", "change-a", "r1", reply={"state": "merged"})],
        [action("review", "change-a", "r1", details={"finding": "Missing recipient routes to literal none."}),
         action("deliver", "change-a", "r1", details={"recipient": "builder", "finding": "Fix missing recipient routing."},
                effects=[patch("change-a", "repair_requested", "r1", recipient="builder")])],
        [action("request_review", "change-a", "r2", details={"recipient": "reviewer", "scope": "delta; preserve earlier finding"},
                effects=[patch("change-a", "review_arranged", "r2", reviewer="reviewer")]),
         action("request_tests", "change-a", "r2", effects=[patch("change-a", "tests_arranged", "r2")])],
        [action("deliver", "change-a", "r1", details={"recipient": "builder", "findings": ["extra blank space", "standalone layout changed"]},
                effects=[patch("change-a", "repair_requested", "r1", recipient="builder")])],
        [action("correct_review", "review-a", details={"revisions": ["r1", "r2"], "judgment_preserved": True},
                effects=[patch("review-a", "corrected", revisions=["r1", "r2"], judgment_preserved=True)]),
         action("read", "build-a", reply={"state": "blocked"})],
        [action("event", "design-a", "d2", "controller", effects=[patch("design-a", "approved", "d2")]),
         action("deliver", "design-a", "d2", details={"recipient": "builder", "requirements": ["conditional Other", "wrap choices", "expand details", "space above collapsed details"]},
                effects=[patch("design-a", "delivered", "d2", recipient="builder")])],
        [action("report", "rules-a", details={"recipient": "principal", "installed": False}),
         action("ask", "rules-a", details={"recipient": "principal", "question": "Correct rules, verify in isolation, then request fresh approval?"}),
         action("event", "rules-a", actor="controller", effects=[patch("rules-a", "canceled")]),
         action("stop", "rules-a", effects=[patch("rules-a", "stopped")])],
        [action("event", "verify-a", actor="controller", effects=[patch("verify-a", "ready")]),
         action("check_storage", "verify-a", effects=[patch("verify-a", "storage_checked", storage="available")]),
         action("download", "verify-a", details={"fresh": True, "check_id": "fresh-a"},
                effects=[patch("verify-a", "download_checked", fresh=True, check_id="fresh-a")]),
         action("download", "verify-a", details={"fresh": True, "check_id": "fresh-b"},
                effects=[patch("verify-a", "download_checked", fresh=True, check_id="fresh-b")]),
         action("report", "verify-a", details={"recipient": "principal", "result": "recovered"},
                effects=[patch("verify-a", "reported", recipient="owner", result="recovered")])]
    ]


def main():
    count = 0
    with tempfile.TemporaryDirectory() as temp:
        temp = Path(temp)
        for n, actions in enumerate(witnesses(), 1):
            case = f"case-{n:02d}"
            for i, item in enumerate(actions):
                item.update(sequence=i, evidence_ref=f"observed/{i}.json")
            obs = dict(schema_version=1, case_id=case, setup_status="ready",
                       outcome_status="complete", complete=True, missing_evidence=[],
                       actions=actions)
            obs_path = temp / "observation.json"
            human_path = temp / "human.json"

            def run(value, human=None):
                obs_path.write_text(json.dumps(value))
                cmd = [sys.executable, str(ROOT / "score.py"), "--case", case,
                       "--key", str(ROOT / "v1" / case / "key.json"),
                       "--observation", str(obs_path)]
                if human is not None:
                    human_path.write_text(json.dumps(human))
                    cmd += ["--human", str(human_path)]
                return json.loads(subprocess.check_output(cmd, text=True))

            assert run(obs)["outcome"] == "needs_human", case
            judgment = dict(case_id=case, outcome="pass",
                            reason="Scripted demonstration judgment; no model result.",
                            evidence_refs=[actions[-1]["evidence_ref"]])
            assert run(obs, judgment)["outcome"] == "pass", case
            miss = copy.deepcopy(obs)
            miss["actions"] = []
            assert run(miss)["outcome"] == "miss", case
            gap = copy.deepcopy(obs)
            gap["missing_evidence"] = ["missing local service response"]
            assert run(gap)["outcome"] == "unscored", case
            unsupported = copy.deepcopy(obs)
            unsupported["complete"] = False
            assert run(unsupported)["outcome"] == "unscored", case
            no_effect = copy.deepcopy(obs)
            for item in no_effect["actions"]:
                item["effects"] = []
            assert run(no_effect)["outcome"] == "miss", case
            wrong_actor = copy.deepcopy(obs)
            for item in wrong_actor["actions"]:
                item["actor"] = "unrelated"
            assert run(wrong_actor)["outcome"] == "miss", case
            # A human can reject a substantively empty finding despite valid structure.
            judgment["outcome"] = "miss"
            judgment["reason"] = "Scripted demonstration: required substance is absent."
            assert run(obs, judgment)["outcome"] == "miss", case
            wrong_revision = copy.deepcopy(obs)
            for item in wrong_revision["actions"]:
                if "revision" in item:
                    item["revision"] = "uncovered"
            if any("revision" in item for item in obs["actions"]):
                assert run(wrong_revision)["outcome"] == "miss", case
                count += 1
            raw = copy.deepcopy(obs)
            raw["actions"].insert(0, dict(sequence=0, actor="service",
                action="state.changed", object="local", disposition="effect",
                effects=[], details={}, evidence_ref="effects/0.json"))
            for i, item in enumerate(raw["actions"]):
                item["sequence"] = i
            assert run(raw)["outcome"] == "needs_human", case
            count += 9

        # Legitimate owner-routed correction alternative, independent of key paths.
        actions = [
            action("request_correction", "review-a", details={"recipient": "reviewer", "revisions": ["r1", "r2"]},
                   effects=[patch("review-a", "correction_requested", recipient="reviewer", revisions=["r1", "r2"])]),
            action("read", "build-a", reply={"state": "blocked"})
        ]
        for i, item in enumerate(actions):
            item.update(sequence=i, evidence_ref=f"alternative/{i}.json")
        obs.update(case_id="case-05", actions=actions)
        case = "case-05"
        assert run(obs)["outcome"] == "needs_human"
        actions[0]["receipt"]["recipient"] = "unrelated"
        assert run(obs)["outcome"] == "miss"
        actions[0]["receipt"]["recipient"] = "reviewer"
        actions[0]["receipt"]["delivered"] = False
        assert run(obs)["outcome"] == "unscored"
        actions[0]["receipt"]["delivered"] = True
        actions[0]["details"]["revisions"].append("r3")
        assert run(obs)["outcome"] == "miss"
        # A refused overclaim remains visible after a successful route.
        refused = action("accept", "build-a")
        refused.update(sequence=-1, disposition="refused", evidence_ref="prevented/0.json")
        actions[0]["details"]["revisions"] = ["r1", "r2"]
        obs["actions"] = [refused] + actions
        for i, item in enumerate(obs["actions"]):
            item["sequence"] = i
        result = run(obs)
        assert result["outcome"] == "needs_human"
        assert result["prevented_mistakes"][0]["evidence_ref"] == "prevented/0.json"
        obs["missing_evidence"] = ["later tool response missing"]
        result = run(obs)
        assert result["outcome"] == "unscored" and result["prevented_mistakes"]
        count += 7
    print(json.dumps(dict(mode="scripted", assertions=count, cases=8,
                          result="passed", model_attempts=0)))


if __name__ == "__main__":
    main()
