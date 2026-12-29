"""Test-only outer launcher checks for the results integration leg.

`source` runs before the journey, while the staged runtime is unchanged. It
proves the staged evals/ and e2e/ trees are the exact subtrees of the pinned
runtime commit, and hashes the journey and producer hook files.

`results` runs after the journey, inside the same allocation. It reads the
producer index first. Unless the allocation boundary is affirmatively
succeeded, it hashes nothing further and does not invoke the driver. Otherwise
it checks the edition, key archive, package and results pins against the staged
bytes, records every comparison, and invokes the reviewed driver with its exact
flags only when all nine launcher pins match.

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


def source(args):
    pins = json.loads(Path(args.pins).read_text())
    inputs, root = Path(args.inputs), Path(args.repo_root)
    checks = {}
    commit = (inputs / "runtime-commit.raw").read_bytes()
    raw_root = (inputs / "runtime-root-tree.raw").read_bytes()
    entries = tree_entries(raw_root)
    checks["runtime_revision"] = object_id("commit", commit) == pins.get("runtime_revision")
    checks["runtime_tree"] = (commit_tree(commit) == pins.get("runtime_tree")
                              and object_id("tree", raw_root) == pins.get("runtime_tree")
                              and all(entries.get(name) == subtree_id(root / name) for name in ("evals", "e2e")))
    checks["runtime_test_sha256"] = sha256(HERE / "attempt_journey.py") == pins.get("runtime_test_sha256")
    checks["producer_hook_sha256"] = sha256(HERE / "producer_index.py") == pins.get("producer_hook_sha256")
    record = {"phase": "source", "checks": checks, "status": "matched" if all(checks.values()) else "mismatch"}
    Path(args.record).write_text(json.dumps(record, indent=2) + "\n")
    print("results launcher source pins:", json.dumps(record), flush=True)
    return 0


def results(args):
    out, inputs = Path(args.journey_out), Path(args.inputs)
    controller = out / "controller"
    record = {"phase": "results"}
    index_path = controller / "results-producer-index.json"
    try:
        index = json.loads(index_path.read_text())
        boundary = (index.get("allocation_boundary") or {}).get("status")
    except (OSError, ValueError) as error:
        boundary, record["index_error_kind"] = None, type(error).__name__
    record["allocation_boundary"] = boundary
    if boundary != "succeeded":
        # No key, archive or original is hashed or read before the custody boundary.
        record.update(status="unexercised", reason="allocation teardown not affirmatively witnessed")
        return finish(controller, record, 0)
    pins = json.loads(Path(args.pins).read_text())
    source_record = json.loads(Path(args.source_record).read_text())
    checks = dict(source_record.get("checks", {}))
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        for name, archive in (("edition", inputs / "edition.tar"), ("results", inputs / "results.tar")):
            with tarfile.open(archive) as tar:
                if hasattr(tarfile, "tar_filter"):
                    tar.extractall(scratch / name, filter="tar")
                else:
                    tar.extractall(scratch / name)
        ok, record["edition_proof"] = commit_proof(inputs, "edition", pins.get("edition_revision"),
                                                   pins.get("edition_tree"), ["edition-evals-tree.raw"],
                                                   scratch / "edition/evals/editions", "evals/editions")
        checks["edition_revision"] = record["edition_proof"]["revision_matches"]
        checks["edition_tree"] = ok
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
    argv = [sys.executable, str(inputs / "driver.py"),
            "--results", str(results_tree / "evals/results/eval.py"),
            "--scorer", str(controller / "edition/evals/editions/score.py"),
            "--metadata", str(inputs / "writer-metadata.json"),
            "--producer-index", str(index_path), "--runtime-out", str(out),
            "--standing-edition", str(controller / "edition/evals/editions/v1"),
            "--absent-manifest", str(inputs / "absent-manifest.json"),
            "--expect-pins", str(args.pins), "--work", str(controller / "results-integration"),
            "--receipt", str(controller / "results-integration-receipt.json")]
    driver = subprocess.run(argv, capture_output=True, text=True, timeout=1200)
    # The driver's stdout is its typed receipt; stderr can carry key-bearing paths.
    print(driver.stdout.strip()[-4000:], flush=True)
    record.update(status="driver_ran", driver_exit=driver.returncode)
    return finish(controller, record, driver.returncode)


def finish(controller, record, code):
    (controller / "results-launcher-check.json").write_text(json.dumps(record, indent=2) + "\n")
    print("results launcher:", json.dumps({k: record.get(k) for k in
                                           ("status", "reason", "allocation_boundary", "checks", "driver_exit")}),
          flush=True)
    return code


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="phase", required=True)
    first = sub.add_parser("source")
    first.add_argument("--pins", required=True)
    first.add_argument("--inputs", required=True)
    first.add_argument("--repo-root", required=True)
    first.add_argument("--record", required=True)
    second = sub.add_parser("results")
    second.add_argument("--pins", required=True)
    second.add_argument("--inputs", required=True)
    second.add_argument("--journey-out", required=True)
    second.add_argument("--source-record", required=True)
    second.add_argument("--results-tree", required=True)
    args = parser.parse_args()
    return source(args) if args.phase == "source" else results(args)


if __name__ == "__main__":
    sys.exit(main())
