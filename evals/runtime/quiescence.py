"""Prove exhaustion from fresh ordinary gateway snapshots, never from silence."""

import json
from contextlib import ExitStack
from pathlib import Path

from watch import SessionWatch
from batch_evidence import collect as collect_batch_evidence


def readback(gateway, actors, watchers, world, service, inference, guest, evidence, role_gateway=None):
    proof = {"schema_version": 2 if role_gateway else 1, "status": "indeterminate", "reasons": [], "sessions": {},
             "pending_events": [], "dormant_conditions": [], "inflight_deliveries": 0,
             "inflight_service_requests": 0, "evidence_ref": "quiescence.json"}
    with world.condition:
        sequence = len(world.actions)
    generations = {}
    batch_failures = []
    transport_before = role_gateway.snapshot() if role_gateway else None
    for name, watcher in watchers.items():
        with watcher.condition:
            generations[name] = watcher.generation
    try:
        if guest.process.poll() is not None:
            raise RuntimeError("disposable_gateway_exited")
        if any(worker.process.poll() is not None for worker in getattr(guest, "remote_workers", [])):
            raise RuntimeError("disposable_worker_exited")
        if inference.process.poll() is not None:
            raise RuntimeError("scripted_inference_exited")
        if any(watcher.failure for watcher in watchers.values()):
            raise RuntimeError("session_stream_unavailable")
        for name, actor in actors.items():
            watcher = SessionWatch(gateway, actor["session"])
            try:
                snapshot = watcher.initial_snapshot()
            finally:
                watcher.close()
            if len(snapshot["sessions"]) != 1 or snapshot["sessions"][0]["sessionKey"] != actor["session"]:
                raise RuntimeError("session_snapshot_identity_mismatch")
            batch_links, batch_errors = collect_batch_evidence(gateway, snapshot, actor["session"])
            batch_failures.extend(reason + ":" + name for reason in batch_errors)
            proof["sessions"][name] = {
                "snapshot_generation": snapshot["generation"], "snapshot_cycle": snapshot["cycle"],
                "row_version": snapshot["sessions"][0]["rowVersion"],
                "turns": [{key: row[key] for key in ("seq", "status", "endedAt", "error", "sessionKey", "wakeId", "batchMemberCount", "triggerSource")}
                          for row in snapshot["turns"]],
                "batch_deliveries": batch_links,
                "wakes": [{key: row[key] for key in ("wakeId", "state", "deliveryStatus")} for row in snapshot["wakes"]]}
        # Account for every local session, not just the participant owner's
        # filtered roster. An unexpected controller/default session is a gap.
        listing = gateway.command(["list", "--as-process", "eval-controller"])
        known = {actor["session"] for actor in actors.values()}
        # The ordinary CLI exposes the router's camelCase wire format. Require
        # those fields: missing/invalid collections must not look like emptiness.
        for field in ("sessions", "wakes", "recurringWakes"):
            if not isinstance(listing[field], list):
                raise RuntimeError("invalid_gateway_list_collection:" + field)
        if {row["sessionKey"] for row in listing["sessions"]} != known:
            raise RuntimeError("untracked_gateway_sessions")
        proof["gateway_pending_wakes"] = [{key: row[key] for key in ("wakeId", "sessionKey", "state", "dueAt")}
                                          for row in listing["wakes"]]
        proof["gateway_recurring_wakes"] = [{key: row[key] for key in ("wakeId", "sessionKey")}
                                            for row in listing["recurringWakes"]]
        proof["inference"] = inference.bridge.snapshot()
        pending, uncertain = [], list(batch_failures)
        if listing["wakes"] or listing["recurringWakes"]:
            pending.append("gateway_wakes_pending")
        if not any(item["turns"] for item in proof["sessions"].values()):
            uncertain.append("no_agent_turn_observed")
        for name, item in proof["sessions"].items():
            for turn in item["turns"]:
                if turn["status"] in ("queued", "running") or turn["endedAt"] is None:
                    pending.append("agent_turn_pending:" + name)
                elif turn["status"] not in ("delivered", "canceled") or turn["error"]:
                    uncertain.append("agent_turn_failed_or_unknown:" + name)
            for wake in item["wakes"]:
                if wake["state"] == "canceled" or wake["deliveryStatus"] in ("delivered", "canceled"):
                    continue
                if any(link["source_wake_id"] == wake["wakeId"] for link in item["batch_deliveries"]):
                    continue
                if wake["state"] == "pending" or wake["deliveryStatus"] in ("queued", "running"):
                    pending.append("session_wake_pending:" + name)
                else:
                    uncertain.append("wake_delivery_failed_or_unknown:" + name)
        if proof["inference"]["active"]:
            pending.append("inference_request_pending")
        if proof["inference"]["failures"]:
            uncertain.append("inference_request_failed")
        # Freeze under the same lock used by the journal, after verifying that
        # no work changed during the readbacks. All operations are read-only.
        with world.condition, ExitStack() as fences:
            # Readers mark a received event before entering any world callback.
            # Hold their receipt fences through the final check and freeze;
            # callbacks never hold these locks while taking world.condition.
            for watcher in watchers.values():
                fences.enter_context(watcher.condition)
            if role_gateway:
                fences.enter_context(role_gateway.condition)
                role_gateway.evidence_readback()
                proof["role_gateway"] = role_gateway.snapshot()
                if proof["role_gateway"]["generation"] != transport_before["generation"]:
                    uncertain.append("role_gateway_changed_during_readback")
                if proof["role_gateway"]["active"]:
                    pending.append("role_gateway_request_pending")
                if proof["role_gateway"]["failures"]:
                    uncertain.append("role_gateway_request_failed")
                if proof["role_gateway"]["bound_roles"] != sorted(actors):
                    uncertain.append("role_gateway_binding_incomplete")
            proof["pending_events"] = [e["id"] for e in world.events
                                       if "at_ms" in e and e["id"] not in world.claimed_events]
            proof["pending_events"] += [event["id"] for event, _ in world.pending]
            proof["dormant_conditions"] = [e["id"] for e in world.events
                                            if "after" in e and e["id"] not in world.claimed_events]
            proof["inflight_deliveries"] = sum(thread.is_alive() for thread in world.deliveries)
            with service.lock:
                proof["inflight_service_requests"] = len(service.pending)
            current_inference = inference.bridge.snapshot()
            if len(world.actions) != sequence or any(watchers[name].generation != value for name, value in generations.items()):
                uncertain.append("work_changed_during_readback")
            proof["inflight_session_callbacks"] = sum(watcher.pending_callbacks for watcher in watchers.values())
            if proof["inflight_session_callbacks"]:
                uncertain.append("session_callback_pending")
            if any(watcher.failure for watcher in watchers.values()):
                uncertain.append("session_stream_unavailable")
            if current_inference["generation"] != proof["inference"]["generation"]:
                uncertain.append("inference_changed_during_readback")
            if proof["pending_events"]:
                pending.append("controller_event_pending")
            if proof["inflight_deliveries"]:
                pending.append("event_delivery_pending")
            if proof["inflight_service_requests"]:
                pending.append("service_request_pending")
            proof["reasons"] = sorted(set(uncertain + pending))
            proof["status"] = "indeterminate" if uncertain else "pending" if pending else "quiescent"
            # Untriggered conditional events cannot advance by themselves. They
            # are dormant only if no turns, wakes, timers or callbacks remain.
            if proof["status"] == "quiescent":
                if role_gateway:
                    role_gateway.freeze()
                    proof["role_gateway"]["frozen"] = True
                world.freeze("observed_exhaustion")
    except Exception as error:
        proof["reasons"].append("quiescence_readback_unavailable:" + str(error))
        proof["status"] = "indeterminate"
    Path(evidence, "quiescence.json").write_text(json.dumps(proof, indent=2) + "\n")
    return proof
