"""Test-only outer launcher checks for the results integration leg.

`source` runs before the journey, while the staged runtime is unchanged. It
proves the staged evals/ and e2e/ trees are the exact subtrees of the pinned
runtime commit, hashes the journey and producer hook files, proves the edition archive
against its pinned commit and tree (handing on only a proven copy), and
records the hashes of the pins file and staged archives. It exits nonzero on any mismatch,
and the shell then runs nothing else.

`results` runs after the journey, inside the same allocation. It reads the
producer index first. Unless the allocation boundary is affirmatively
succeeded, it hashes nothing further, does not invoke the driver and exits 3
(UNEXERCISED), which is never success. Otherwise
it checks the edition, key archive, package and results pins against the staged
bytes, records every comparison, and invokes the reviewed driver with its exact
flags only when all nine launcher pins match. A driver exit other than 0 is
reported as failure (1), so it can never read as UNEXERCISED.

`gate-check` is the compact negative check of that custody gate: a missing,
malformed, non-object, boundary-less or not-succeeded index each exits UNEXERCISED with
no input hashed or read and no driver run.

Git object proofs: a staged raw commit object hashes to the pinned revision and
names the pinned tree; staged raw tree objects hash to the ids named by their
parents; the staged subtree's files, written into a scratch index, produce the
id its parent tree names. Only identities and hashes are printed.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

LAUNCHER_PINS = ("runtime_revision", "runtime_tree", "runtime_test_sha256", "producer_hook_sha256",
                 "edition_revision", "edition_tree", "writer_keys_sha256", "package_sha256", "results_revision")
ALL_PINS = LAUNCHER_PINS + ("scorer_sha256", "writer_metadata_sha256", "absent_metadata_sha256",
                            "results_sha256", "integration_driver_sha256", "integration_adapter_sha256")
HERE = Path(__file__).resolve().parent
UNEXERCISED = 3  # distinct from success (0) and failure (1, 2)
GIT_ENV = {"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def object_id(kind, raw):
    return hashlib.sha1(kind.encode() + b" " + str(len(raw)).encode() + b"\0" + raw).hexdigest()


def commit_tree(raw):
    first = raw.split(b"\n", 1)[0]
    return first[5:].decode() if first.startswith(b"tree ") else None


def tree_entries(raw):
    entries, index = {}, 0
    while index < len(raw):
        space = raw.index(b" ", index)
        nul = raw.index(b"\0", space)
        entries[raw[space + 1:nul].decode()] = raw[nul + 1:nul + 21].hex()
        index = nul + 21
    return entries


def subtree_id(directory):
    """The git tree id of a directory's files, from a scratch index."""
    with tempfile.TemporaryDirectory() as scratch:
        git = ["git", "--git-dir", scratch + "/git", "--work-tree", str(directory)]
        for argv in (["git", "init", "-q", "--bare", scratch + "/git"], git + ["add", "-A", "-f", "."]):
            subprocess.run(argv, check=True, capture_output=True, env=GIT_ENV, timeout=300)
        return subprocess.run(git + ["write-tree"], check=True, capture_output=True, text=True,
                              env=GIT_ENV, timeout=300).stdout.strip()


def commit_proof(inputs, prefix, revision, tree, path_trees, subtree_dir, subtree_path):
    """Revision -> tree -> each named parent tree -> recomputed subtree.

    With no pinned tree, the tree the verified commit object names is used.
    """
    commit = (inputs / f"{prefix}-commit.raw").read_bytes()
    root = (inputs / f"{prefix}-root-tree.raw").read_bytes()
    tree = tree or commit_tree(commit)
    proof = {"revision_matches": object_id("commit", commit) == revision,
             "commit_names_tree": commit_tree(commit) == tree,
             "root_tree_matches": object_id("tree", root) == tree}
    current, parts = root, subtree_path.split("/")
    for depth, name in enumerate(parts[:-1]):
        raw = (inputs / path_trees[depth]).read_bytes()
        proof[f"tree_{name}_matches"] = tree_entries(current).get(name) == object_id("tree", raw)
        current = raw
    proof["subtree_matches"] = tree_entries(current).get(parts[-1]) == subtree_id(subtree_dir)
    return all(proof.values()), proof


ARCHIVES = {"edition": ("edition.tar", "evals/editions"), "results": ("results.tar", "evals/results")}


def source(args):
    """Runtime source proof. Nonzero unless every runtime pin matches.

    The shell runs no journey or edition code unless this returns 0. The
    record binds the pins file and the staged archives by hash, and the
    results phase refuses to proceed if either has changed.
    """
    inputs, root = Path(args.inputs), Path(args.repo_root)
    checks, record = {}, {"phase": "source"}
    try:
        record["pins_sha256"] = sha256(args.pins)
        pins = json.loads(Path(args.pins).read_text())
        commit = (inputs / "runtime-commit.raw").read_bytes()
        raw_root = (inputs / "runtime-root-tree.raw").read_bytes()
        entries = tree_entries(raw_root)
        checks["runtime_revision"] = object_id("commit", commit) == pins.get("runtime_revision")
        checks["runtime_tree"] = (commit_tree(commit) == pins.get("runtime_tree")
                                  and object_id("tree", raw_root) == pins.get("runtime_tree")
                                  and all(entries.get(name) == subtree_id(root / name) for name in ("evals", "e2e")))
        checks["runtime_test_sha256"] = sha256(HERE / "attempt_journey.py") == pins.get("runtime_test_sha256")
        checks["producer_hook_sha256"] = sha256(HERE / "producer_index.py") == pins.get("producer_hook_sha256")
        record["archives_sha256"] = {name: sha256(inputs / archive) for name, (archive, _) in ARCHIVES.items()}
        # The edition is proven here, before the journey or the proof leg runs
        # any edition code: restricted extraction, then commit, root tree,
        # evals tree and recomputed evals/editions subtree. Only a proven copy
        # is handed on, at --edition-tree.
        with tempfile.TemporaryDirectory() as scratch:
            extracted = Path(scratch) / "edition"
            extract(inputs / "edition.tar", extracted, "evals/editions")
            ok, record["edition_proof"] = commit_proof(inputs, "edition", pins.get("edition_revision"),
                                                       pins.get("edition_tree"), ["edition-evals-tree.raw"],
                                                       extracted / "evals/editions", "evals/editions")
            checks["edition_revision"] = record["edition_proof"]["revision_matches"]
            checks["edition_tree"] = ok
            if ok and checks["edition_revision"]:
                shutil.copytree(extracted, args.edition_tree)
                # The handed-on copy's own subtree id, so later users can
                # confirm it is still the proven tree before running from it.
                record["edition_subtree"] = subtree_id(Path(args.edition_tree) / "evals/editions")
    except (OSError, ValueError, subprocess.SubprocessError, AttributeError, tarfile.TarError) as error:
        record["error_kind"] = type(error).__name__
    record["checks"] = checks
    matched = "error_kind" not in record and len(checks) == 6 and all(checks.values())
    record["status"] = "matched" if matched else "mismatch"
    Path(args.record).write_text(json.dumps(record, indent=2) + "\n")
    print("results launcher source pins:", json.dumps(record), flush=True)
    return 0 if matched else 2


def extract(archive, destination, prefix):
    """Extract only directories and regular files at or under prefix.

    Any other member type, an absolute or parent-relative name, a duplicate,
    or a name outside the approved prefix rejects the whole archive. Execute
    bits are kept, since they are part of the git tree identity.
    """
    allowed = {"/".join(prefix.split("/")[:depth]) for depth in range(1, prefix.count("/") + 2)}
    seen = set()
    with tarfile.open(archive, "r:") as tar:
        members = tar.getmembers()
        for member in members:
            name = member.name.rstrip("/")
            parts = name.split("/")
            if (not name or name.startswith("/") or any(part in ("", ".", "..") for part in parts)
                    or name in seen or not (member.isdir() or member.isreg())
                    or not (name in allowed or name.startswith(prefix + "/"))):
                raise ValueError("archive member outside the approved paths or types")
            seen.add(name)
        for member in members:
            target = destination / member.name.rstrip("/")
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with tar.extractfile(member) as handle, open(target, "xb") as output:
                shutil.copyfileobj(handle, output)
            os.chmod(target, 0o755 if member.mode & 0o100 else 0o644)


def driver_summary(receipt_path, stdout):
    """A bounded, typed summary of the driver's receipt; nothing else is printed."""
    try:
        receipt = json.loads(Path(receipt_path).read_text())
        origin = "receipt file"
    except (OSError, ValueError):
        try:
            receipt = json.loads(stdout.strip().splitlines()[-1])
            origin = "stdout"
        except (IndexError, ValueError):
            return {"parsed": False}
    if not isinstance(receipt, dict):
        return {"parsed": False}
    checks = [row for row in receipt.get("checks") or [] if isinstance(row, dict)]
    gaps = [row for row in receipt.get("coverage_gaps") or [] if isinstance(row, dict)]
    clip = lambda value: str(value)[:160]
    return {"parsed": True, "origin": origin, "schema": clip(receipt.get("schema")),
            "result": clip(receipt.get("result")), "checks_passed": sum(bool(row.get("passed")) for row in checks),
            "checks_failed": [clip(row.get("check")) for row in checks if not row.get("passed")][:20],
            "coverage_gaps": [clip(row.get("gap")) for row in gaps][:20], "gap_count": len(gaps),
            "samples": len(receipt.get("samples") or []), "elapsed_seconds": receipt.get("elapsed_seconds")
            if isinstance(receipt.get("elapsed_seconds"), (int, float)) else None}


def results(args):
    out, inputs = Path(args.journey_out), Path(args.inputs)
    controller = out / "controller"
    record = {"phase": "results"}
    index_path = controller / "results-producer-index.json"
    try:
        index = json.loads(index_path.read_text())
        boundary = (index.get("allocation_boundary") or {}).get("status")
    except (OSError, ValueError, AttributeError) as error:
        boundary, record["index_error_kind"] = None, type(error).__name__
    record["allocation_boundary"] = boundary
    if boundary != "succeeded":
        # No key, archive or original is hashed or read before the custody boundary.
        record.update(status="unexercised", reason="allocation teardown not affirmatively witnessed")
        return finish(controller, record, UNEXERCISED)
    try:
        source_record = json.loads(Path(args.source_record).read_text())
        bound = {"source_matched": source_record.get("status") == "matched",
                 "pins_unchanged": sha256(args.pins) == source_record.get("pins_sha256"),
                 "archives_unchanged": {name: sha256(inputs / archive) for name, (archive, _) in ARCHIVES.items()}
                 == source_record.get("archives_sha256")}
    except (OSError, ValueError) as error:
        bound = {"error_kind": type(error).__name__}
    record["source_binding"] = bound
    if bound.get("error_kind") or not all(bound.values()):
        record.update(status="fail", reason="source proof missing, or pins or archives changed since it")
        return finish(controller, record, 1)
    pins = json.loads(Path(args.pins).read_text())
    checks = dict(source_record.get("checks", {}))
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        # The edition was proven by the source phase, and its archive is
        # unchanged since (source_binding). Only the results archive is
        # extracted and proven here, before the driver runs its code.
        try:
            extract(inputs / "results.tar", scratch / "results", "evals/results")
        except (OSError, ValueError, tarfile.TarError) as error:
            record.update(status="fail", reason="archive outside approved paths or types",
                          error_kind=type(error).__name__)
            return finish(controller, record, 1)
        ok, record["results_proof"] = commit_proof(inputs, "results", pins.get("results_revision"),
                                                   None, ["results-evals-tree.raw"],
                                                   scratch / "results/evals/results", "evals/results")
        checks["results_revision"] = ok
        results_tree = Path(args.results_tree)
        shutil.copytree(scratch / "results", results_tree)
    checks["writer_keys_sha256"] = sha256(inputs / "writer-keys.tar.gz") == pins.get("writer_keys_sha256")
    checks["package_sha256"] = sha256(inputs / "package.tgz") == pins.get("package_sha256")
    record["checks"] = {name: bool(checks.get(name)) for name in LAUNCHER_PINS}
    record["pins_complete"] = all(isinstance(pins.get(name), str) and pins[name] for name in ALL_PINS)
    if not (record["pins_complete"] and all(record["checks"].values())):
        record.update(status="fail", reason="launcher pin mismatch or incomplete pins")
        return finish(controller, record, 1)
    # The driver is not run unless its own staged bytes, and the adapter it
    # imports, are the pinned ones; its self-check would come too late.
    def matches(path, pin):
        try:
            return sha256(path) == pins.get(pin)
        except OSError:
            return False
    record["pre_execution"] = {pin: matches(inputs / name, pin) for pin, name in
                               (("integration_driver_sha256", "driver.py"),
                                ("integration_adapter_sha256", "adapter.py"))}
    if not all(record["pre_execution"].values()):
        record.update(status="fail", reason="staged driver or adapter differs from its pin; driver not run")
        return finish(controller, record, 1)
    # The scorer and standing edition come from the source-proven copy, and
    # that copy must still be the proven tree.
    edition_tree = Path(args.edition_tree) / "evals/editions"
    try:
        record["edition_copy_unchanged"] = subtree_id(edition_tree) == source_record.get("edition_subtree")
    except (OSError, subprocess.SubprocessError):
        record["edition_copy_unchanged"] = False
    if not record["edition_copy_unchanged"]:
        record.update(status="fail", reason="proven edition copy changed or missing; driver not run")
        return finish(controller, record, 1)
    argv = [sys.executable, str(inputs / "driver.py"),
            "--results", str(results_tree / "evals/results/eval.py"),
            "--scorer", str(edition_tree / "score.py"),
            "--metadata", str(inputs / "writer-metadata.json"),
            "--producer-index", str(index_path), "--runtime-out", str(out),
            "--standing-edition", str(edition_tree / "v1"),
            "--absent-manifest", str(inputs / "absent-manifest.json"),
            "--expect-pins", str(args.pins), "--work", str(controller / "results-integration"),
            "--receipt", str(controller / "results-integration-receipt.json")]
    driver = subprocess.run(argv, capture_output=True, text=True, timeout=1200)
    # Only a parsed, bounded summary of the typed receipt is printed; stderr
    # can carry key-bearing paths and is not kept.
    record.update(status="driver_ran", driver_exit=driver.returncode,
                  driver=driver_summary(controller / "results-integration-receipt.json", driver.stdout))
    return finish(controller, record, 0 if driver.returncode == 0 else 1)


def finish(controller, record, code):
    try:
        (controller / "results-launcher-check.json").write_text(json.dumps(record, indent=2) + "\n")
    except OSError as error:
        # An early journey end can leave no controller directory; the typed
        # status and exit code still stand.
        record["record_write_error_kind"] = type(error).__name__
    print("results launcher:", json.dumps({k: record.get(k) for k in
                                           ("status", "reason", "allocation_boundary", "source_binding", "checks",
                                            "pre_execution", "edition_copy_unchanged", "driver_exit",
                                            "driver")}),
          flush=True)
    return code


def gate_check(args):
    """Negative custody gate: unwitnessed allocations never reach inputs or the driver."""
    touched = []
    def refuse(*call, **_):
        touched.append(getattr(call[0], "__name__", "call") if call else "call")
        raise AssertionError("custody gate crossed")
    saved = {name: globals()[name] for name in ("sha256", "extract", "subtree_id")}
    saved_run = subprocess.run
    outcomes = {}
    indexes = {"missing": None, "malformed": "{", "no_boundary": "{}", "not_an_object": "[]",
               "unavailable": json.dumps({"allocation_boundary": {"status": "unavailable"}}),
               "inconsistent": json.dumps({"allocation_boundary": {"status": "inconsistent"}})}
    try:
        globals().update({name: refuse for name in saved})
        subprocess.run = refuse
        for name, text in indexes.items():
            with tempfile.TemporaryDirectory() as scratch:
                out = Path(scratch) / "journey"
                if text is not None:
                    (out / "controller").mkdir(parents=True)
                    (out / "controller/results-producer-index.json").write_text(text)
                missing = Path(scratch) / "must-not-be-read"
                probe = argparse.Namespace(pins=str(missing / "pins.json"), inputs=str(missing),
                                           journey_out=str(out), source_record=str(missing / "source.json"),
                                           results_tree=str(missing / "results"), edition_tree=str(missing / "edition"))
                before = len(touched)
                try:
                    code = results(probe)
                except AssertionError:
                    code = None
                outcomes[name] = code == UNEXERCISED and len(touched) == before
    finally:
        globals().update(saved)
        subprocess.run = saved_run
    ok = all(outcomes.values()) and not touched
    print("results launcher custody gate check:", json.dumps({"passed": ok, "cases": outcomes}), flush=True)
    return 0 if ok else 1


def verify_edition(args):
    """Right before edition code runs from the proven copy: it is still that tree."""
    try:
        record = json.loads(Path(args.source_record).read_text())
        ok = (record.get("status") == "matched" and bool(record.get("edition_subtree"))
              and subtree_id(Path(args.edition_tree) / "evals/editions") == record["edition_subtree"])
    except (OSError, ValueError, subprocess.SubprocessError):
        ok = False
    print("results launcher edition copy:", json.dumps({"unchanged": ok}), flush=True)
    return 0 if ok else 2


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="phase", required=True)
    first = sub.add_parser("source")
    first.add_argument("--pins", required=True)
    first.add_argument("--inputs", required=True)
    first.add_argument("--repo-root", required=True)
    first.add_argument("--record", required=True)
    first.add_argument("--edition-tree", required=True)
    second = sub.add_parser("results")
    second.add_argument("--pins", required=True)
    second.add_argument("--inputs", required=True)
    second.add_argument("--journey-out", required=True)
    second.add_argument("--source-record", required=True)
    second.add_argument("--results-tree", required=True)
    second.add_argument("--edition-tree", required=True)
    third = sub.add_parser("verify-edition")
    third.add_argument("--source-record", required=True)
    third.add_argument("--edition-tree", required=True)
    sub.add_parser("gate-check")
    args = parser.parse_args()
    return {"source": source, "results": results, "verify-edition": verify_edition,
            "gate-check": gate_check}[args.phase](args)


if __name__ == "__main__":
    sys.exit(main())
