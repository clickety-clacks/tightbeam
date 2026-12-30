"""Filtered native batch membership for the existing exhaustion readback."""

import re


BATCH_STATES = {"open", "sealed", "delivery_pending", "delivered", "delivery_failed", "canceled"}
MEMBER_STATES = {"active", "included", "canceled"}
BATCH_HINT = re.compile(
    r"\A\[from process:tightbeam\]\n\n\[batched notices: [1-9][0-9]*\]\n"
    r"batchId=(nb_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}) wake (w_nb_[0-9a-f]{64})(?=\s|$)")


class BatchEvidenceUnavailable(ValueError):
    pass


def text(value):
    if not isinstance(value, str) or not value:
        raise BatchEvidenceUnavailable("batch_field_invalid")
    return value


def number(value):
    if type(value) is not int or value < 1:
        raise BatchEvidenceUnavailable("batch_count_invalid")
    return value


def rows(value):
    if not isinstance(value, list) or not all(isinstance(row, dict) for row in value):
        raise BatchEvidenceUnavailable("batch_collection_invalid")
    return value


def unique(values):
    if len(values) != len(set(values)):
        raise BatchEvidenceUnavailable("batch_identity_ambiguous")


def member(row):
    value = {key: text(row[key]) for key in ("memberId", "batchId", "sourceWakeId", "recipientAddress", "state")}
    if value["state"] not in MEMBER_STATES:
        raise BatchEvidenceUnavailable("batch_member_state_unknown")
    return value


def reference(row):
    value = {key: text(row[key]) for key in ("memberId", "batchId", "memberState", "batchState")}
    carrier = row["deliveryWakeId"]
    value["deliveryWakeId"] = None if carrier is None else text(carrier)
    if value["memberState"] not in MEMBER_STATES or value["batchState"] not in BATCH_STATES:
        raise BatchEvidenceUnavailable("batch_reference_state_unknown")
    return value


def project(result):
    """Omit prompts, envelopes, payloads, tokens and unrelated inspect data."""
    raw = result["batch"]
    batch = {key: text(raw[key]) for key in ("batchId", "sessionKey", "recipientAddress", "state")}
    carrier = raw["deliveryWakeId"]
    batch["deliveryWakeId"] = None if carrier is None else text(carrier)
    delivered_at = raw["deliveredAt"]
    if delivered_at is not None and (type(delivered_at) is not int or delivered_at < 0):
        raise BatchEvidenceUnavailable("batch_delivery_time_invalid")
    batch["deliveredAt"] = delivered_at
    # Non-delivered batches may have no included members yet. They are retained
    # only as projections and can never form a positive delivery link.
    count = raw["memberCount"]
    if type(count) is not int or count < 0 or batch["state"] not in BATCH_STATES:
        raise BatchEvidenceUnavailable("batch_state_or_count_invalid")
    batch["memberCount"] = count
    batch["members"] = [member(row) for row in rows(raw["members"])]
    unique([row["memberId"] for row in batch["members"]])
    source_ids = {row["sourceWakeId"] for row in batch["members"]}
    sources = []
    for row in rows(result["wakes"]):
        if row.get("wakeId") not in source_ids:
            continue
        refs = [reference(ref) for ref in rows(row["batchRefs"])]
        unique([ref["memberId"] for ref in refs])
        sources.append({"wakeId": text(row["wakeId"]), "sessionKey": text(row["sessionKey"]), "batchRefs": refs})
    unique([row["wakeId"] for row in sources])
    if {row["wakeId"] for row in sources} != source_ids:
        raise BatchEvidenceUnavailable("batch_sources_incomplete")
    return {"batch": batch, "sources": sources}


def link(source, batch, wake, turns, session):
    """Return a positive join, never a replacement for the raw wake status."""
    if (wake["state"] != "fired" or wake["deliveryStatus"] is not None
            or source["wakeId"] != wake["wakeId"] or source["sessionKey"] != session
            or batch["sessionKey"] != session or batch["state"] != "delivered"
            or type(batch["deliveredAt"]) is not int or batch["deliveredAt"] <= 0):
        return None
    active = [ref for ref in source["batchRefs"] if ref["memberState"] in ("active", "included")]
    if len(active) != 1:
        return None
    ref = active[0]
    included = [row for row in batch["members"] if row["state"] == "included"]
    selected = [row for row in included if row["sourceWakeId"] == source["wakeId"]]
    if len(selected) != 1:
        return None
    chosen = selected[0]
    if (ref["memberState"] != "included" or ref["batchState"] != "delivered"
            or ref["memberId"] != chosen["memberId"] or ref["batchId"] != batch["batchId"]
            or ref["deliveryWakeId"] != batch["deliveryWakeId"] or not batch["deliveryWakeId"]
            or any(row["batchId"] != batch["batchId"] or row["recipientAddress"] != batch["recipientAddress"]
                   for row in batch["members"])
            or batch["memberCount"] != len(included) or not included):
        return None
    # Multiple included occurrences of any source are an ambiguous batch.
    unique([row["sourceWakeId"] for row in included])
    carriers = [turn for turn in turns if turn.get("wakeId") == batch["deliveryWakeId"]]
    if len(carriers) != 1:
        return None
    turn = carriers[0]
    if (turn.get("sessionKey") != session or turn["status"] != "delivered"
            or turn.get("triggerSource") != "batch"
            or type(turn["endedAt"]) is not int or turn["endedAt"] < 0 or turn["error"]
            or type(turn.get("batchMemberCount")) is not int
            or turn["batchMemberCount"] != batch["memberCount"]):
        return None
    return {"schema_version": 1, "source": "native inspect batch readback",
            "source_wake_id": source["wakeId"], "session": session,
            "batch_id": batch["batchId"], "member_id": chosen["memberId"],
            "member_state": "included", "batch_state": "delivered",
            "carrier_wake_id": batch["deliveryWakeId"], "turn_seq": number(turn["seq"]),
            "evidence_ref": "quiescence.json", "native_readback": {"source": source, "batch": batch}}


def collect(gateway, snapshot, session):
    unresolved = {row["wakeId"]: row for row in snapshot["wakes"]
                  if row["state"] == "fired" and row["deliveryStatus"] is None}
    if not unresolved:
        return [], []
    hints = set()
    for row in snapshot["turns"]:
        if (row.get("triggerSource") != "batch" or row.get("sessionKey") != session
                or row.get("status") != "delivered" or row.get("endedAt") is None or row.get("error")):
            continue
        prompt = row.get("prompt")
        if isinstance(prompt, str):
            # Stored native turns include the process prefix before the batch
            # envelope. Require its header immediately after the batch line;
            # source text and quoted later headers are never lookup hints.
            header = BATCH_HINT.match(prompt)
            if header is not None and header.group(2) == row.get("wakeId"):
                hints.add(header.group(1))
    links, sources_read, failures = {}, {}, []
    for batch_id in sorted(hints):
        try:
            # Raw inspect contains private fields. Never use command(), whose
            # diagnostic log retains raw responses. Only project() can leave
            # this scope; exception text is deliberately not retained.
            response = gateway.http("POST", "/agent/dispatch", {
                "asProcess": "eval-controller", "verb": "inspect", "params": {"batchId": batch_id}},
                authenticated=True)
            projected = project(response["result"])
            batch = projected["batch"]
            if batch["batchId"] != batch_id:
                raise BatchEvidenceUnavailable("batch_lookup_mismatch")
            for source in projected["sources"]:
                wake = unresolved.get(source["wakeId"])
                if wake is None:
                    continue
                previous = sources_read.get(source["wakeId"])
                if previous is not None and previous != source:
                    raise BatchEvidenceUnavailable("batch_source_changed_during_readback")
                sources_read[source["wakeId"]] = source
                joined = link(source, batch, wake, snapshot["turns"], session)
                if joined:
                    if source["wakeId"] in links:
                        raise BatchEvidenceUnavailable("batch_link_ambiguous")
                    links[source["wakeId"]] = joined
        except Exception:
            # A failed lookup or malformed/conflicting response must not be
            # hidden by a second successful-looking lookup in this readback.
            failures.append("batch_readback_unavailable_or_conflicting")
    return ([] if failures else list(links.values())), sorted(set(failures))
