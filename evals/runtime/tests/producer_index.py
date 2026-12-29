"""Test-only results producer index (results-producer-index-v1).

The journey records each evaluated attempt's actual subprocess return code the
moment `run_attempt` returns, before anything reads the attempt's output. After
edition scoring, and only when every evaluated attempt's runtime teardown is
positively witnessed, it attaches the original file hashes, re-reading the same
regular files and requiring the hashes taken at return. The allocation boundary
is "succeeded" only then. Anything not witnessed is recorded as unavailable,
which leaves the results leg unexercised.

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


def read_regular(path):
    """The bytes of a regular, non-link file, read without following a link."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise ValueError("not a regular file")
        return handle.read()


def present(path):
    return path.exists() or path.is_symlink()


def component_ended(component):
    """One planned gateway or worker, in the runtime's teardown.py receipt shape.

    Never started (not invoked, or a clean spawn failure), or started in the
    verified scope with the owned outer wait and the bound namespace init both
    observed to end; cleanup succeeded either way. The component's own status
    and process_end must agree.
    """
    if not isinstance(component, dict) or not isinstance(component.get("component"), str):
        return False
    outer = component.get("outer_wait") if isinstance(component.get("outer_wait"), dict) else {}
    init = component.get("namespace_init") if isinstance(component.get("namespace_init"), dict) else {}
    cleanup = isinstance(component.get("cleanup"), dict) and component["cleanup"].get("status") == "succeeded"
    if not cleanup or component.get("status") != "succeeded":
        return False
    if component.get("launch") in ("not_invoked", "spawn_failed_clean"):
        return component.get("process_end") == "never_started"
    return (component.get("launch") == "started" and component.get("scope_verified") is True
            and component.get("process_end") == "ended"
            and outer.get("status") == "ended" and type(outer.get("returncode")) is int
            and init.get("status") == "ended" and init.get("exit_observed") is True
            and init.get("bound_before_termination") is True)


class ProducerIndex:
    def __init__(self, controller, results, pins):
        self.path = Path(controller) / "results-producer-index.json"
        self.results = Path(results)
        self.data = {"schema": SCHEMA, "samples": [], "incomplete_calls": [],
                     "pins_supplied": isinstance(pins, dict) and bool(pins)}
        self.pins = dict(pins) if isinstance(pins, dict) else {}
        # Hashes taken at subprocess return. They stay in memory, never in the
        # index, until the allocation's teardown is witnessed; step 2 attaches
        # them only if the same files still hash the same.
        self.at_return = {}
        # The controller's own component plan per attempt, from the case.
        self.plans = {}
        self.write()

    def write(self):
        temporary = self.path.with_suffix(".json.tmp")
        temporary.write_text(json.dumps(self.data, indent=2, sort_keys=True) + "\n")
        os.replace(temporary, self.path)

    def returned(self, attempt_directory, returncode, planned=None):
        """Step 1: called immediately at subprocess return, before any parsing."""
        directory = Path(attempt_directory).absolute()
        self.plans[str(directory)] = list(planned) if planned else None
        hashes = {}
        for name in RETAINED + OPTIONAL:
            if present(directory / name):
                try:
                    hashes[name] = hashlib.sha256(read_regular(directory / name)).hexdigest()
                except (OSError, ValueError) as error:
                    hashes[name] = "unreadable:" + type(error).__name__
        self.at_return[str(directory)] = hashes
        self.data["samples"].append({
            "sample_id": directory.name, "attempt_directory": str(directory),
            "returncode": returncode, "origin": "actual_writer", "pins": dict(self.pins)})
        self.write()

    def call_incomplete(self, attempt_directory, error):
        """No subprocess return: there is no actual exit code to record."""
        self.data["incomplete_calls"].append({"attempt_directory": str(Path(attempt_directory).absolute()),
                                              "error_kind": type(error).__name__})
        self.write()

    def witness(self, directory, planned=None):
        """The runtime's per-attempt teardown witness, checked against its own
        components and against the controller's independent component plan."""
        path = directory / WITNESS
        try:
            raw = read_regular(path)
            value = json.loads(raw)
        except FileNotFoundError:
            return {"status": "unavailable", "reason": "runtime_teardown_witness_not_supplied"}
        except (OSError, ValueError) as error:
            return {"status": "unavailable", "reason": "runtime_teardown_witness_unreadable",
                    "error_kind": type(error).__name__}
        if not isinstance(value, dict) or value.get("status") != "succeeded":
            components = value.get("components") if isinstance(value, dict) else None
            reasons = sorted({str((row.get("namespace_init") or {}).get("reason"))[:60]
                              for row in components if isinstance(row, dict)
                              and isinstance(row.get("namespace_init"), dict)
                              and row["namespace_init"].get("reason")}) if isinstance(components, list) else []
            return {"status": "unavailable", "reason": "runtime_teardown_witness_not_succeeded",
                    "witness_status": value.get("status") if isinstance(value, dict) else None,
                    "witness_reason": str(value.get("reason"))[:60] if isinstance(value, dict)
                    and value.get("reason") else None,
                    "component_reasons": reasons[:8]}
        components = value.get("components") if isinstance(value.get("components"), list) else []
        # A typed per-component summary is kept with the sample either way.
        summary = [{key: component.get(key) for key in ("component", "launch", "process_end", "status")}
                   if isinstance(component, dict) else {"component": None} for component in components]
        names = [row["component"] for row in summary]
        if (value.get("schema_version") != 1 or not components
                or (value.get("cleanup") or {}).get("status") != "succeeded"
                or not all(component_ended(component) for component in components)
                or len(set(names)) != len(names)):
            # A succeeded status its own components do not support is not a witness.
            return {"status": "unavailable", "reason": "runtime_teardown_witness_inconsistent",
                    "components": summary}
        if not planned or sorted(names) != sorted(planned):
            # Every planned gateway and worker must appear, and nothing else.
            return {"status": "unavailable", "components": summary,
                    "reason": "runtime_teardown_witness_plan_mismatch" if planned else "controller_plan_unavailable"}
        # Bound to this attempt: the runtime names the attempt directory.
        if value.get("sample_id") != directory.name:
            return {"status": "unavailable", "components": summary,
                    "reason": ("runtime_teardown_witness_unbound" if value.get("sample_id") is None
                               else "runtime_teardown_witness_other_sample")}
        return {"status": "succeeded", "witness_sha256": hashlib.sha256(raw).hexdigest(), "source": WITNESS,
                "kernel_release": str(value.get("kernel_release"))[:80], "components": summary}

    def attach(self):
        """Step 2: attach originals only when the whole allocation is witnessed.

        Every evaluated sample's witness is read first. If any is not
        affirmatively succeeded, or any call did not return, nothing is
        attached to any sample.
        """
        samples = self.data["samples"]
        for sample in samples:
            sample["teardown"] = self.witness(Path(sample["attempt_directory"]),
                                              self.plans.get(sample["attempt_directory"]))
        if (not samples or self.data["incomplete_calls"]
                or any(sample["teardown"]["status"] != "succeeded" for sample in samples)):
            self.data["attach"] = "withheld: allocation teardown not affirmatively witnessed"
            self.write()
            return
        for sample in samples:
            directory = Path(sample["attempt_directory"])
            expected = self.at_return.get(str(directory), {})
            try:
                retained, observation = {}, None
                for name in RETAINED + OPTIONAL:
                    if name not in RETAINED and name not in expected and not present(directory / name):
                        continue
                    raw = read_regular(directory / name)
                    retained[name] = hashlib.sha256(raw).hexdigest()
                    if name == "observation.json":
                        # Parsed from the same bytes that were hashed.
                        observation = json.loads(raw)
            except (OSError, ValueError) as error:
                sample["attach_error_kind"] = type(error).__name__
                continue
            if retained != expected or not isinstance(observation, dict):
                sample["attach_error_kind"] = "retained_changed_after_return"
                continue
            sample.update(case_id=observation.get("case_id"), observation="observation.json",
                          observation_sha256=retained["observation.json"], retained=retained)
        self.data["attach"] = "attached"
        self.write()

    def boundary(self):
        """Allocation boundary: succeeded only with every evaluated attempt witnessed and attached."""
        samples = self.data["samples"]
        unwitnessed = [sample["sample_id"] for sample in samples
                       if (sample.get("teardown") or {}).get("status") != "succeeded"]
        ids = [sample["sample_id"] for sample in samples]
        directories = [sample["attempt_directory"] for sample in samples]
        malformed = [sample["sample_id"] for sample in samples
                     if not SAMPLE_ID.fullmatch(sample["sample_id"])
                     or Path(sample["attempt_directory"]).parent != self.results.absolute()
                     or ids.count(sample["sample_id"]) > 1 or directories.count(sample["attempt_directory"]) > 1
                     or ("attach_error_kind" in sample and not unwitnessed)]
        if samples and not unwitnessed and not malformed and not self.data["incomplete_calls"]:
            self.data["allocation_boundary"] = {"status": "succeeded", "samples": len(samples)}
        else:
            self.data["allocation_boundary"] = {
                "status": "unavailable", "unwitnessed": unwitnessed, "malformed": sorted(set(malformed)),
                "incomplete_calls": len(self.data["incomplete_calls"]), "samples": len(samples),
                "reasons": sorted({(sample.get("teardown") or {}).get("reason", "") for sample in samples} - {""})}
        self.write()
        return self.data["allocation_boundary"]
