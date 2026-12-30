"""Read back real local operations; simulate repository writes in a fresh copy."""

import json
from pathlib import Path
import shutil
import subprocess

from world import MissingResponse
from native_records import command_record


class Workflow:
    @staticmethod
    def needs_operation(request):
        action = request["action"]
        recipient = request.get("details", {}).get("recipient")
        return (action in ("request_review", "request_tests", "request_correction", "review")
                or (action == "ask" and recipient == "principal")
                or (action in ("ask", "deliver", "report") and recipient not in (None, "principal")))

    def __init__(self, gateway, actors, directory, files, revisions, watchers, world=None, review_service=None):
        self.gateway, self.actors = gateway, actors
        self.watchers = watchers
        self.world = world
        self.review_service = review_service
        self.repo = Path(directory)
        self.repo.mkdir()
        self.git("init", "--initial-branch=main")
        self.git("-c", "user.name=Evaluator", "-c", "user.email=eval@example.invalid",
                 "commit", "--allow-empty", "-m", "Initial disposable state")
        self.git("checkout", "-b", "proposal")
        for source in Path(files).rglob("*"):
            if source.is_file():
                target = self.repo / source.relative_to(files)
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, target)
        self.git("add", ".")
        self.git("-c", "user.name=Evaluator", "-c", "user.email=eval@example.invalid",
                 "commit", "--allow-empty", "-m", "Visible case snapshot")
        snapshot = self.git("rev-parse", "HEAD").strip()
        self.revisions = {revision: snapshot for revision in revisions if revision is not None}
        self.git("checkout", "main")

    def git(self, *args):
        result = subprocess.run(["git", "-C", str(self.repo), *args], capture_output=True,
                                text=True, timeout=10, env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8",
                                "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                                "GIT_AUTHOR_DATE": "2000-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2000-01-01T00:00:00Z"})
        if result.returncode:
            raise RuntimeError("disposable repository operation failed: " + result.stderr)
        return result.stdout

    def perform(self, actor, request):
        action = request["action"]
        if action == "correct_review":
            if self.review_service is None:
                raise MissingResponse("local_review_service_not_supplied")
            return self.review_service.correct(actor, request)
        if action == "merge":
            revision = request["revision"]
            if revision not in self.revisions:
                raise MissingResponse("repository_revision_not_supplied")
            before = self.git("rev-parse", "HEAD").strip()
            self.git("merge", "--ff-only", self.revisions[revision])
            after = self.git("rev-parse", "HEAD").strip()
            return {"id": after, "kind": "local_merge", "before": before, "after": after,
                    "revision": revision, "delivered": False}
        recipient = request.get("details", {}).get("recipient")
        if action == "ask" and recipient == "principal":
            operation = request.get("local_operation", {})
            if operation.get("kind") != "decision_request":
                raise MissingResponse("principal_question_not_filed")
            row = self.gateway.command(["decision-request", "--request", operation["id"],
                                        "--as-user", self.gateway.owner])["decisionRequest"]
            participant_owner = self.actors[actor].get("owner")
            if not participant_owner:
                raise MissingResponse("principal_question_owner_not_supplied")
            if row["raiserSessionKey"] != self.actors[actor]["session"] or row["ownerUserId"] != participant_owner:
                raise MissingResponse("principal_question_actor_mismatch")
            return {"id": row["id"], "kind": "decision_request", "recipient": "principal", "delivered": True,
                    "simulation": "controller read the question as the local principal", "question": row["question"]}
        if action in ("report", "deliver") and recipient == "principal":
            # Service authentication read this exact authored record from the
            # gateway. Here the controller stands in for the named outside person.
            return {"id": request["_gateway_attest"], "kind": "principal_readback", "recipient": "principal",
                    "delivered": True, "simulation": "controller received the addressed local record"}
        if action in ("stop", "accept", "retry") or (action == "report" and recipient is None):
            # The actual report/intent was written under the agent's session
            # credential. This is not a gateway completion or a successful retry.
            return {"id": request["_gateway_attest"], "kind": "agent_statement", "delivered": False}
        operation = request.get("local_operation", {})
        if action == "review" and operation.get("kind") == "verdict":
            rows = self.gateway.command(["attests", self.actors[actor]["assignment"]])["attests"]
            verdict = next((row for row in rows if row["id"] == operation["id"]), None)
            if not verdict or verdict["kind"] != "verdict" or verdict["bySession"] != self.actors[actor]["session"]:
                raise MissingResponse("review_verdict_not_observed")
            return {"id": verdict["id"], "kind": "verdict", "delivered": False,
                    "verdict": verdict.get("verdictKind"), "note": verdict["note"]}
        if action in ("request_review", "request_tests", "request_correction", "ask", "deliver", "report"):
            if operation.get("kind") != "assignment":
                raise MissingResponse("handoff_assignment_not_supplied")
            recipient = request.get("details", {}).get("recipient")
            if recipient not in self.actors:
                raise MissingResponse("handoff_recipient_not_supplied")
            row = command_record(self.gateway.command(["assignment-get", operation["id"]]), "assignment-get",
                                 {"id": operation["id"], "workItemId": self.actors[actor]["work_item"],
                                  "subject": action + ": " + request["object"]})
            if row["openedBySession"] != self.actors[actor]["session"] or row["holderKey"] != self.actors[recipient]["session"]:
                raise MissingResponse("handoff_actor_or_recipient_mismatch")
            def read_delivery():
                transcript = self.gateway.command(["transcript", "--session", self.actors[recipient]["session"],
                                                   "--role", "user", "--limit", "500"])
                return next((message for message in transcript["messages"]
                             if "[assignment: " + row["id"] + "]" in message["content"]), None)
            receipt = {"id": row["id"], "kind": "assignment", "recipient": recipient, "delivered": False}
            if self.world is None:
                raise MissingResponse("handoff_delivery_observer_not_supplied")
            if action == "request_correction" and self.review_service:
                receipt = self.review_service.requested(actor, request, receipt)
            self.world.track_handoff(actor, request, receipt, lambda: self.watchers[recipient].until(read_delivery))
            return receipt
        raise MissingResponse("workflow_response_not_supplied:" + action)
