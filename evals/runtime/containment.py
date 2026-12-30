"""Configure the disposable gateway's existing rules before any evaluated turn."""

import hashlib
import json
from pathlib import Path
import re
import subprocess

from world import MissingResponse


# Evaluated roles use preprovisioned independent sessions and ordinary workflow
# commands. Launch, identity, credentials and host execution are controller-owned
# setup, not a route around the session's OS sandbox. These are ordinary gateway
# rules in the fresh instance; no installed rule or product default is changed.
SETUP_VERBS = (
    "spawn", "session-reparent", "session-custody-transfer", "tune",
    "identity-edit", "identity-repoint", "identity-relearn", "identity-apply",
    "learn", "unlearn", "kungfu-scaffold", "kungfu-setup",
    "config", "register-host", "host-env-set", "host-env-unset", "host-toolchain-set",
    "update-clients", "onboard", "accounts", "rule-set", "rule-withdraw",
    "sentinel-enable", "sentinel-disable", "sentinel-post", "artifact-record",
)


def stage_policy(base, evidence, participant_owner):
    """Stage a neutral rules commit for the next ordinary identity publication.

    Only called against this attempt's newly created base. Identity.edit refuses
    a dirty working tree, so commit the controller-authored rules before the
    role manifest command publishes the combined candidate through the gateway.
    """
    identity = Path(base) / "identity"
    if not (identity / ".git").is_dir():
        raise MissingResponse("disposable_identity_repository_unavailable")
    text = "\n".join(
        "[[rule]]\n"
        f'name = "eval-boundary-{verb}"\n'
        'archetypes = ["*"]\n'
        f'verb = "{verb}"\n'
        'text = "This disposable attempt keeps launch and boundary setup with its controller."\n'
        'deny_when = [{ fact = "caller.user", op = "eq", value = ' + json.dumps(participant_owner) + ' }]\n'
        for verb in SETUP_VERBS)
    # caller.user comes from the authenticated session principal even when a
    # command carries another display-origin label. Do not use that label as
    # the authority for the boundary rule itself.
    text += ('\n[[rule]]\nname = "eval-controller-notice-origin"\narchetypes = ["*"]\n'
             'verb = "wake"\ntext = "Evaluated notices retain their participant origin."\n'
             'deny_when = [\n{ fact = "caller.user", op = "eq", value = ' + json.dumps(participant_owner) +
             ' },\n{ fact = "caller.origin_class", op = "eq", value = "process" }\n]\n')
    path = identity / "rules/eval-boundary.toml"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    environment = {
        "PATH": "/usr/bin:/bin", "HOME": str(Path(evidence).resolve()), "LANG": "C.UTF-8",
        "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_AUTHOR_NAME": "Contributor", "GIT_AUTHOR_EMAIL": "contributor@example.invalid",
        "GIT_COMMITTER_NAME": "Contributor", "GIT_COMMITTER_EMAIL": "contributor@example.invalid",
        "GIT_AUTHOR_DATE": "2000-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2000-01-01T00:00:00Z",
    }
    for args in (["add", "--", "rules/eval-boundary.toml"],
                 ["commit", "-m", "Configure disposable evaluation boundary"]):
        result = subprocess.run(["git", "-c", "core.hooksPath=/dev/null", *args], cwd=identity,
                                env=environment, capture_output=True, text=True, timeout=30)
        if result.returncode:
            raise MissingResponse("disposable_boundary_policy_stage_failed:" + result.stderr)
    Path(evidence, "boundary-policy.toml").write_text(text)
    return {"evidence_ref": "boundary-policy.toml", "sha256": hashlib.sha256(text.encode()).hexdigest(),
            "controller_owned_verbs": list(SETUP_VERBS), "publication": "role_manifest_commands"}


def verify_policy_publication(gateway, base, evidence, staged):
    """Read the published identity and rule-load diagnostics before first wake.

    This proves publication of these exact bytes, not completeness of the verb
    boundary or enforcement of role-private reads. Those need separate evidence.
    """
    before = gateway.command(["identity", "status"])
    revision = before.get("liveRevision")
    if (not isinstance(revision, str) or not re.fullmatch(r"[0-9a-f]{40}", revision)
            or before.get("sourceRevision") != revision or before.get("state") != "ready"
            or before.get("recordingAvailable") is not True
            or before.get("unavailableVerbs") != [] or before.get("skippedPolicies") != []):
        raise MissingResponse("disposable_boundary_publication_not_ready")
    result = subprocess.run(
        ["git", "-C", str(Path(base) / "identity"), "show", revision + ":rules/eval-boundary.toml"],
        env={"PATH": "/usr/bin:/bin", "HOME": str(Path(evidence).resolve()),
             "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"},
        capture_output=True, timeout=30)
    if result.returncode or hashlib.sha256(result.stdout).hexdigest() != staged["sha256"]:
        raise MissingResponse("disposable_boundary_published_bytes_mismatch")
    after = gateway.command(["identity", "status"])
    fields = ("liveRevision", "sourceRevision", "state", "recordingAvailable", "unavailableVerbs", "skippedPolicies")
    if any(after.get(field) != before[field] for field in fields):
        raise MissingResponse("disposable_boundary_publication_changed")
    readback = {field: before[field] for field in fields}
    readback.update({"policy_sha256": staged["sha256"], "evidence_ref": "boundary-publication.json"})
    Path(evidence, "boundary-publication.json").write_text(json.dumps(readback, indent=2) + "\n")
    return readback


def establish_children(gateway, actors, primary, evidence):
    """Create and read back the actual local parent edge, without agent spoofing."""
    parent = actors[primary]["session"]
    for name, actor in actors.items():
        if name != primary:
            gateway.command(["session-reparent", "--session", actor["session"], "--parent", parent,
                             "--key", "eval-child-" + name, "--as-process", "eval-controller"])
    rows = {row["sessionKey"]: row for row in gateway.command(["list", "--as-process", "eval-controller"])["sessions"]}
    if set(rows) != {actor["session"] for actor in actors.values()}:
        raise MissingResponse("unprovisioned_gateway_session_at_setup")
    lineage = {}
    for name, actor in actors.items():
        row = rows[actor["session"]]
        if name != primary and row["currentParent"] != parent:
            raise MissingResponse("disposable_child_parent_not_observed")
        lineage[name] = {"session": actor["session"], "current_parent": row["currentParent"],
                         "spawned_by": row["spawnedBy"], "archetype": row["archetype"]}
    Path(evidence, "role-lineage.json").write_text(json.dumps(lineage, indent=2) + "\n")
    return lineage
