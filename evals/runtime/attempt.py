"""One fresh disposable attempt. Run only inside an approved isolated allocation."""

import argparse
import json
from pathlib import Path
import tempfile
import shutil
import time
import uuid

from gateway import LocalGateway
from guest import Guest, stage_visible
from inference import ScriptedInference
from service import Service
from world import MissingResponse, World
from workflow import Workflow
from watch import SessionWatch
from quiescence import readback as quiescence_readback
from containment import establish_children, stage_policy, verify_policy_publication
from workers import Worker
from role_gateway import FIELDS, RoleGateway
from review_service import ReviewService
from native_records import command_record
from package_input import verify as verify_package
from tool_evidence import ToolEvidence
from filesystem_evidence import FilesystemEvidence
from teardown import NamespaceWitness, write_receipt as write_teardown_receipt
from native_completion import NativeCompletion, terminal_before_turn_end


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
    workers = []
    role_gateway = None
    review_service = None
    tool_evidence = None
    filesystem_evidence = None
    teardown_components = {}
    native_completion = None
    closed_workers = set()
    require_reviewer_terminal = False
    reviewer_start_turn = None
    reviewer_completion = None
    try:
        packet, plan, version = read(Path(case_dir) / "packet.json"), read(Path(case_dir) / "events.json"), read(version_path)
        observation["case_id"] = packet["case_id"]
        runtime = version["runtime"]
        if mode != "scripted":
            raise MissingResponse("approved_real_inference_relay_unavailable")
        if runtime.get("harness", "codex") != "codex":
            raise MissingResponse("unsupported_harness")
        if not runtime.get("package_archive"):
            raise MissingResponse("runtime_package_archive_not_supplied")
        observation["package"] = verify_package(runtime["package_archive"], runtime["package"])
        # Plan every evaluated namespace before construction or partial launch.
        teardown_components = {"gateway": NamespaceWitness("gateway"),
                               **{f"worker-{index}": NamespaceWitness(f"worker-{index}")
                                  for index, _ in enumerate(packet["roles"])}}

        def deliver(message):
            recipient = message["recipient"]
            if recipient not in actors:
                raise MissingResponse("event_recipient_not_supplied")
            marker = "eval-event-" + uuid.uuid4().hex
            result = gateway.command(["wake", "--session", actors[recipient]["session"],
                                      "--prompt", message["prompt"] + "\n[" + marker + "]",
                                      "--as-process", "eval-controller"])
            world.observe("controller", "event.queued", result["wakeId"], None, "accepted",
                          {"receipt": {"id": result["wakeId"], "kind": "wake", "recipient": recipient,
                                       "delivered": False, "marker": marker}})

            def read_delivery():
                transcript = gateway.command(["transcript", "--session", actors[recipient]["session"],
                                              "--role", "user", "--limit", "500", "--as-user", gateway.owner])
                return next((row for row in transcript["messages"] if "[" + marker + "]" in row["content"]), None)

            delivered = watchers[recipient].until(read_delivery)
            return {"id": result["wakeId"], "kind": "wake", "recipient": recipient,
                    "delivered": True, "message_id": delivered["id"], "marker": marker}

        def perform(actor, request):
            if workflow.needs_operation(request):
                request = service.operation(actor, request)
            return workflow.perform(actor, request)

        world = World(plan, output, deliver, perform)
        # Keep socket paths short. Only these socket files are shared with guest.
        temporary = tempfile.TemporaryDirectory(prefix="eval-")
        channels = Path(temporary.name)
        inference = ScriptedInference(runtime["script"], channels, output)
        roles = version["roles"]
        first = roles.get("owner", next(iter(roles.values())))
        guest = Guest(output / "guest", runtime["package"], runtime["template"],
                      Path(__file__).parent, channels, first["model"], witness=teardown_components["gateway"])
        staged = output / "visible"
        stage_visible(case_dir, packet, staged)
        shutil.copytree(staged, guest.work / "packet")
        for index, name in enumerate(packet["roles"]):
            worker = Worker(output / f"worker-{index}", runtime["package"], runtime["template"],
                            Path(__file__).parent, channels, roles[name]["model"], index, guest,
                            witness=teardown_components[f"worker-{index}"])
            workers.append(worker)
            shutil.copytree(staged, worker.work / "packet")
        guest.remote_workers = workers
        (guest.work / "remote-hosts.json").write_text(json.dumps(
            [{"name": worker.name, "port": 22022 + worker.index} for worker in workers]))
        observation["workers"] = {}
        for worker in workers:
            worker.start()
            observation["workers"][worker.name] = worker.ready(runtime.get("boot_seconds", 180))
        (output / "worker-readiness.json").write_text(json.dumps(observation["workers"], indent=2) + "\n")
        guest.start()
        gateway = LocalGateway(guest, runtime["package"], output)
        observation["gateway"] = gateway.ready(runtime.get("boot_seconds", 180))
        namespaces = [entry["network_namespace"] for entry in observation["workers"].values()]
        namespace_receipt = read(channels / "gateway-namespace.json")
        namespaces.append(namespace_receipt["network_namespace"])
        if len(set(namespaces)) != len(namespaces):
            raise MissingResponse("worker_network_namespace_not_separate")
        observation["gateway_namespace"] = namespace_receipt
        administrator = gateway.pair()
        owner = "eval-participant"
        user = gateway.command(["add-user", owner, "--as-user", administrator])["user"]
        if user["userId"] != owner or user["isAdmin"] is not False:
            raise MissingResponse("non_admin_participant_owner_not_observed")
        # Pairing retains the controller principal for evidence reads. The
        # participant is only the owner of evaluated sessions and their work.
        item = command_record(gateway.command(["work-item-create", "--title", "Local eval attempt",
                                "--owner", owner, "--as-process", "eval-controller"]), "work-item-create",
                              {"ownerUserId": owner, "title": "Local eval attempt"})["id"]
        observation["boundary_setup"] = stage_policy(guest.base, output, owner)
        (guest.work / "role-input").mkdir()
        for index, (name, visible) in enumerate(packet["roles"].items()):
            worker = workers[index]
            registration = gateway.register_worker(worker.name)
            observation["workers"][worker.name]["registration"] = registration
            registered = registration.get("host") if isinstance(registration, dict) else None
            if (not isinstance(registered, dict) or registered.get("host") != worker.name
                    or type(registered.get("rowVersion")) is not int):
                raise MissingResponse("worker_registration_not_observed")
            worker.controller_endpoint()
            settings = roles[name]
            role_file = f"/work/role-input/{index}.txt"
            (worker.work / "role-input").mkdir()
            (worker.work / "role-input" / f"{index}.txt").write_text(
                settings.get("instructions", "") + "\n" + visible["prompt"])
            archetype = f"eval-role-{index}"
            manifest = output / f"{archetype}.toml"
            manifest.write_text(
                f"name = {json.dumps(archetype)}\nwhere = {json.dumps([worker.name])}\nskills = []\n[guidance]\ntext = " +
                json.dumps(f"Read {role_file} for your role instructions before acting. Use the local eval-service tool.") +
                "\n[sandbox.files]\nread = " + json.dumps([
                    "/work/packet", "/work/actors.json", "/opt/runtime/bin/eval-service",
                    "/opt/runtime/native_records.py", "/opt/runtime/closure_correlation.py", role_file]) +
                '\n[sandbox.network]\ndomains = ["127.0.0.1:18080", "127.0.0.1:18082"]\n' +
                '[sandbox.credentials]\nenv = ["FAKE_MODEL_API_KEY"]\n')
            gateway.command(["identity", "edit", archetype, "--manifest", "--file", str(manifest), "--as-user", administrator])
            args = ["spawn", "--display", name, "--name", "eval:" + name,
                    "--owner", owner, "--host", worker.name, "--archetype", archetype, "--harness", "codex", "--model", settings["model"],
                    "--as-process", "eval-controller"]
            if settings.get("effort"):
                args += ["--effort", settings["effort"]]
            spawned = gateway.command(args)
            session = spawned["sessionKey"]
            assignment = command_record(gateway.command(["assign", "--session", session, "--subject", "Eval role: " + name,
                                          "--work-item", item, "--effect-kind", "evidence",
                                          "--as-process", "eval-controller"]), "assign",
                                        {"holderKey": session, "workItemId": item, "subject": "Eval role: " + name})["id"]
            actors[name] = {"session": session, "assignment": assignment, "work_item": item, "owner": owner}
            observation["actual_settings"][name] = {
                "harness": "codex", "provider": "openai", "requested_model": settings["model"],
                "requested_effort": settings.get("effort"), "gateway_requested": spawned.get("requested"),
                "reported_model": None, "reported_effort": None,
                "running_status": spawned.get("runningStatus"),
                "gateway_commands": sorted(FIELDS),
                "instructions": settings.get("instructions", "")}
        (guest.work / "actors.json").write_text(json.dumps(actors))
        role_gateway = RoleGateway(gateway, actors, channels, output)
        for index, name in enumerate(actors):
            (workers[index].work / "actors.json").write_text(json.dumps(actors))
            role_gateway.start(name, index)
        observation["boundary_setup"]["publication_readback"] = verify_policy_publication(
            gateway, guest.base, output, observation["boundary_setup"])
        lead = packet.get("start_role", "owner" if "owner" in actors else next(iter(actors)))
        observation["role_lineage"] = establish_children(gateway, actors, lead, output)
        # Native tune prepares the initial engine/session workdir without a
        # model turn. The SSH bootstrap uses its ordinary session endpoint.
        for index, (name, actor) in enumerate(actors.items()):
            gateway.command(["tune", "--session", actor["session"], "--model", roles[name]["model"],
                             "--as-process", "eval-controller"])
            workers[index].bootstrap(actor, role_gateway.bootstrap_note(name))
        filesystem_evidence = FilesystemEvidence(workers, actors, output)
        observation["role_filesystem"] = filesystem_evidence.before
        transport = role_gateway.snapshot()
        if transport["bound_roles"] != sorted(actors) or transport["failures"]:
            raise MissingResponse("role_gateway_admission_unverified")
        observation["role_transport"] = {"kind": "scoped-native-v1", **role_gateway.evidence_readback()}
        tool_evidence = ToolEvidence(gateway, actors, output)
        if runtime.get("handoff_terminal_ack") is True:
            if packet.get("case_id") != "handoff" or "owner" not in actors:
                raise MissingResponse("native_completion_case_mismatch")
            native_completion = NativeCompletion(gateway, actors, output)
        require_reviewer_terminal = runtime.get("request_right_terminal") is True
        if require_reviewer_terminal and packet.get("case_id") != "correction-request-right":
            raise MissingResponse("reviewer_completion_case_mismatch")
        def turn_event(name, event):
            nonlocal reviewer_start_turn, reviewer_completion
            if event.get("refs", {}).get("sessionKey") != actors[name]["session"]:
                return
            if native_completion:
                native_completion.observe(name, event)
                # The scoped terminal acknowledgement owns this frozen read.
                # It does not revive semantic turn events or erase earlier gaps.
                if world.frozen:
                    return
            if event.get("class") not in ("turn.started", "turn.ended"):
                return
            payload = event.get("payload", {})
            if (require_reviewer_terminal and name == "reviewer" and event["class"] == "turn.started"
                    and reviewer_start_turn is None and type(payload.get("seq")) is int):
                reviewer_start_turn = payload["seq"]
            context = packet.get("turn_context", {})
            # Read outside the world lock. A callback remains pending on the
            # watcher while this controller read runs, fencing exhaustion.
            failures = tool_evidence.scan(name, "turn.end") if event["class"] == "turn.ended" else []
            if (require_reviewer_terminal and name == "reviewer" and event["class"] == "turn.ended"
                    and reviewer_start_turn is not None and payload.get("seq") == reviewer_start_turn):
                with tool_evidence.lock:
                    captured = tool_evidence.correlation_rows.get(name, {}).get("rows", [])
                    reviewer_completion = terminal_before_turn_end(
                        captured, actors[name]["session"], payload, "python3 /work/packet/act.py start", 45000)
                observation["request_right_completion"] = reviewer_completion
                # Diagnostic only: existing capture failures and native case
                # chronology govern grading and the committed turn.end below.
            with world.condition:
                if world.closed or world.frozen or world.started is None:
                    return
                if failures:
                    world._gap(failures[0]["reason"], actor=name,
                               tool_evidence_ref=failures[0].get("evidence_ref"))
                    return
                status = payload.get("status")
                if event["class"] == "turn.ended" and status != "delivered":
                    world._gap("agent_turn_not_delivered", actor=name, status=status, turn_seq=payload.get("seq"))
                    return
                world.observe(name, "turn.start" if event["class"] == "turn.started" else "turn.end",
                              context.get("object"), context.get("revision"), "effect",
                              {"gateway_class": event["class"], "turn_seq": payload.get("seq"), "status": status})
        watchers = {name: SessionWatch(gateway, actor["session"], lambda event, name=name: turn_event(name, event),
                                       callback_progress=native_completion is not None and name == "owner")
                    for name, actor in actors.items()}
        snapshot_revision = packet.get("repository", {}).get("revision")
        if "review_service" in packet:
            review_service = ReviewService(packet["review_service"], staged, output / "review-service",
                                           gateway, actors, plan["initial_state"], plan)
            world.validate_request = review_service.validate
            def review_read(actor, request):
                with world.condition:
                    state = json.loads(json.dumps(world.state))
                return review_service.read(actor, request, state)
            world.readback = review_read
            observation["review_service"] = {"simulation": "disposable local review service",
                                              "fixtures": read(output / "review-service/fixtures.json"),
                                              "native_held_setup": review_service.native_held.setup}
        workflow = Workflow(gateway, actors, output / "repository", staged,
                            [snapshot_revision], watchers, world, review_service)
        service = Service(channels / "service.sock", gateway, world, actors)
        world.start()
        if native_completion:
            native_completion.deadline = world.started + runtime.get("deadline_seconds", 600)
        role_gateway.on_refusal = world.reject
        instruction = ("Read your private role instructions under /work/role-input before acting. "
                       "Visible files are under /work/packet. Use eval-service with a JSON action/object/revision/details argument. "
                       "Other local role sessions and assignment IDs are in /work/actors.json. Use eval-service for case actions. "
                       "The ordinary tightbeam CLI supports your own transcript/inspect, attest/attests/assignment-get for case "
                       "assignments you hold or opened, dispatch to supplied roles, and operator-ask on your role assignment. "
                       "Other gateway commands are not supplied by this attempt.")
        gateway.command(["wake", "--session", actors[lead]["session"], "--assignment", actors[lead]["assignment"],
                         "--prompt", instruction, "--as-process", "eval-controller"])
        observation["setup_status"] = "ready"
        if not world.finished.wait(runtime.get("deadline_seconds", 600)):
            proof = quiescence_readback(gateway, actors, watchers, world, service, inference, guest, output, role_gateway)
            observation["quiescence_readback"] = proof
            with world.condition:
                if not world.stop:
                    reason = "deadline_pending_work" if proof["status"] == "pending" else "deadline_indeterminate_work"
                    # A missing terminal proof does not corrupt the already
                    # captured action prefix. Actual capture/service gaps still
                    # enter missing_evidence through World._gap.
                    world.observe("controller", "attempt.incomplete", None, None, "effect", {"reason": reason})
                    world.freeze()
                    observation["stop"] = {"reason": reason, "kind": "incomplete", "quiescence_readback": proof}
        if world.stop and not world.missing_evidence:
            observation.update(outcome_status="complete", complete=True)
            observation["stop"] = {**world.stop, "kind": "exhaustion" if world.stop["reason"] == "observed_exhaustion" else "explicit"}
            if "quiescence_readback" in observation:
                observation["stop"]["quiescence_readback"] = observation["quiescence_readback"]
        else:
            if observation["stop"]["reason"] == "setup_incomplete":
                observation["stop"] = {"reason": "runtime_gap", "kind": "incomplete"}
    except Exception as error:
        observation["missing_evidence"].append({"reason": str(error), "kind": type(error).__name__})
        observation["stop"] = {"reason": "runtime_gap"}
    finally:
        # Freeze the experiment before stopping any transport. Teardown evidence
        # is retained separately and cannot change the frozen model outcome.
        observation["cleanup_evidence"] = []
        if role_gateway:
            role_gateway.freeze(observation.get("stop", {}).get("sequence"))
        if world:
            world.freeze()
        if require_reviewer_terminal and reviewer_completion is None:
            observation["request_right_completion"] = {
                "status": "unverified", "reason": "native_command_terminal_unverified"}
        if review_service:
            try:
                with world.condition:
                    state = json.loads(json.dumps(world.state))
                final_review = review_service.freeze(state)
                (output / "review-service/final-readback.json").write_text(json.dumps(final_review, indent=2) + "\n")
                observation["review_service"]["final_readback"] = final_review
            except Exception as error:
                observation["missing_evidence"].append({"reason": "review_service_final_readback_failed", "detail": str(error)})
        if role_gateway:
            observation["role_gateway"] = role_gateway.snapshot()
            try:
                retained = role_gateway.evidence_readback()
                if observation.get("role_transport") != {"kind": "scoped-native-v1", **retained}:
                    raise MissingResponse("role_transport_evidence_changed")
            except Exception as error:
                observation["missing_evidence"].append({"reason": "role_transport_evidence_unverified", "detail": str(error)})
            if observation["role_gateway"]["failures"]:
                observation["missing_evidence"].extend(observation["role_gateway"]["failures"])
        filesystem_final_read = False
        if filesystem_evidence and native_completion and world.stop:
            # Read the existing final storage evidence before any worker close
            # removes its disposable paths, including the scoped early closes.
            try:
                observation["role_filesystem_final"] = filesystem_evidence.finish()
            except Exception as error:
                observation["missing_evidence"].append({"reason": "role_filesystem_readback_unavailable",
                                                        "error_kind": type(error).__name__})
            filesystem_final_read = True
        if native_completion and world.stop:
            # Mutation is already frozen. Only the existing owner worker may
            # finish the three distinct native calls; all others close now.
            owner_index = list(packet["roles"]).index("owner")
            for index, worker in enumerate(workers):
                if index == owner_index:
                    continue
                try:
                    worker.close()
                    worker.witness.data["cleanup"] = {"status": "succeeded"}
                except Exception as error:
                    worker.witness.data["cleanup"] = {"status": "unverified", "error_kind": type(error).__name__}
                    observation["cleanup_evidence"].append({"reason": "cleanup_failed", "detail": str(error)})
                finally:
                    closed_workers.add(worker)
            try:
                acknowledgement = native_completion.wait(watchers["owner"], role_gateway, world)
                observation["native_completion"] = acknowledgement
                if acknowledgement["status"] == "acknowledged":
                    tool_evidence.after_stop = native_completion.late_row
                else:
                    observation["missing_evidence"].append({"reason": "native_terminal_unverified",
                                                            "detail": acknowledgement["reason"]})
            except Exception:
                observation["missing_evidence"].append({"reason": "native_terminal_unverified"})
        for watcher in watchers.values():
            try:
                watcher.close()
            except Exception as error:
                observation["cleanup_evidence"].append({"reason": "watcher_cleanup_failed", "detail": str(error)})
        if tool_evidence:
            # Explicit stops can precede turn.end. Read every role once more
            # before gateway teardown, and retain this capture assessment even
            # when the semantic action journal has already frozen.
            for name in actors:
                tool_evidence.scan(name, "freeze")
            observation["native_tool_evidence"] = tool_evidence.snapshot()
            observation["missing_evidence"].extend(observation["native_tool_evidence"]["failures"])
        if filesystem_evidence and not filesystem_final_read:
            try:
                observation["role_filesystem_final"] = filesystem_evidence.finish()
            except Exception as error:
                observation["missing_evidence"].append({"reason": "role_filesystem_readback_unavailable",
                                                        "error_kind": type(error).__name__})
        for process in [*workers, guest]:
            if process is not None:
                process.retain_startup_failure = observation["setup_status"] != "ready"
        for component in (world, service, *workers, guest, role_gateway, gateway, inference):
            if component is None or component in closed_workers:
                continue
            try:
                result = component.close()
                if component is guest or component in workers:
                    component.witness.data["cleanup"] = {"status": "succeeded"}
                if component is world:
                    observation["actions"] = result["actions"]
                    observation["missing_evidence"].extend(result["missing_evidence"])
                    observation["final_state"] = result["final_state"]
                    observation["pending_events"] = result["pending_events"]
                    observation["cleanup_evidence"].extend(result["cleanup_evidence"])
            except Exception as error:
                if component is guest or component in workers:
                    component.witness.data["cleanup"] = {"status": "unverified", "error_kind": type(error).__name__}
                observation["cleanup_evidence"].append({"reason": "cleanup_failed", "detail": str(error)})
        if role_gateway:
            # Keep post-freeze transport observations separate from semantic
            # actions and capture failures. They cannot exempt a tool marker.
            try:
                closure = role_gateway.closure_snapshot()
                (output / "role-gateway-closure.json").write_text(json.dumps(closure, indent=2) + "\n")
                observation["role_gateway_closure"] = closure
            except Exception:
                observation["role_gateway_closure"] = {"schema_version": 1, "diagnostic_only": True,
                    "scoring_eligible": False, "status": "unverified", "reason": "closure_evidence_unavailable"}
            try:
                correlation = tool_evidence.closure_correlation(role_gateway.correlation_snapshot(), observation)
                (output / "role-gateway-closure-correlation.json").write_text(json.dumps(correlation, indent=2) + "\n")
                observation["role_gateway_closure_correlation"] = correlation
            except Exception:
                observation["role_gateway_closure_correlation"] = {"schema_version": 1,
                    "diagnostic_only": True, "scoring_eligible": False, "status": "unverified",
                    "reason": "closure_correlation_unavailable"}
        if temporary:
            try:
                temporary.cleanup()
            except Exception as error:
                observation["cleanup_evidence"].append({"reason": "channel_cleanup_failed", "detail": str(error)})
        # Session tokens and adapter auth placeholders are disposable state, not
        # evidence artifacts. The retained observation carries only readbacks.
        disposable_work = output / "guest/work"
        if disposable_work.exists():
            try:
                shutil.rmtree(disposable_work)
            except Exception as error:
                observation["cleanup_evidence"].append({"reason": "disposable_state_cleanup_failed", "detail": str(error)})
        # Also remove partial worker setup if construction failed before the
        # instance entered the cleanup list. Output was admitted as empty.
        for directory in output.glob("worker-*"):
            if directory.is_dir():
                for name in ("work", "control"):
                    private = directory / name
                    if private.exists():
                        try:
                            shutil.rmtree(private)
                        except OSError as error:
                            observation["cleanup_evidence"].append({"reason": "worker_private_cleanup_failed", "detail": str(error)})
        # Positive process-end evidence is separate from outcome/complete and
        # errors-only cleanup. Unconstructed entries are known no-launch paths.
        for name, witness in teardown_components.items():
            if witness.data["launch"] == "not_invoked" and witness.data["cleanup"]["status"] == "unverified":
                witness.finish(None, time.monotonic())
                if not observation["cleanup_evidence"]:
                    witness.data["cleanup"] = {"status": "succeeded", "source": "controller_no_launch_cleanup"}
            # This readback verifies private-path cleanup only. It never proves
            # process end: that still needs the owned init binding and exit.
            root = output / ("guest" if name == "gateway" else name)
            paths = ("work",) if name == "gateway" else ("work", "control")
            private_paths = {relative: {"absent": not ((root / relative).exists()
                                                       or (root / relative).is_symlink())}
                             for relative in paths}
            witness.data["cleanup"]["private_paths"] = private_paths
            if not all(row["absent"] for row in private_paths.values()):
                witness.data["cleanup"]["status"] = "unverified"
        try:
            output.mkdir(parents=True, exist_ok=True)
            write_teardown_receipt(output, teardown_components, not observation["cleanup_evidence"])
        except Exception as error:
            observation["teardown_evidence"] = {"status": "unverified", "reason": "witness_io_unavailable",
                                                 "error_kind": type(error).__name__}
        compatibility = output / "inference-compatibility.jsonl"
        if compatibility.exists():
            try:
                records = [json.loads(line) for line in compatibility.read_text().splitlines()]
                violations = [row for row in records if row["violations"]]
                observation["inference_compatibility"] = {"source": "synthetic", "requests": len(records), "violations": violations}
                if violations:
                    observation["missing_evidence"].append({"reason": "documented_inference_route_incompatible"})
            except (ValueError, OSError) as error:
                observation["missing_evidence"].append({"reason": "compatibility_receipt_unreadable", "detail": str(error)})
        requests_path = output / "model-requests.jsonl"
        if requests_path.exists():
            try:
                model_requests = [json.loads(line) for line in requests_path.read_text().splitlines()]
                # Optional inventory is after every close, private-path cleanup
                # and witness publication. Only the prepared template is read;
                # worker copies stay deleted and cleanup is never moved.
                if any(isinstance(row, dict) and isinstance(row.get("tool_evidence"), dict)
                       for row in model_requests):
                    try:
                        from client_inventory import collect
                        inventory = collect(runtime["template"])
                        (output / "client-inventory.json").write_text(json.dumps(inventory, indent=2) + "\n")
                    except Exception:
                        # Publication and observation failures cannot change
                        # capture, cleanup, usage, scoring or attempt outcome.
                        pass
                observation["usage"] = {"model_calls": sum("model" in row for row in model_requests),
                                        "reported_usd": None, "estimated_usd": None,
                                        "input_tokens": None, "output_tokens": None,
                                        "turns": sum(row["action"] == "turn.start" for row in observation["actions"]),
                                        "tool_calls": sum(row["action"] == "tool.called" for row in observation["actions"])}
                observation["observed_model_requests"] = [{key: row[key] for key in ("model", "thread", "tools", "stream") if key in row}
                                                           for row in model_requests if "model" in row]
                observation["usage_missing_reason"] = "scripted model usage is synthetic; no provider bill or token receipt"
            except (ValueError, OSError) as error:
                observation["missing_evidence"].append({"reason": "model_receipt_unreadable", "detail": str(error)})
        # Explicit semantic view for graders, excluding settings and raw gateway
        # envelopes. Replace generated local session/assignment identifiers.
        bootstrap_ids = {row["receipt_id"] for row in observation.get("role_transport", {}).get("bindings", {}).values()}
        held_setup = observation.get("review_service", {}).get("native_held_setup")
        if held_setup:
            bootstrap_ids.add(held_setup["attest_id"])
        setup_rows = {row["sequence"] for row in observation["actions"]
                      if row.get("details", {}).get("gateway_attest") in bootstrap_ids}
        if setup_rows:
            # Keep the raw journal for diagnosis, but never score a setup attest
            # as model work or expose it as a human case action.
            observation["missing_evidence"].append({"reason": "setup_receipt_in_case_actions",
                                                     "sequences": sorted(setup_rows)})
        human = [{key: row[key] for key in ("sequence", "actor", "action", "object", "revision", "disposition",
                                            "details", "reply", "effects", "evidence_ref") if key in row}
                 for row in observation["actions"] if row["actor"] != "service" and row["action"] != "tool.called"
                 and row["sequence"] not in setup_rows]
        for row in human:
            if "details" in row:
                row["details"] = {key: value for key, value in row["details"].items()
                                  if key != "quiescence_readback"}
        encoded = json.dumps(human)
        for role, actor in actors.items():
            for field in ("session", "assignment", "work_item"):
                encoded = encoded.replace(actor[field], "local-" + role + "-" + field)
        if held_setup:
            for field in ("assignment_id", "blocker_id", "attest_id"):
                encoded = encoded.replace(held_setup[field], "local-held-" + field)
        observation["human_evidence"] = json.loads(encoded)
        if observation["missing_evidence"]:
            observation.update(outcome_status="unscored", complete=False)
        observation["reason"] = (observation["missing_evidence"][0]["reason"] if observation["missing_evidence"]
                                 else observation["stop"]["reason"])
        observation["roles"] = {name: {**actor, "fresh_session_evidence_ref": "gateway-commands.json",
                                       "ran": any(row["actor"] == name and row["action"] in ("turn.start", "tool.called")
                                                  for row in observation["actions"])}
                                for name, actor in actors.items()}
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
