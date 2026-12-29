"""Optional post-teardown inventory, never an observation of a client launch.

Only fixed files in a controller-owned adapter copy are candidates. Normal
cleanup removes those copies; that yields unknown, not a reason to retain them.
"""

import hashlib
import json
import os
from pathlib import Path
import re
import stat


ADAPTER = "@agentclientprotocol/codex-acp"
VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?")


class Unavailable(Exception):
    pass


def unknown(product, reason):
    return {"status": "unknown", "product": product, "declared_version": None,
            "package_metadata_sha256": None, "entry_sha256": None,
            "binary_sha256": None, "reason": reason}


def owned_path(root, relative):
    """Resolve links component by component without following an external target."""
    pending = list(Path(relative).parts)
    current, seen = root, set()
    if Path(relative).is_absolute():
        raise Unavailable("external_target")
    while pending:
        part = pending.pop(0)
        if part == "..":
            if current == root:
                raise Unavailable("external_target")
            current = current.parent
            continue
        if part == ".":
            continue
        candidate = current / part
        mode = candidate.lstat().st_mode
        if stat.S_ISLNK(mode):
            if candidate in seen:
                raise Unavailable("unsupported_layout")
            seen.add(candidate)
            target = Path(os.readlink(candidate))
            if target.is_absolute():
                try:
                    target = target.relative_to(root)
                except ValueError:
                    raise Unavailable("external_target") from None
                current = root
            pending = list(target.parts) + pending
        else:
            current = candidate
    return current


def regular_bytes(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise Unavailable("unsupported_layout")
        with os.fdopen(fd, "rb", closefd=False) as stream:
            return stream.read()
    finally:
        os.close(fd)


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise Unavailable("conflicting")
        result[key] = value
    return result


def adapter_inventory(root):
    try:
        # The input is an owned controller location, not a path from metadata.
        # Reject links in its ancestry before looking at package files.
        if any(path.is_symlink() for path in (root, *root.parents)):
            raise Unavailable("external_target")
        if not root.is_dir():
            return unknown(ADAPTER, "copied_tree_unavailable")
        package_dir = Path("node_modules/@agentclientprotocol/codex-acp")
        metadata = regular_bytes(owned_path(root, package_dir / "package.json"))
        package = json.loads(metadata, object_pairs_hook=unique_object)
        if not isinstance(package, dict) or package.get("name") != ADAPTER:
            raise Unavailable("conflicting")
        version = package.get("version")
        if not isinstance(version, str) or VERSION.fullmatch(version) is None:
            raise Unavailable("malformed")
        bins = package.get("bin")
        declared = bins.get("codex-acp") if isinstance(bins, dict) else None
        # Support the declared npm bin map, not arbitrary engine resolution.
        if not isinstance(declared, str) or not declared or Path(declared).is_absolute():
            raise Unavailable("unsupported_layout")
        declared_path = owned_path(root, package_dir / declared)
        installed_path = owned_path(root, "node_modules/.bin/codex-acp")
        if declared_path != installed_path:
            raise Unavailable("conflicting")
        entry = regular_bytes(installed_path)
        return {"status": "verified_installed", "product": ADAPTER, "declared_version": version,
                "package_metadata_sha256": hashlib.sha256(metadata).hexdigest(),
                "entry_sha256": hashlib.sha256(entry).hexdigest(), "binary_sha256": None, "reason": "none"}
    except Unavailable as error:
        return unknown(ADAPTER, str(error))
    except FileNotFoundError:
        return unknown(ADAPTER, "absent")
    except (ValueError, UnicodeError):
        return unknown(ADAPTER, "malformed")
    except Exception:
        return unknown(ADAPTER, "read_failed")


def collect(output, roles, teardown):
    """Call after the existing teardown receipt, never on a launch/close path.

    No installed engine resolution contract or native launch binding has been
    established. Those identities remain unknown even if adapter files exist.
    """
    rows = []
    ready = isinstance(teardown, dict) and teardown.get("status") == "succeeded"
    for index, actor in enumerate(roles):
        component = f"worker-{index}"
        adapter = (adapter_inventory(Path(output) / component / "work/base/adapters") if ready
                   else unknown(ADAPTER, "teardown_unverified"))
        rows.append({"component": component, "actor": actor,
                     "inventory_source": "controller_copied_adapter_tree", "adapter": adapter,
                     "engine": unknown("@openai/codex", "unsupported_layout"),
                     "launch_binding": {"status": "unknown", "source": "unknown",
                                        "reason": "native_launch_receipt_unavailable"}})
    return {"schema_version": 1, "diagnostic_only": True, "scoring_eligible": False, "components": rows}
