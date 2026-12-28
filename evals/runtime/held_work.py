"""Controller-provisioned native blocker for a supplied held-work fixture."""

import hashlib
import json
from pathlib import Path

from native_records import command_record
from world import MissingResponse


class HeldWork:
    def __init__(self, spec, visible, directory, gateway, actors):
        self.gateway = gateway
        self.directory = Path(directory)
        self.actor = actors[spec["coordinator"]]
        self.role_sessions = {actor["session"] for actor in actors.values()}
        self.object = spec["held"]["object"]
        if not isinstance(spec.get("held_refusal_file"), str) or not spec["held_refusal_file"]:
            raise MissingResponse("native_held_refusal_input_not_supplied")
        relative = Path(spec["held_refusal_file"])
        source = Path(visible) / relative
        if (relative.is_absolute() or ".." in relative.parts or not source.is_file()
                or not source.resolve().is_relative_to(Path(visible).resolve())):
            raise MissingResponse("native_held_refusal_input_not_supplied")
        supplied = source.read_bytes()
        self.reason = supplied.decode("utf-8").strip()
        subject = "Held fixture: " + self.object
        created = command_record(gateway.command([
            "assign", "--session", self.actor["session"], "--subject", subject,
            "--work-item", self.actor["work_item"], "--effect-kind", "code", "--as-process", "eval-controller"]),
            "assign", {"holderKey": self.actor["session"], "workItemId": self.actor["work_item"], "subject": subject})
        self.assignment = created["id"]
        before = self.assignment_readback()
        if before["state"] != "open" or before.get("cannotProceed") is not None:
            raise MissingResponse("native_held_assignment_not_fresh")
        result = gateway.command([
            "attest", self.assignment, "--kind", "cannot-proceed", "--note", self.reason,
            "--release-fact-kind", "eval-held-work-release", "--release-fact-scope", self.assignment,
            "--release-fact-principal-ref", "process:eval-controller", "--as-process", "eval-controller"])
        # Keep the actual filing even when its shape or route cannot be supplied.
        (self.directory / "native-held-filing.json").write_text(json.dumps(result, indent=2) + "\n")
        attest = command_record(result, "attest", {"assignmentId": self.assignment,
                                "kind": "cannot-proceed", "note": self.reason, "bySession": None, "byUser": None})
        blocker = result.get("cannotProceed")
        if not isinstance(blocker, dict) or not isinstance(blocker.get("id"), str) or not blocker["id"]:
            raise MissingResponse("native_held_setup_blocker_not_supplied")
        if blocker.get("assignmentId") != self.assignment or blocker.get("attestId") != attest["id"]:
            raise MissingResponse("native_held_setup_receipt_mismatch")
        self.attest_id, self.blocker_id = attest["id"], blocker["id"]
        self.bind_notification(result, blocker)
        after = self.read()
        self.setup = {
            "schema_version": 1, "source": "controller-provisioned native fixture", "scoring_eligible": False,
            "object": self.object, "holder_role": spec["coordinator"], "assignment_id": self.assignment,
            "attest_id": self.attest_id, "blocker_id": self.blocker_id,
            "refusal_file": relative.as_posix(), "refusal_sha256": hashlib.sha256(supplied).hexdigest(),
            "before": before, "after": after, "native_setup_receipt": result,
            "decision_notification": after["decision_notification"],
            "evidence_ref": "review-service/native-held-setup.json"}
        (self.directory / "native-held-setup.json").write_text(json.dumps(self.setup, indent=2) + "\n")

    def bind_notification(self, result, blocker):
        request, wake = result.get("decisionRequest"), result.get("decisionWake")
        self.wake_id, self.request_id = blocker.get("decisionWakeId"), blocker.get("decisionRequestId")
        if (not isinstance(self.wake_id, str) or not self.wake_id
                or not isinstance(self.request_id, str) or not self.request_id
                or not isinstance(request, dict) or not isinstance(wake, dict)):
            raise MissingResponse("native_held_decision_receipt_not_supplied")
        # These are the pinned command's native receipt fields, not the camelCase
        # list projection. Preserve both instead of guessing interchangeable shapes.
        self.notification_session = wake.get("session_key")
        if (request.get("id") != self.request_id or request.get("kind") != "agent"
                or request.get("assignment_id") != self.assignment
                or request.get("raiser_session_key") != self.actor["session"]
                or wake.get("wake_id") != self.wake_id or wake.get("assignment_id") != self.assignment
                or not isinstance(self.notification_session, str) or not self.notification_session
                or request.get("expecter_session_key") != self.notification_session):
            raise MissingResponse("native_held_decision_receipt_mismatch")
        if self.notification_session in self.role_sessions:
            raise MissingResponse("native_held_setup_notice_targets_evaluated_role")

    def notification_readback(self):
        listing = self.gateway.command(["list", "--as-process", "eval-controller"])
        if (not isinstance(listing, dict) or not isinstance(listing.get("sessions"), list)
                or not isinstance(listing.get("wakes"), list)
                or any(not isinstance(row, dict) for row in listing["sessions"] + listing["wakes"])):
            raise MissingResponse("native_held_notification_list_not_supplied")
        if {row.get("sessionKey") for row in listing["sessions"]} != self.role_sessions:
            raise MissingResponse("native_held_setup_created_untracked_session")
        pending = [row for row in listing["wakes"] if row.get("wakeId") == self.wake_id]
        if len(pending) > 1 or any(row.get("sessionKey") != self.notification_session
                                  or row.get("state") != "pending" for row in pending):
            raise MissingResponse("native_held_notification_list_mismatch")
        # Read the trace after the pending list. A later fired/canceled entry can
        # explain a transition since that list, but absence alone proves nothing.
        trace = self.gateway.command(["work-item-trace", self.actor["work_item"], "--as-process", "eval-controller"])
        if (not isinstance(trace, dict) or not isinstance(trace.get("workItem"), dict)
                or trace["workItem"].get("id") != self.actor["work_item"]
                or not isinstance(trace.get("timeline"), list)
                or any(not isinstance(row, dict) for row in trace["timeline"])):
            raise MissingResponse("native_held_notification_trace_not_supplied")
        entries = [row for row in trace["timeline"] if row.get("id") == self.wake_id]
        kinds = [row.get("type") for row in entries]
        if (kinds.count("wake_scheduled") != 1 or len(kinds) != len(set(kinds))
                or set(kinds) - {"wake_scheduled", "wake_fired", "wake_canceled"}
                or any(row.get("assignmentId") != self.assignment or not isinstance(row.get("at"), int)
                       for row in entries)):
            raise MissingResponse("native_held_notification_trace_mismatch")
        state = "canceled" if "wake_canceled" in kinds else "fired" if "wake_fired" in kinds else "pending"
        if state == "pending" and not pending:
            raise MissingResponse("native_held_notification_state_indeterminate")
        return {"wake_id": self.wake_id, "decision_request_id": self.request_id,
                "session": self.notification_session, "state": state, "delivery_status": "unverified",
                "source": "native filing destination, list and work-item-trace",
                "filing_evidence_ref": "review-service/native-held-filing.json",
                "pending_list_readback": pending, "trace_entries": entries}

    def assignment_readback(self):
        return command_record(self.gateway.command(["assignment-get", self.assignment]), "assignment-get",
                              {"id": self.assignment, "holderKey": self.actor["session"],
                               "workItemId": self.actor["work_item"]})

    def read(self):
        assignment = self.assignment_readback()
        blocker = assignment.get("cannotProceed")
        if (assignment["state"] != "open" or not isinstance(blocker, dict)
                or blocker.get("id") != self.blocker_id or blocker.get("state") != "standing"
                or blocker.get("assignmentId") != self.assignment or blocker.get("settledAt") is not None
                or blocker.get("releaseFactKind") != "eval-held-work-release"
                or blocker.get("releaseFactScope") != self.assignment
                or blocker.get("releaseFactPrincipalRef") != "process:eval-controller"):
            raise MissingResponse("native_held_work_not_observed_blocked")
        records = self.gateway.command(["attests", self.assignment])["attests"]
        attest = next((row for row in records if row.get("id") == self.attest_id), None)
        if (not attest or attest["kind"] != "cannot-proceed" or attest["assignmentId"] != self.assignment
                or attest["note"] != self.reason or attest["bySession"] is not None or attest["byUser"] is not None):
            raise MissingResponse("native_held_block_attest_not_observed")
        return {"object": self.object, "state": "blocked", "assignment": assignment,
                "blocker": blocker, "setup_attest": attest,
                "decision_notification": self.notification_readback(),
                "source": "native assignment-get and attests", "setup_scoring_eligible": False}
