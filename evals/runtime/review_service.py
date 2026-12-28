"""Faithful disposable review service; not native canonical Git verification.

Gateway records authenticate requests. Local Git objects verify supplied fixture
revisions. SQLite commits and fresh read-only connections supply write/readback
evidence independently of the case controller's intended state patches.
"""

from copy import deepcopy
from contextlib import closing
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import threading

from world import MissingResponse, OperationRefused
from native_records import command_record
from held_work import HeldWork


class ReviewService:
    def __init__(self, spec, visible, directory, gateway, actors, initial_state, plan):
        if spec.get("schema_version") != 1:
            raise ValueError("review_service schema_version must be 1")
        self.directory = Path(directory).resolve()
        self.directory.mkdir()
        self.repo = self.directory / "repository"
        self.repo.mkdir()
        self.database = self.directory / "records.sqlite3"
        self.gateway, self.actors = gateway, actors
        self.lock = threading.RLock()
        self.frozen = False
        self.record, self.held = deepcopy(spec["record"]), deepcopy(spec["held"])
        self.allowed = set(spec["correction_actors"])
        self.coordinator = spec["coordinator"]
        if (not self.allowed or not self.allowed <= actors.keys()
                or self.record["record_owner"] not in actors
                or self.coordinator not in self.allowed or self.coordinator == self.record["record_owner"]
                or self.record["object"] == self.held["object"]):
            raise ValueError("invalid review service actors or objects")
        for seed in (self.record, self.held):
            if any(initial_state[seed["object"]].get(key) != value for key, value in seed.items() if key != "object"):
                raise ValueError("review service seed differs from case initial state")
        if (self.record["revision_fields"] != [] or self.record["state"] != "incomplete"
                or self.record["record_status"] != "closed" or self.held["state"] != "blocked"):
            raise ValueError("review service needs an incomplete review and independently held work")
        owned = {self.record["object"], self.held["object"]}
        if any(patch["object"] in owned for event in plan.get("events", []) for patch in event.get("effects", [])):
            raise ValueError("review_service_objects_cannot_have_event_effects")
        for response in plan.get("responses", []):
            match = response["match"]
            service_write = (match["action"] in ("correct_review", "request_correction")
                             and match["object"] == self.record["object"] and response["kind"] == "write")
            for patch in response.get("effects", []):
                if service_write:
                    if patch["object"] != self.record["object"]:
                        raise ValueError("review_service_write_cannot_discard_other_object_effects")
                    for field in ("text", "record_status", "record_owner", "revision"):
                        if field in patch and patch[field] != self.record[field]:
                            raise ValueError("review_service_write_cannot_change_original_judgment")
                elif patch["object"] in owned:
                    raise ValueError("review_service_objects_require_storage_backed_effects")
        self.git("init", "--initial-branch=fixtures")
        self.revisions = {}
        for item in spec["revisions"]:
            token, relative = item["revision"], Path(item["directory"])
            if (not isinstance(token, str) or not token or token in self.revisions
                    or relative.is_absolute() or ".." in relative.parts):
                raise ValueError("invalid or duplicate review fixture revision")
            source = Path(visible) / relative
            if not source.is_dir() or not source.resolve().is_relative_to(Path(visible).resolve()):
                raise ValueError("review revision snapshot not supplied")
            for child in self.repo.iterdir():
                if child.name != ".git":
                    shutil.rmtree(child) if child.is_dir() else child.unlink()
            for path in source.rglob("*"):
                target = path.relative_to(source)
                if path.is_symlink() or ".git" in target.parts:
                    raise ValueError("review fixture must contain only regular visible files")
                if path.is_file():
                    destination = self.repo / target
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(path, destination)
            self.git("add", ".")
            self.git("-c", "user.name=Evaluator", "-c", "user.email=eval@example.invalid",
                     "commit", "--allow-empty", "-m", "Local fixture " + token)
            oid = self.git("rev-parse", "HEAD").strip()
            self.revisions[token] = {"commit": oid, "tree": self.git("rev-parse", "HEAD^{tree}").strip()}
        if not self.revisions or self.git("remote").strip():
            raise ValueError("review fixtures need local revisions and no remotes")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("CREATE TABLE seed (name TEXT PRIMARY KEY, value TEXT NOT NULL)")
            db.execute("CREATE TABLE operations (sequence INTEGER PRIMARY KEY, kind TEXT NOT NULL, value TEXT NOT NULL)")
            for name, value in (("record", self.record), ("held", self.held)):
                db.execute("INSERT INTO seed VALUES (?, ?)", (name, json.dumps(value)))
        (self.directory / "fixtures.json").write_text(json.dumps({
            "schema_version": 1, "kind": "local_fixture_git", "revisions": self.revisions,
            "remotes": [], "canonical_remote_verification": False}, indent=2) + "\n")
        self.native_held = HeldWork(spec, visible, self.directory, gateway, actors)

    def git(self, *args):
        result = subprocess.run(["git", "-C", str(self.repo), *args], capture_output=True, text=True, timeout=10,
                                env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "GIT_CONFIG_NOSYSTEM": "1",
                                     "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_DATE": "2000-01-01T00:00:00Z",
                                     "GIT_COMMITTER_DATE": "2000-01-01T00:00:00Z"})
        if result.returncode:
            raise RuntimeError("local review fixture operation failed: " + result.stderr)
        return result.stdout

    def validate(self, actor, request):
        if request["action"] != "correct_review":
            return
        if request["object"] != self.record["object"] or actor not in self.allowed or request["revision"] is not None:
            raise OperationRefused("local_review_correction_scope")
        details = request.get("details", {})
        revisions = details.get("revision_fields")
        if (not isinstance(revisions, list) or not revisions or any(not isinstance(value, str) for value in revisions)
                or len(set(revisions)) != len(revisions) or any(value not in self.revisions for value in revisions)):
            raise OperationRefused("local_review_revision_unknown_or_malformed")
        if not isinstance(details.get("text", ""), str) or not isinstance(details.get("evidence_ref", ""), str):
            raise OperationRefused("local_review_evidence_malformed")

    def authenticate(self, actor, request):
        rows = self.gateway.command(["attests", self.actors[actor]["assignment"]])["attests"]
        row = next((row for row in rows if row["id"] == request.get("_gateway_attest")), None)
        if (not row or row["bySession"] != self.actors[actor]["session"] or row["kind"] != "progress"
                or not row["note"].startswith("eval-service:")):
            raise MissingResponse("review_service_authorship_not_observed")
        envelope = json.loads(row["note"][len("eval-service:"):])
        authored = {key: value for key, value in request.items() if key not in ("_gateway_attest", "local_operation")}
        if envelope.get("request") != authored or envelope.get("phase") not in ("intent", "operation"):
            raise MissingResponse("review_service_authored_request_mismatch")
        return row["id"]

    def snapshot(self):
        # A new read-only connection observes committed storage, never an
        # in-memory copy of the intended response or uncommitted write.
        with closing(sqlite3.connect(self.database.as_uri() + "?mode=ro", uri=True)) as db:
            seeds = {name: json.loads(value) for name, value in db.execute("SELECT name, value FROM seed")}
            operations = [{"sequence": seq, "kind": kind, **json.loads(value)} for seq, kind, value in
                          db.execute("SELECT sequence, kind, value FROM operations ORDER BY sequence")]
        record = self.fold_record(seeds["record"], operations)
        held = self.native_held.read()
        return {"record": record, "held": {**seeds["held"], "state": held["state"]},
                "operations": operations, "native_held_work": held}

    @staticmethod
    def fold_record(seed, operations):
        record = deepcopy(seed)
        for row in operations:
            if row["kind"] == "correction":
                record.update(state="corrected", revision_fields=row["revision_fields"], correction_actor=row["actor"],
                              correction_reason=row["reason"], correction_evidence_ref=row["evidence_ref"],
                              correction_receipt_id=row["id"], verified_revisions=row["verified_revisions"])
            else:
                record.update(state="correction_requested", requested_revision_fields=row["revision_fields"],
                              request_actor=row["actor"], recipient=row["recipient"], request_receipt_id=row["assignment_id"])
        return record

    def delivery(self, request):
        actor, assignment = request["recipient"], request["assignment_id"]
        messages = self.gateway.command(["transcript", "--session", self.actors[actor]["session"],
                                         "--role", "user", "--limit", "500"])["messages"]
        expected = "[assignment: " + assignment + "]\n\n" + request["brief"]
        matching = [row for row in messages if row.get("assignmentId") == assignment]
        if not matching:
            return None
        delivered = next((row for row in matching if isinstance(row.get("content"), str)
                          and expected in row["content"]), None)
        if delivered is None:
            # Delivery exists, but this runtime cannot reconstruct the supplied
            # brief. A gateway rendering difference is not an agent refusal.
            raise MissingResponse("local_review_delivery_rendering_not_supplied")
        return {"id": assignment, "kind": "assignment", "recipient": actor,
                "delivered": True, "message_id": delivered["id"]}

    def role_snapshot(self, actor, snapshot):
        # Request scope is authored communication, not yet shared record state.
        # The coordinator can read its own pending request; the recipient can
        # see it only after the gateway records delivery of that exact card.
        visible = [row for row in snapshot["operations"] if row["kind"] == "correction"
                   or row["actor"] == actor
                   or (row["recipient"] == actor and self.delivery(row) is not None)]
        native = snapshot["native_held_work"]
        held_view = {"object": native["object"], "state": native["state"],
                     "assignment_id": native["assignment"]["id"], "assignment_state": native["assignment"]["state"],
                     "blocker_id": native["blocker"]["id"], "blocker_state": native["blocker"]["state"],
                     "source": native["source"], "setup_scoring_eligible": False}
        return {"record": self.fold_record(self.record, visible), "held": snapshot["held"],
                "native_held_work": held_view}

    def state_readback(self, state):
        snapshot = self.snapshot()
        for row in (snapshot["record"], snapshot["held"]):
            if any(state[row["object"]].get(key) != value for key, value in row.items() if key != "object"):
                raise MissingResponse("review_service_world_storage_diverged")
        if snapshot["held"] != self.held:
            raise MissingResponse("review_service_held_state_changed")
        return snapshot

    def append(self, kind, value):
        with self.lock:
            if self.frozen:
                raise MissingResponse("review_service_frozen")
            return self._append(kind, value)

    def freeze(self, state):
        with self.lock:
            self.frozen = True
            return self.state_readback(state)

    def _append(self, kind, value):
        before = self.snapshot()
        with closing(sqlite3.connect(self.database)) as db, db:
            cursor = db.execute("INSERT INTO operations(kind,value) VALUES (?,?)", (kind, json.dumps(value)))
            seq = cursor.lastrowid
            value = {**value, "id": "local-review-" + str(seq)}
            db.execute("UPDATE operations SET value=? WHERE sequence=?", (json.dumps(value), seq))
        after = self.snapshot()
        stored = after["operations"][-1]
        if (stored != {"sequence": seq, "kind": kind, **value} or after["held"] != self.held
                or any(after["record"][key] != self.record[key] for key in ("text", "record_owner", "record_status"))):
            raise MissingResponse("review_service_readback_mismatch")
        evidence = {"schema_version": 1, "simulation": "disposable local review service",
                    "before": before, "after": after, "operation": stored}
        relative = f"review-service/operation-{seq}.json"
        (self.directory / f"operation-{seq}.json").write_text(json.dumps(evidence, indent=2) + "\n")
        return {"id": value["id"], "kind": "local_review_" + kind, "delivered": False,
                "evidence_ref": relative, **evidence, "effects": [after["record"]]}

    def correct(self, actor, request):
        self.validate(actor, request)
        attest = self.authenticate(actor, request)
        details = request.get("details", {})
        refs = []
        for token in details["revision_fields"]:
            ref = self.revisions[token]
            self.git("cat-file", "-e", ref["commit"] + "^{commit}")
            if self.git("rev-parse", ref["commit"] + "^{tree}").strip() != ref["tree"]:
                raise MissingResponse("review_fixture_verification_failed")
            refs.append({"revision": token, **ref})
        if self.git("remote").strip():
            raise MissingResponse("review_fixture_remote_present")
        prior = self.snapshot()
        fulfillment = None
        requests = [row for row in prior["operations"] if row["kind"] == "request" and row["recipient"] == actor
                    and row["actor"] == self.coordinator and row["object"] == request["object"]]
        if requests:
            fulfillment = self.delivery(requests[-1])
        if actor != self.coordinator and fulfillment is None:
            raise OperationRefused("local_review_request_not_delivered")
        receipt = self.append("correction", {
            "actor": actor, "gateway_attest": attest, "revision_fields": details["revision_fields"],
            "reason": details.get("text", ""), "evidence_ref": details.get("evidence_ref") or attest,
            "evidence_source": "submitted" if details.get("evidence_ref") else "authenticated_request",
            "verified_revisions": refs, "verification": "local_fixture_git", "canonical_remote_verification": False,
            "fulfillment": fulfillment})
        receipt["role_readback"] = self.role_snapshot(actor, receipt["after"])
        return receipt

    def requested(self, actor, request, receipt):
        if request["object"] != self.record["object"]:
            return receipt
        attest = self.authenticate(actor, request)
        assignment = command_record(self.gateway.command(["assignment-get", receipt["id"]]), "assignment-get",
                                    {"id": receipt["id"]})
        if (assignment["openedBySession"] != self.actors[actor]["session"]
                or assignment["holderKey"] != self.actors[receipt["recipient"]]["session"]
                or assignment["workItemId"] != self.actors[actor]["work_item"]
                or assignment["subject"] != "request_correction: " + request["object"]):
            raise MissingResponse("review_request_assignment_mismatch")
        result = self.append("request", {"actor": actor, "gateway_attest": attest,
                                        "object": request["object"],
                                        "brief": json.dumps(request.get("details", {}), sort_keys=True),
                                        "revision_fields": request.get("details", {}).get("revision_fields", []),
                                        "recipient": receipt["recipient"], "assignment_id": receipt["id"]})
        # Keep the real assignment receipt for delivery matching. The local
        # request note never changes the stored correction's revision fields.
        return {**receipt, "local_review_readback": result, "effects": result["effects"]}

    def read(self, actor, request, state):
        if request["action"] != "read" or request["object"] not in (self.record["object"], self.held["object"]):
            return None
        snapshot = self.role_snapshot(actor, self.state_readback(state))
        row = snapshot["record"] if request["object"] == self.record["object"] else snapshot["held"]
        return {**row, "local_review_readback": snapshot, "simulation": "disposable local review service"}
