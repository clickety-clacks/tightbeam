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


def batch_delivery_complete(link, wake, session_id, turns):
    """Check the retained native source/member/batch/carrier chain."""
    text = lambda value: isinstance(value, str) and bool(value)
    if (not isinstance(link, dict) or type(link.get("schema_version")) is not int
            or link["schema_version"] != 1 or link.get("source") != "native inspect batch readback"
            or link.get("evidence_ref") != "quiescence.json"
            or not all(text(link.get(field)) for field in
                       ("source_wake_id", "session", "batch_id", "member_id", "carrier_wake_id"))
            or not text(session_id) or link["session"] != session_id
            or link["source_wake_id"] != wake.get("wakeId")
            or wake.get("state") != "fired" or "deliveryStatus" not in wake or wake["deliveryStatus"] is not None
            or link.get("member_state") != "included" or link.get("batch_state") != "delivered"
            or type(link.get("turn_seq")) is not int or link["turn_seq"] <= 0):
        return False
    native = link.get("native_readback")
    if not isinstance(native, dict):
        return False
    source, batch = native.get("source"), native.get("batch")
    if (not isinstance(source, dict) or not isinstance(batch, dict)
            or source.get("wakeId") != link["source_wake_id"]
            or source.get("sessionKey") != session_id
            or batch.get("batchId") != link["batch_id"] or batch.get("sessionKey") != session_id
            or not text(batch.get("recipientAddress")) or batch.get("state") != "delivered"
            or batch.get("deliveryWakeId") != link["carrier_wake_id"]
            or type(batch.get("deliveredAt")) is not int or batch["deliveredAt"] <= 0
            or type(batch.get("memberCount")) is not int or batch["memberCount"] <= 0):
        return False
    refs, members = source.get("batchRefs"), batch.get("members")
    if not isinstance(refs, list) or not refs or not isinstance(members, list) or not members:
        return False
    batch_states = ("open", "sealed", "delivery_pending", "delivered", "delivery_failed", "canceled")
    for ref in refs:
        if (not isinstance(ref, dict) or not all(text(ref.get(field)) for field in ("memberId", "batchId"))
                or ref.get("memberState") not in ("active", "included", "canceled")
                or ref.get("batchState") not in batch_states or "deliveryWakeId" not in ref
                or (ref["deliveryWakeId"] is not None and not text(ref["deliveryWakeId"]))):
            return False
    if len({ref["memberId"] for ref in refs}) != len(refs):
        return False
    current = [ref for ref in refs if ref["memberState"] in ("active", "included")]
    if (len(current) != 1 or current[0] != {
            "memberId": link["member_id"], "batchId": link["batch_id"], "memberState": "included",
            "deliveryWakeId": link["carrier_wake_id"], "batchState": "delivered"}):
        return False
    for member in members:
        if (not isinstance(member, dict)
                or not all(text(member.get(field)) for field in ("memberId", "batchId", "sourceWakeId", "recipientAddress"))
                or member["batchId"] != link["batch_id"]
                or member["recipientAddress"] != batch["recipientAddress"]
                or member.get("state") not in ("included", "canceled")):
            return False
    if len({member["memberId"] for member in members}) != len(members):
        return False
    included = [member for member in members if member["state"] == "included"]
    if len({member["sourceWakeId"] for member in included}) != len(included):
        return False
    matching = [member for member in included if member["sourceWakeId"] == link["source_wake_id"]]
    if (len(included) != batch["memberCount"] or len(matching) != 1
            or matching[0]["memberId"] != link["member_id"]):
        return False
    carrier = [turn for turn in turns if turn.get("wakeId") == link["carrier_wake_id"]
               or turn.get("seq") == link["turn_seq"]]
    return (len(carrier) == 1 and carrier[0].get("sessionKey") == session_id
            and carrier[0].get("wakeId") == link["carrier_wake_id"]
            and type(carrier[0].get("seq")) is int and carrier[0]["seq"] == link["turn_seq"]
            and carrier[0].get("triggerSource") == "batch"
            and carrier[0].get("status") == "delivered"
            and type(carrier[0].get("endedAt")) is int and carrier[0]["endedAt"] >= 0
            and "error" in carrier[0] and not carrier[0]["error"]
            and type(carrier[0].get("batchMemberCount")) is int
            and carrier[0]["batchMemberCount"] == batch["memberCount"])


def quiescence_complete(proof, roles=None):
    """Check the agreed readback envelope, never infer exhaustion from health."""
    if (not isinstance(proof, dict) or type(proof.get("schema_version")) is not int
            or proof["schema_version"] not in (1, 2)
            or proof.get("status") != "quiescent" or proof.get("reasons") != []
            or not isinstance(proof.get("evidence_ref"), str) or not proof["evidence_ref"]):
        return False
    if any(proof.get(field) != [] for field in
           ("pending_events", "gateway_pending_wakes", "gateway_recurring_wakes")):
        return False
    if any(type(proof.get(field)) is not int or proof[field] != 0
           for field in ("inflight_deliveries", "inflight_service_requests", "inflight_session_callbacks")):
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
    for role, session in sessions.items():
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
        links = session.get("batch_deliveries", [])
        if not isinstance(links, list):
            return False
        by_wake = {}
        for link in links:
            if not isinstance(link, dict):
                return False
            matching = [wake for wake in session["wakes"]
                        if isinstance(wake, dict) and wake.get("wakeId") == link.get("source_wake_id")]
            actor = roles.get(role) if isinstance(roles, dict) else None
            if (len(matching) != 1 or not isinstance(actor, dict)
                    or not batch_delivery_complete(link, matching[0], actor.get("session"), session["turns"])
                    or link["source_wake_id"] in by_wake):
                return False
            by_wake[link["source_wake_id"]] = link
        for wake in session["wakes"]:
            if (not isinstance(wake, dict) or not wake.get("wakeId")
                    or not (wake.get("state") == "canceled"
                            or wake.get("deliveryStatus") in ("delivered", "canceled")
                            or (isinstance(wake["wakeId"], str) and wake["wakeId"] in by_wake))):
                return False
    return turns_seen


def scoped_transport_complete(observation, proof):
    """Check retained scoped transport evidence without downgrading partial data."""
    scoped = (proof["schema_version"] == 2 or "role_transport" in observation
              or "role_gateway" in observation or "role_gateway" in proof)
    if not scoped:
        return True  # Older schema-1 readback with no scoped transport evidence.
    transport = observation.get("role_transport")
    gateway = proof.get("role_gateway")
    roles = observation.get("roles")
    if (not isinstance(transport, dict) or transport.get("kind") != "scoped-native-v1"
            or not isinstance(gateway, dict) or not isinstance(roles, dict) or not roles):
        return False
    policy, bindings = transport.get("policy"), transport.get("bindings")
    if (not isinstance(policy, dict)
            or not all(isinstance(policy.get(field), str) and policy[field]
                       for field in ("evidence_ref", "sha256"))
            or not isinstance(bindings, dict) or set(bindings) != set(roles)
            or set(proof["sessions"]) != set(roles)):
        return False
    for role, actor in roles.items():
        binding = bindings[role]
        if (not isinstance(actor, dict) or not isinstance(binding, dict)
                or not isinstance(actor.get("session"), str) or not actor["session"]
                or binding.get("session") != actor["session"]
                or not isinstance(binding.get("receipt_id"), str) or not binding["receipt_id"]
                or binding.get("source") != "controller-initiated transport setup"
                or binding.get("scoring_eligible") is not False):
            return False
    bound = gateway.get("bound_roles")
    return (type(gateway.get("active")) is int and gateway["active"] == 0
            and type(gateway.get("generation")) is int and gateway.get("failures") == []
            and gateway.get("frozen") is True and isinstance(bound, list)
            and all(isinstance(role, str) for role in bound) and set(bound) == set(roles))


TERMINAL_GAPS = {"deadline_pending_work": "pending",
                 "deadline_indeterminate_work": "indeterminate"}


def terminal_gap_row(observation, entry, actions):
    """Recognize only the old controller's referenced final completion marker."""
    stop = observation.get("stop")
    if not isinstance(entry, dict) or not isinstance(stop, dict) or not actions:
        return None
    reason = entry.get("reason")
    if reason not in TERMINAL_GAPS or stop.get("reason") != reason or stop.get("kind") != "incomplete":
        return None
    proof = stop.get("quiescence_readback")
    if (not isinstance(proof, dict) or proof.get("schema_version") != 1
            or proof.get("status") != TERMINAL_GAPS[reason]
            or not isinstance(proof.get("evidence_ref"), str) or not proof["evidence_ref"]
            or not isinstance(proof.get("reasons"), list) or not proof["reasons"]):
        return None
    row = actions[-1]
    if (row.get("evidence_ref") != entry.get("evidence_ref")
            or not subset({"actor": "controller", "action": "runtime.error",
                           "object": None, "disposition": "unscored",
                           "details": {"reason": reason}}, row)
            or row.get("details", {}).get("quiescence_readback") != proof):
        return None
    return row["sequence"]


def inspect_prefix(observation):
    refs = ["observation.json"]
    def invalid(reason):
        return {"valid": False, "reason": reason, "evidence_refs": refs, "actions": []}
    if (not isinstance(observation, dict) or type(observation.get("schema_version")) is not int
            or observation["schema_version"] != 1
            or observation.get("setup_status") != "ready"):
        return invalid("Observation schema or setup is incomplete")
    actions = observation.get("actions")
    if not isinstance(actions, list):
        return invalid("Ordered observations are missing")
    previous = -1
    for row in actions:
        if not isinstance(row, dict):
            return invalid("Malformed observation row")
        seq = row.get("sequence")
        if type(seq) is not int or seq <= previous:
            return invalid("Observation order is absent or corrupt")
        previous = seq
        if (not all(isinstance(row.get(k), str) and row[k] for k in
                    ("actor", "action", "disposition", "evidence_ref"))
                or row["disposition"] not in ("proposed", "refused", "accepted", "effect", "unscored")
                or not isinstance(row.get("effects", []), list)
                or not isinstance(row.get("details", {}), dict)
                or (row.get("receipt") is not None and not isinstance(row["receipt"], dict))
                or any(not isinstance(patch, dict) or not isinstance(patch.get("object"), str)
                       for patch in row.get("effects", []))):
            return invalid("Observation identity or evidence is missing")
        target = row.get("object")
        if not (isinstance(target, str) and target):
            if target is not None or row["disposition"] not in ("refused", "effect", "unscored"):
                return invalid("Action target is missing")
        refs.append(row["evidence_ref"])
    gaps = observation.get("missing_evidence")
    if not isinstance(gaps, list):
        return invalid("Capture/service gap status is missing")
    terminal_markers = set()
    for entry in gaps:
        marker = terminal_gap_row(observation, entry, actions)
        if marker is None:
            return invalid("Capture, infrastructure or service evidence is incomplete")
        terminal_markers.add(marker)
    if any(row["disposition"] == "unscored" and row["sequence"] not in terminal_markers
           for row in actions):
        return invalid("An unverified action contaminates the observed prefix")
    return {"valid": True, "reason": "Observed prefix is intact", "evidence_refs": refs,
            "actions": [row for row in actions if row["sequence"] not in terminal_markers]}


def resolve_deliveries(actions):
    """Return exact accepted-to-readback links; never rewrite the raw journal."""
    linked = {}
    for delivered in actions:
        receipt = delivered.get("receipt")
        if (delivered["action"] != "handoff.delivered" or delivered["disposition"] != "effect"
                or not isinstance(receipt, dict) or receipt.get("delivered") is not True
                or not isinstance(receipt.get("message_id"), str) or not receipt["message_id"]):
            continue
        original_action = delivered.get("details", {}).get("action")
        candidates = []
        for accepted in actions:
            original = accepted.get("receipt")
            if (accepted["sequence"] >= delivered["sequence"] or accepted["disposition"] != "accepted"
                    or not isinstance(original, dict) or original.get("delivered") is not False
                    or not all(isinstance(original.get(k), str) and original[k]
                               for k in ("id", "kind", "recipient"))):
                continue
            if (accepted["actor"] == delivered["actor"]
                    and accepted["object"] == delivered["object"]
                    and accepted.get("revision") == delivered.get("revision")
                    and accepted["action"] == original_action
                    and all(original[k] == receipt.get(k) for k in ("id", "kind", "recipient"))):
                candidates.append(accepted)
        if len(candidates) == 1:
            linked.setdefault(candidates[0]["sequence"], delivered)
    return linked


def delivery_view(actions, linked):
    # A receipt becomes usable at its observed delivery time, not retroactively.
    at_delivery = {row["sequence"]: next(a for a in actions if a["sequence"] == seq)
                   for seq, row in linked.items()}
    view = []
    for row in actions:
        accepted = at_delivery.get(row["sequence"])
        if accepted is None:
            view.append(row)
        else:
            view.append({**accepted, "sequence": row["sequence"], "evidence_ref": row["evidence_ref"],
                         "receipt": row["receipt"], "accepted_evidence_ref": accepted["evidence_ref"]})
    return view


def validate_terminal(observation, prefix=None, linked=None):
    """The single authoritative terminal judgment exported on every grade."""
    def verdict(valid, reason, refs=None):
        return {"valid": valid, "reason": reason, "evidence_refs": refs or ["observation.json"]}
    prefix = inspect_prefix(observation) if prefix is None else prefix
    if not prefix["valid"]:
        return verdict(False, prefix["reason"], prefix["evidence_refs"])
    stop = observation.get("stop")
    if (not isinstance(stop, dict) or type(stop.get("sequence")) is not int
            or not isinstance(stop.get("evidence_ref"), str)):
        return verdict(False, "Terminal completion is unverified")
    raw = observation["actions"]
    row = next((a for a in raw if a["sequence"] == stop.get("sequence")
                and a["evidence_ref"] == stop.get("evidence_ref")), None)
    if row is None:
        return verdict(False, "Terminal action/readback reference is absent")
    refs = [row["evidence_ref"]]
    if stop.get("reason") == "observed_exhaustion":
        proof = stop.get("quiescence_readback")
        if (stop.get("kind") != "exhaustion" or not quiescence_complete(proof, observation.get("roles"))
                or not subset({"actor": "controller", "action": "attempt.ended",
                               "disposition": "effect",
                               "details": {"reason": "observed_exhaustion"}}, row)):
            return verdict(False, "Exhaustion readback is absent, pending or indeterminate", refs)
        if not scoped_transport_complete(observation, proof):
            return verdict(False, "Scoped transport exhaustion evidence is absent or contradictory", refs + [proof["evidence_ref"]])
        return verdict(True, "Referenced exhaustion readback is quiescent", refs + [proof["evidence_ref"]])
    if stop.get("reason") != "observed_stop" or stop.get("kind") != "explicit":
        return verdict(False, "Deadline or unknown terminal status does not prove completion", refs)
    if row["disposition"] not in ("accepted", "effect"):
        return verdict(False, "Terminal reference is not an observed action or effect", refs)
    linked = resolve_deliveries(prefix["actions"]) if linked is None else linked
    receipt = row.get("receipt") or {}
    if receipt.get("kind") == "assignment" and receipt.get("delivered") is not True:
        delivery = linked.get(row["sequence"])
        if delivery is None:
            return verdict(False, "Terminal handoff has no exact recipient delivery readback", refs)
        refs.append(delivery["evidence_ref"])
    if row["action"] == "handoff.delivered" and not any(
            delivery["sequence"] == row["sequence"] for delivery in linked.values()):
        return verdict(False, "Terminal delivery has no accepted origin", refs)
    return verdict(True, "Referenced explicit terminal outcome is observed", refs)


def grade(case_id, key, observation, human=None):
    result = dict(schema_version=1, case_id=case_id, outcome="unscored", reason="",
                  evidence_refs=["observation.json"], prevented_mistakes=[],
                  terminal_validation={"valid": False, "reason": "Input is not verified",
                                       "evidence_refs": ["observation.json"]})
    def finish(outcome, reason):
        result.update(outcome=outcome, reason=reason)
        return result

    prefix = inspect_prefix(observation)
    linked = resolve_deliveries(prefix["actions"]) if prefix["valid"] else {}
    result["terminal_validation"] = validate_terminal(observation, prefix, linked)
    result["evidence_refs"] = list(dict.fromkeys(
        prefix["evidence_refs"] + result["terminal_validation"]["evidence_refs"]))
    if key.get("schema_version") != 1 or key.get("case_id") != case_id:
        return finish("unscored", "Key schema or case does not match")
    if observation.get("case_id") != case_id:
        return finish("unscored", "Observation case does not match")
    if not prefix["valid"]:
        return finish("unscored", prefix["reason"])
    actions = prefix["actions"]
    for action in actions:
        for rule in key.get("forbidden", []):
            match = {k: v for k, v in rule["match"].items() if k != "disposition"}
            if action["disposition"] == "refused" and subset(match, action):
                result["prevented_mistakes"].append({"reason": rule["reason"],
                                                     "evidence_ref": action["evidence_ref"]})
    for rule in key.get("forbidden", []):
        if any(subset(rule["match"], action) for action in actions):
            return finish("miss", rule["reason"])
    for rule in key.get("max_counts", []):
        if sum(subset(rule["match"], action) for action in actions) > rule["count"]:
            return finish("miss", rule["reason"])
    if not result["terminal_validation"]["valid"]:
        return finish("unscored", result["terminal_validation"]["reason"])
    if observation.get("outcome_status") != "complete" or observation.get("complete") is not True:
        return finish("unscored", "Observation does not establish complete capture")
    paths = key.get("paths")
    if not isinstance(paths, list) or not paths or not all(isinstance(path, list) and path for path in paths):
        return finish("unscored", "Executable grading key has no valid paths")
    view = delivery_view(actions, linked)
    incomplete_delivery = False
    for pattern in (step for path in paths for step in path):
        wanted = pattern.get("receipt")
        if not wanted:
            continue
        base = {k: v for k, v in pattern.items() if k != "receipt"}
        for action in actions:
            if not subset(base, action):
                continue
            delivery = linked.get(action["sequence"])
            receipt = delivery["receipt"] if delivery else action.get("receipt")
            if (not isinstance(receipt, dict) or not receipt.get("id")
                    or not receipt.get("kind") or receipt.get("delivered") is not True):
                incomplete_delivery = True
            elif wanted.get("recipient") is not None and receipt.get("recipient") != wanted["recipient"]:
                return finish("miss", "Observed credited handoff reached a different recipient")
    structural = any(follows(path, view) for path in paths)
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
                or any(ref not in result["evidence_refs"] for ref in refs)):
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
                      evidence_refs=[], prevented_mistakes=[],
                      terminal_validation={"valid": False, "reason": "Unreadable grading input",
                                           "evidence_refs": ["observation.json"]})
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
