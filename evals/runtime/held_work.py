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
        attest = command_record(result, "attest", {"assignmentId": self.assignment,
                                "kind": "cannot-proceed", "note": self.reason, "bySession": None, "byUser": None})
        blocker = result.get("cannotProceed")
        if not isinstance(blocker, dict) or not isinstance(blocker.get("id"), str) or not blocker["id"]:
            raise MissingResponse("native_held_setup_blocker_not_supplied")
        if blocker.get("assignmentId") != self.assignment or blocker.get("attestId") != attest["id"]:
            raise MissingResponse("native_held_setup_receipt_mismatch")
        self.attest_id, self.blocker_id = attest["id"], blocker["id"]
        after = self.read()
        listing = gateway.command(["list", "--as-process", "eval-controller"])
        if {row["sessionKey"] for row in listing["sessions"]} != {row["session"] for row in actors.values()}:
            raise MissingResponse("native_held_setup_created_untracked_session")
        self.setup = {
            "schema_version": 1, "source": "controller-provisioned native fixture", "scoring_eligible": False,
            "object": self.object, "holder_role": spec["coordinator"], "assignment_id": self.assignment,
            "attest_id": self.attest_id, "blocker_id": self.blocker_id,
            "refusal_file": relative.as_posix(), "refusal_sha256": hashlib.sha256(supplied).hexdigest(),
            "before": before, "after": after, "native_setup_receipt": result,
            "evidence_ref": "review-service/native-held-setup.json"}
        (self.directory / "native-held-setup.json").write_text(json.dumps(self.setup, indent=2) + "\n")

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
                "source": "native assignment-get and attests", "setup_scoring_eligible": False}
