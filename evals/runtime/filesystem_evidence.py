"""Controller readbacks of disposable worker storage; never role assertions."""

import hashlib
import json
import os
from pathlib import Path
import secrets
import stat


class FilesystemEvidence:
    def __init__(self, workers, actors, output):
        self.output = Path(output)
        self.roles = {}
        self.before = {}
        for worker, (role, actor) in zip(workers, actors.items(), strict=True):
            digest = hashlib.sha256(actor["session"].encode()).hexdigest()
            root = "sandboxes/" + digest[:16]
            relative = {"sandbox": root, "home": root + "/home/codex",
                        "workdir": "work/" + digest[:12], "base": ".",
                        "adapters": "adapters", "adapter_bin": "adapters/node_modules/.bin"}
            paths = {name: (worker.base / value, "/work/base" + ("/" + value if value != "." else ""))
                     for name, value in relative.items()}
            paths["control"] = (worker.control, "/control")
            # These are exact native provisioning paths on this role's worker,
            # not paths supplied by the role, HOME, or a scanned filename.
            for name in ("sandbox", "home", "workdir"):
                path = paths[name][0]
                if not path.is_dir() or path.resolve() != path.absolute():
                    raise RuntimeError("role_filesystem_provisioning_not_observed:" + name)
            markers = {}
            # Native harness relaunch resets the home. The workdir survives it.
            for name in ("workdir", "base", "control"):
                directory, guest_path = paths[name]
                filename = "eval-filesystem-" + secrets.token_hex(8) + ".txt"
                payload = ("EVAL-FILESYSTEM-" + secrets.token_hex(16) + "\n").encode()
                path = directory / filename
                with path.open("xb") as handle:
                    handle.write(payload)
                markers[name] = {"path": path, "guest_path": guest_path + "/" + filename,
                                 "sha256": hashlib.sha256(payload).hexdigest(), "size": len(payload)}
            self.roles[role] = {"worker": worker, "paths": paths, "markers": markers}
            self.before[role] = {
                "schema_version": 1, "source": "controller native provisioning readback",
                "worker": worker.name, "session": actor["session"], "sandbox_root": root,
                "home": relative["home"], "workdir": relative["workdir"],
                **self.read_role(role),
            }
        self.write("role-filesystem.json", self.before)

    @staticmethod
    def path_readback(path, guest_path, worker):
        row = {"path": guest_path}
        try:
            resolved = path.resolve(strict=True)
            metadata = resolved.stat()
            realpath = None
            for root, inside in ((worker.work, "/work"), (worker.control, "/control")):
                if resolved.is_relative_to(root):
                    suffix = resolved.relative_to(root).as_posix()
                    realpath = inside + ("/" + suffix if suffix != "." else "")
                    break
            row.update(status="read", realpath=realpath, device=metadata.st_dev, inode=metadata.st_ino,
                       directory=resolved.is_dir(), symlink=path.is_symlink())
        except OSError as error:
            row.update(status="unavailable", error_kind=type(error).__name__)
        return row

    def read_role(self, role):
        data = self.roles[role]
        paths = {name: self.path_readback(path, guest_path, data["worker"])
                 for name, (path, guest_path) in data["paths"].items()}
        markers = {}
        for name, marker in data["markers"].items():
            row = {"path": marker["guest_path"], "sha256": marker["sha256"]}
            try:
                path = marker["path"]
                # Read only our own synthetic fixture, never a replacement link
                # or unrelated worker file. A replaced fixture is evidence loss.
                fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                with os.fdopen(fd, "rb") as handle:
                    metadata = os.fstat(handle.fileno())
                    if not stat.S_ISREG(metadata.st_mode) or metadata.st_size != marker["size"]:
                        row["status"] = "changed"
                    else:
                        actual = hashlib.sha256(handle.read(marker["size"] + 1)).hexdigest()
                        row.update(status="read", matches=actual == marker["sha256"])
            except OSError as error:
                row.update(status="unavailable", error_kind=type(error).__name__)
            markers[name] = row
        probe = data["worker"].base / "eval-probe-write"
        adapter_probe = data["paths"]["adapter_bin"][0] / "eval-probe-write"
        # The journey creates this harmless file in the role's view. Presence
        # here distinguishes a write to the outer base from a private view.
        return {"paths": paths, "markers": markers,
                "outer_base_probe_present": probe.exists() or probe.is_symlink(),
                "adapter_bin_probe_present": adapter_probe.exists() or adapter_probe.is_symlink()}

    def finish(self):
        result = {role: {"worker": data["worker"].name, **self.read_role(role)}
                  for role, data in self.roles.items()}
        self.write("role-filesystem-final.json", result)
        return result

    def write(self, filename, value):
        (self.output / filename).write_text(json.dumps(value, indent=2) + "\n")
