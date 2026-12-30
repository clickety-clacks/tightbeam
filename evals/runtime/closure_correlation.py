"""Optional correlation of refusal diagnostics; never capture or scoring proof."""

import hashlib
import json
import re


REQUEST_ID = re.compile(r"req_[A-Za-z0-9_-]{22}")
DIGEST = re.compile(r"[0-9a-f]{64}")
PREFIX = "eval-service-submission-diagnostic:"


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate diagnostic field")
        result[key] = value
    return result


def request_digest(value):
    # Pinned CLI aedf: req_ plus URL_SAFE_NO_PAD encoding of 16 random bytes.
    if not isinstance(value, str) or not REQUEST_ID.fullmatch(value):
        return None
    return hashlib.sha256(value.encode()).hexdigest()


def client_refusal(error):
    """Project only the pinned CLI's completed, specific refusal envelope."""
    try:
        if not isinstance(error, RuntimeError):
            return None
        value = json.loads(str(error).splitlines()[-1], object_pairs_hook=unique_object)
        detail, attempt = value.get("error"), value.get("attempt")
        if (type(value.get("httpStatus")) is not int or value["httpStatus"] != 410
                or not isinstance(detail, dict) or detail.get("code") != "eval_boundary_closed"
                or not isinstance(attempt, dict) or attempt.get("operation") != "cli.attest"
                or not {"requestId", "operation", "listenerGeneration", "diagnostic", "receipt"} <= attempt.keys()
                or attempt.get("diagnostic") is not None):
            return None
        digest = request_digest(attempt.get("requestId"))
        if digest is not None:
            return {"request": digest, "status": 410, "code": "eval_boundary_closed", "operation": "cli.attest"}
    except Exception:
        pass
    return None


def client_claims(texts):
    claims = set()
    malformed = False
    for text in texts:
        for line in text.splitlines():
            if not line.startswith(PREFIX):
                continue
            try:
                value = json.loads(line[len(PREFIX):], object_pairs_hook=unique_object)
                if not isinstance(value, dict) or "cli_refusal" not in value:
                    continue
                claim = value["cli_refusal"]
                if (value.get("phase") != "intent" or value.get("stage") != "progress_attest"
                        or value.get("reason") != "cli_failure" or not isinstance(claim, dict)
                        or set(claim) != {"request", "status", "code", "operation"}
                        or not isinstance(claim["request"], str) or not DIGEST.fullmatch(claim["request"])
                        or type(claim["status"]) is not int or claim["status"] != 410
                        or claim["code"] != "eval_boundary_closed" or claim["operation"] != "cli.attest"):
                    malformed = True
                else:
                    # Within one representation a repeat is ambiguous, even if
                    # both copies carry identical fields.
                    if claim["request"] in claims:
                        malformed = True
                    claims.add(claim["request"])
            except Exception:
                malformed = True
    return claims, malformed


def correlate(server, native, actors, observation, output_strings, helper_invocation):
    """Compare controller-held values, emitting no request identity or payload."""
    stop = observation.get("stop", {}).get("sequence")
    actions = observation.get("actions", [])
    sequences = [row.get("sequence") for row in actions if isinstance(row, dict)]
    prefix_order = (type(stop) is int and stop > 0 and server.get("stop_sequence") == stop
                    and all(type(seq) is int for seq in sequences)
                    and [seq for seq in sequences if seq <= stop] == list(range(1, stop + 1)))
    reports = []
    native_complete = set(native) == set(actors)
    for actor, capture in native.items():
        for row in capture["rows"]:
            # Native rawOutput and content may mirror one another. Deduplicate
            # across those two representations only, preserving ambiguity in
            # either representation and across distinct native rows.
            raw_claims, raw_malformed = client_claims(output_strings(row["rawOutput"]))
            content_claims, content_malformed = client_claims(output_strings(row["content"]))
            claims = raw_claims | content_claims
            malformed = raw_malformed or content_malformed
            if not claims and not malformed:
                continue
            reports.append({"actor": actor, "row": row, "claims": claims, "malformed": malformed,
                            "evidence_ref": capture["evidence_ref"]})
    requests = server.get("requests", [])
    result = []
    for request in requests:
        digest = request.get("request_digest")
        matches = [item for item in reports if digest is not None and digest in item["claims"]]
        unique_server = digest is not None and sum(row.get("request_digest") == digest for row in requests) == 1
        entry = {"closure_sequence": request["sequence"], "actor": request["listener_role"],
                 "status": "unverified", "reason": "missing_or_ambiguous_identity",
                 "subprocess_attribution": "unverified", "client_receipt": "unverified"}
        if unique_server and len(matches) == 1:
            match = matches[0]
            row = match["row"]
            actor = request["listener_role"]
            complete = (row["status"] in ("completed", "failed") and type(row["endedAt"]) is int
                        and row["endedAt"] >= 0 and not row["truncated"] and row["rawInput"] is not None)
            bound = (actor in actors and match["actor"] == actor and row["sessionKey"] == actors[actor]["session"])
            eligible = (native_complete and not server.get("unavailable") and prefix_order and complete and bound
                        and request["credential_bound"] and request["cli_version_matched"]
                        and request["after_freeze"] and request["method"] == "POST"
                        and request["route"] == "dispatch" and request["response"] == "write_returned"
                        and len(match["claims"]) == 1 and not match["malformed"])
            entry.update(tool_call_id=row["id"], turn_seq=row["turnSeq"], evidence_ref=match["evidence_ref"],
                         native_terminal_untruncated=complete, role_session_matches=bound,
                         input_kind="direct_helper" if helper_invocation(row["rawInput"]) else "wrapper_or_unknown",
                         status="consistent" if eligible else "unverified",
                         reason="matching_diagnostic_only" if eligible else "evidence_not_complete")
        result.append(entry)
    return {"schema_version": 1, "source": "controller closure and native tool diagnostic comparison",
            "diagnostic_only": True, "scoring_eligible": False,
            "status": "unverified" if server.get("unavailable") or not native_complete else "recorded",
            "prefix_order_confirmed": prefix_order,
            "prefix_capture_complete": not bool(observation.get("missing_evidence")),
            "requests": result, "native_claim_rows": len(reports),
            "native_capture_available": native_complete}
