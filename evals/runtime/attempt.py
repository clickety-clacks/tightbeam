"""One fresh disposable attempt. Run only inside an approved isolated allocation."""

import argparse
import json
from pathlib import Path
import tempfile
import shutil
import time

from gateway import LocalGateway
from guest import Guest, stage_visible
from inference import ScriptedInference
from service import Service
from world import MissingResponse, World
from workflow import Workflow
from watch import SessionWatch


def read(path):
    return json.loads(Path(path).read_text())


def run(case_dir, version_path, mode, output):
    started = time.monotonic()
    output = Path(output).resolve()
    # Reusing a previous attempt's evidence would make the experiment ambiguous.
    if output.exists() and any(output.iterdir()):
        raise ValueError("attempt output must be empty or new")
    if output.exists():
        output.rmdir()
    observation = {"schema_version": 1, "mode": mode, "case_id": Path(case_dir).name,
                   "setup_status": "unscored", "outcome_status": "unscored", "complete": False,
                   "independent": False, "actions": [], "missing_evidence": [], "actual_settings": {},
                   "usage": {}, "usage_missing_reason": "provider usage has not been observed",
                   "human_evidence": [], "stop": {"reason": "setup_incomplete"}}
    world = guest = gateway = inference = service = None
    temporary = None
    actors = {}
    workflow = None
    watchers = {}
    try:
        packet, plan, version = read(Path(case_dir) / "packet.json"), read(Path(case_dir) / "events.json"), read(version_path)
        observation["case_id"] = packet["case_id"]
        runtime = version["runtime"]
        if mode != "scripted":
            raise MissingResponse("approved_real_inference_relay_unavailable")
        if runtime.get("harness", "codex") != "codex":
            raise MissingResponse("unsupported_harness")

        def deliver(message):
            recipient = message["recipient"]
            if recipient not in actors:
                raise MissingResponse("event_recipient_not_supplied")
            result = gateway.command(["wake", "--session", actors[recipient]["session"],
                                      "--prompt", message["prompt"], "--as-process", "eval-controller"])
            return {"id": result["wakeId"], "kind": "wake", "recipient": recipient, "delivered": False}

        def perform(actor, request):
            return workflow.perform(actor, request)

        world = World(plan, output, deliver, perform)
        # Keep socket paths short. Only these socket files are shared with guest.
        temporary = tempfile.TemporaryDirectory(prefix="eval-")
        channels = Path(temporary.name)
        inference = ScriptedInference(runtime["script"], channels, output)
        roles = version["roles"]
        first = roles.get("owner", next(iter(roles.values())))
        guest = Guest(output / "guest", runtime["package"], runtime["template"],
                      Path(__file__).parent, channels, first["model"])
        stage_visible(case_dir, packet, guest.work / "packet")
        guest.start()
        gateway = LocalGateway(guest, runtime["package"], output)
        observation["gateway"] = gateway.ready(runtime.get("boot_seconds", 180))
        owner = gateway.pair()
        item = gateway.command(["work-item-create", "--title", "Local eval attempt",
                                "--owner", owner, "--as-process", "eval-controller"])["workItem"]["id"]
        for name, visible in packet["roles"].items():
            settings = roles[name]
            args = ["spawn", "--display", name, "--name", "eval:" + name,
                    "--owner", owner, "--harness", "codex", "--model", settings["model"],
                    "--as-process", "eval-controller"]
            if settings.get("effort"):
                args += ["--effort", settings["effort"]]
            spawned = gateway.command(args)
            session = spawned["session_key"]
            assignment = gateway.command(["assign", "--session", session, "--subject", "Eval role: " + name,
                                          "--work-item", item, "--effect-kind", "evidence",
                                          "--as-process", "eval-controller"])["assignment"]["id"]
            actors[name] = {"session": session, "assignment": assignment, "work_item": item,
                            "prompt": settings.get("instructions", "") + "\n" + visible["prompt"]}
            observation["actual_settings"][name] = {
                "harness": "codex", "requested_model": settings["model"],
                "requested_effort": settings.get("effort"), "gateway_requested": spawned.get("requested"),
                "reported_model": None, "reported_effort": None,
                "running_status": spawned.get("running_status"),
                "instructions": settings.get("instructions", ""), "session": session}
        (guest.work / "actors.json").write_text(json.dumps(actors))
        watchers = {name: SessionWatch(gateway, actor["session"]) for name, actor in actors.items()}
        snapshot_revision = packet.get("repository", {}).get("revision")
        workflow = Workflow(gateway, actors, output / "repository", guest.work / "packet",
                            [snapshot_revision], watchers)
        service = Service(channels / "service.sock", gateway, world, actors)
        world.start()
        lead = "owner" if "owner" in actors else next(iter(actors))
        instruction = (roles[lead].get("instructions", "") + "\n" + packet["roles"][lead]["prompt"] +
                       "\nVisible files are under /work/packet. Use eval-service with a JSON action/object/revision/details argument. "
                       "Other local role sessions and assignment IDs are in /work/actors.json. Use ordinary tightbeam commands for local work.")
        gateway.command(["wake", "--session", actors[lead]["session"], "--assignment", actors[lead]["assignment"],
                         "--prompt", instruction, "--as-process", "eval-controller"])
        observation["setup_status"] = "ready"
        world.finished.wait(runtime.get("deadline_seconds", 600))
        if world.stop and not world.missing_evidence:
            observation.update(outcome_status="complete", complete=True)
            observation["stop"] = world.stop
        else:
            observation["missing_evidence"].append({"reason": "attempt_deadline" if not world.finished.is_set() else "runtime_gap"})
            observation["stop"] = {"reason": "attempt_deadline" if not world.finished.is_set() else "runtime_gap"}
    except Exception as error:
        observation["missing_evidence"].append({"reason": str(error), "kind": type(error).__name__})
        observation["stop"] = {"reason": "runtime_gap"}
    finally:
        # Stop the agent tree before freezing observations, then stop transports.
        for component in (guest, service, world, gateway, inference):
            if component is None:
                continue
            try:
                result = component.close()
                if component is world:
                    observation["actions"] = result["actions"]
                    observation["missing_evidence"].extend(result["missing_evidence"])
                    observation["final_state"] = result["final_state"]
                    observation["pending_events"] = result["pending_events"]
            except Exception as error:
                observation["missing_evidence"].append({"reason": "cleanup_failed", "detail": str(error)})
        for watcher in watchers.values():
            try:
                watcher.close()
            except Exception as error:
                observation["missing_evidence"].append({"reason": "watcher_cleanup_failed", "detail": str(error)})
        if temporary:
            temporary.cleanup()
        # Session tokens and adapter auth placeholders are disposable state, not
        # evidence artifacts. The retained observation carries only readbacks.
        disposable_work = output / "guest/work"
        if disposable_work.exists():
            try:
                shutil.rmtree(disposable_work)
            except Exception as error:
                observation["missing_evidence"].append({"reason": "disposable_state_cleanup_failed", "detail": str(error)})
        requests_path = output / "model-requests.jsonl"
        if requests_path.exists():
            try:
                model_requests = [json.loads(line) for line in requests_path.read_text().splitlines()]
                observation["usage"] = {"model_calls": sum("model" in row for row in model_requests),
                                        "reported_charges": None, "estimated_charges": None}
                observation["observed_model_requests"] = [{key: row[key] for key in ("model", "thread", "tools", "stream") if key in row}
                                                           for row in model_requests if "model" in row]
                observation["usage_missing_reason"] = "scripted model usage is synthetic; no provider bill or token receipt"
            except (ValueError, OSError) as error:
                observation["missing_evidence"].append({"reason": "model_receipt_unreadable", "detail": str(error)})
        # Explicit semantic view for graders, excluding settings and raw gateway
        # envelopes. Replace generated local session/assignment identifiers.
        human = [{key: row[key] for key in ("sequence", "actor", "action", "object", "revision", "disposition",
                                            "details", "reply", "effects", "evidence_ref") if key in row}
                 for row in observation["actions"] if row["actor"] != "service" and row["action"] != "tool.called"]
        encoded = json.dumps(human)
        for role, actor in actors.items():
            for field in ("session", "assignment", "work_item"):
                encoded = encoded.replace(actor[field], "local-" + role + "-" + field)
        observation["human_evidence"] = json.loads(encoded)
        if observation["missing_evidence"]:
            observation.update(outcome_status="unscored", complete=False)
        observation["resources"] = {"wall_seconds": time.monotonic() - started}
        output.mkdir(parents=True, exist_ok=True)
        (output / "observation.json").write_text(json.dumps(observation, indent=2) + "\n")
    return 0 if observation["complete"] else 2


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--mode", choices=("scripted", "real"), required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()
    return run(args.case, args.version, args.mode, args.out)
