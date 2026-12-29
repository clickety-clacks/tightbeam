"""Test-only results producer index (results-producer-index-v1).

The journey records each evaluated attempt's actual subprocess return code the
moment `run_attempt` returns, before anything reads the attempt's output. After
edition scoring, and only for an attempt whose runtime teardown is positively
witnessed, it attaches the original file hashes. The allocation boundary is
"succeeded" only when every evaluated attempt has that witness. Anything not
witnessed is recorded as unavailable, which leaves the results leg unexercised.

The index lives in the controller-only output directory. It holds identities
and hashes only, never key contents or credentials.
"""

import hashlib
import json
import os
from pathlib import Path
import re
import stat

SCHEMA = "results-producer-index-v1"
SAMPLE_ID = re.compile(r"attempt-[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
RETAINED = ("observation.json", "role-gateway-policy.json", "role-gateway-bindings.json")
OPTIONAL = ("quiescence.json",)
# Runtime-supplied per-attempt teardown witness. Its producer is the runtime;
# without it the sample's teardown is unavailable, never inferred.
WITNESS = "teardown-witness.json"


def file_sha256(path):
    """SHA-256 of a regular, non-link file read without following a link."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise ValueError("not a regular file")
        digest = hashlib.sha256()
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


class ProducerIndex:
    def __init__(self, controller, results, pins):
        self.path = Path(controller) / "results-producer-index.json"
        self.results = Path(results)
        self.data = {"schema": SCHEMA, "samples": [], "incomplete_calls": [],
                     "pins_supplied": isinstance(pins, dict) and bool(pins)}
        self.pins = dict(pins) if isinstance(pins, dict) else {}
        self.write()

    def write(self):
        temporary = self.path.with_suffix(".json.tmp")
        temporary.write_text(json.dumps(self.data, indent=2, sort_keys=True) + "\n")
        os.replace(temporary, self.path)

    def returned(self, attempt_directory, returncode):
        """Step 1: called immediately at subprocess return, before any parsing."""
        directory = Path(attempt_directory).absolute()
        self.data["samples"].append({
            "sample_id": directory.name, "attempt_directory": str(directory),
            "returncode": returncode, "origin": "actual_writer", "pins": dict(self.pins)})
        self.write()

    def call_incomplete(self, attempt_directory, error):
        """No subprocess return: there is no actual exit code to record."""
        self.data["incomplete_calls"].append({"attempt_directory": str(Path(attempt_directory).absolute()),
                                              "error_kind": type(error).__name__})
        self.write()

    @staticmethod
    def witness(directory):
        path = directory / WITNESS
        try:
            if path.is_symlink() or not path.is_file():
                return {"status": "unavailable", "reason": "runtime_teardown_witness_not_supplied"}
            value = json.loads(path.read_text())
        except (OSError, ValueError) as error:
            return {"status": "unavailable", "reason": "runtime_teardown_witness_unreadable",
                    "error_kind": type(error).__name__}
        if not isinstance(value, dict) or value.get("status") != "succeeded":
            return {"status": "unavailable", "reason": "runtime_teardown_witness_not_succeeded",
                    "witness_status": value.get("status") if isinstance(value, dict) else None}
        return {"status": "succeeded", "witness_sha256": file_sha256(path), "source": WITNESS}

    def attach(self):
        """Step 2: after edition scoring, attach originals only behind a witness."""
        for sample in self.data["samples"]:
            directory = Path(sample["attempt_directory"])
            sample["teardown"] = self.witness(directory)
            if sample["teardown"]["status"] != "succeeded":
                continue
            try:
                observation = json.loads((directory / "observation.json").read_text())
                retained = {name: file_sha256(directory / name) for name in RETAINED}
                for name in OPTIONAL:
                    if (directory / name).exists() or (directory / name).is_symlink():
                        retained[name] = file_sha256(directory / name)
            except (OSError, ValueError) as error:
                sample["attach_error_kind"] = type(error).__name__
                continue
            sample.update(case_id=observation.get("case_id"), observation="observation.json",
                          observation_sha256=retained["observation.json"], retained=retained)
        self.write()

    def boundary(self):
        """Allocation boundary: succeeded only with every evaluated attempt witnessed."""
        samples = self.data["samples"]
        unwitnessed = [sample["sample_id"] for sample in samples
                       if (sample.get("teardown") or {}).get("status") != "succeeded"]
        malformed = [sample["sample_id"] for sample in samples
                     if not SAMPLE_ID.fullmatch(sample["sample_id"])
                     or Path(sample["attempt_directory"]).parent != self.results.absolute()]
        if samples and not unwitnessed and not malformed and not self.data["incomplete_calls"]:
            self.data["allocation_boundary"] = {"status": "succeeded", "samples": len(samples)}
        else:
            self.data["allocation_boundary"] = {
                "status": "unavailable", "unwitnessed": unwitnessed, "malformed": malformed,
                "incomplete_calls": len(self.data["incomplete_calls"]), "samples": len(samples)}
        self.write()
        return self.data["allocation_boundary"]
