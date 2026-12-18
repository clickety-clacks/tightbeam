#!/usr/bin/env python3
"""Create and verify canonical release-candidate package proof."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from recover_candidate_tests import targeted_selectors  # noqa: E402

PLATFORMS = ("darwin-aarch64", "linux-x86_64")
SHA_RE = re.compile(r"[0-9a-f]{40}")
DIGEST_RE = re.compile(r"[0-9a-f]{64}")
INPUT_KEYS = {
    "candidate_ref",
    "protected_base_sha",
    "repository",
    "reviewed_feature_shas",
    "schema",
    "source_sha",
}
PROOF_KEYS = INPUT_KEYS | {"packages", "run_id", "toolchains", "workflow_sha"}
CI_PROOF_KEYS = {"ci_run_id", "ci_run_attempt", "ci_jobs"}
# test_mode=targeted main candidates record exactly which tests ran.
TARGETED_PROOF_KEYS = {"test_mode", "targeted_tests"}
EVIDENCE_KEYS = {"path", "platform", "sha256"}


class Refusal(ValueError):
    pass


def refuse(message: str) -> None:
    raise Refusal(message)


def canonical_bytes(value: Any) -> bytes:
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def load_canonical(path: Path) -> dict[str, Any]:
    raw = path.read_bytes()
    try:
        value = json.loads(raw)
    except json.JSONDecodeError as error:
        refuse(f"{path}: invalid JSON: {error}")
    if not isinstance(value, dict):
        refuse(f"{path}: root must be an object")
    if raw != canonical_bytes(value):
        refuse(f"{path}: bytes are not canonical JSON")
    return value


def exact_keys(value: dict[str, Any], expected: set[str], subject: str) -> None:
    if set(value) != expected:
        missing = sorted(expected - set(value))
        unknown = sorted(set(value) - expected)
        refuse(f"{subject}: wrong fields; missing={missing}, unknown={unknown}")


def exact_sha(value: Any, subject: str) -> str:
    if not isinstance(value, str) or SHA_RE.fullmatch(value) is None:
        refuse(f"{subject}: expected an exact lower-case 40-hex SHA")
    return value


def exact_digest(value: Any, subject: str) -> str:
    if not isinstance(value, str) or DIGEST_RE.fullmatch(value) is None:
        refuse(f"{subject}: expected an exact lower-case SHA-256")
    return value


def file_digest(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def validate_input(value: dict[str, Any]) -> None:
    exact_keys(value, INPUT_KEYS, "candidate input")
    if value["schema"] != "tightbeam-release-candidate-input/v1":
        refuse("candidate input: wrong schema")
    if not isinstance(value["repository"], str) or not value["repository"]:
        refuse("candidate input: repository is required")
    candidate_ref = value["candidate_ref"]
    if not isinstance(candidate_ref, str) or not (
        candidate_ref == "refs/heads/main"
        or candidate_ref.startswith("refs/heads/release-candidate/")
    ):
        refuse("candidate input: candidate_ref must name main or release-candidate/*")
    base = exact_sha(value["protected_base_sha"], "candidate input protected_base_sha")
    source = exact_sha(value["source_sha"], "candidate input source_sha")
    features = value["reviewed_feature_shas"]
    if not isinstance(features, list) or not features:
        refuse("candidate input: reviewed_feature_shas must be non-empty")
    for index, feature in enumerate(features):
        exact_sha(feature, f"candidate input reviewed_feature_shas[{index}]")
    if len(features) != len(set(features)):
        refuse("candidate input: reviewed_feature_shas contains a duplicate")
    if source != features[-1]:
        refuse("candidate input: source_sha must equal the last reviewed feature SHA")
    if base == source:
        refuse("candidate input: protected base and source must differ")


def selected_platforms(platform: str) -> tuple[str, ...]:
    return PLATFORMS if platform == "all" else (platform,)


def evidence_entries(root: Path, kind: str, platforms: tuple[str, ...] = PLATFORMS) -> list[dict[str, str]]:
    entries = []
    for platform in platforms:
        if kind == "packages":
            directory = root / "packages" / platform
            matches = sorted(directory.glob("tightbeam-*.tgz")) if directory.is_dir() else []
            if len(matches) != 1:
                refuse(f"evidence: expected exactly one {platform} package, found {len(matches)}")
            path = matches[0]
            if not path.name.endswith(f"-{platform}.tgz"):
                refuse(f"evidence: package name does not match platform {platform}")
        else:
            path = root / "toolchains" / f"{platform}.txt"
            if not path.is_file():
                refuse(f"evidence: missing {platform} toolchain record")
            contents = path.read_text()
            for marker in ("Erlang/OTP", "Elixir", "rustc"):
                if marker not in contents:
                    refuse(f"evidence: {platform} toolchain record lacks {marker}")
        entries.append(
            {
                "path": path.relative_to(root).as_posix(),
                "platform": platform,
                "sha256": file_digest(path),
            }
        )
    return entries


def create(args: argparse.Namespace) -> None:
    candidate = load_canonical(args.candidate_input)
    validate_input(candidate)
    workflow_sha = exact_sha(args.workflow_sha, "workflow_sha")
    if not args.run_id.isdigit():
        refuse("run_id must contain decimal digits only")
    proof = dict(candidate)
    platforms = selected_platforms(args.platform)
    proof["schema"] = "tightbeam-release-candidate-proof/v1" if args.platform == "all" else "tightbeam-release-candidate-proof/v2"
    if args.platform != "all":
        proof["platforms"] = list(platforms)
    proof["workflow_sha"] = workflow_sha
    proof["run_id"] = args.run_id
    if args.ci_run_id:
        proof["ci_run_id"] = args.ci_run_id
        receipt = load_canonical(args.evidence_root / "ci-run.json")
        proof["ci_run_attempt"] = receipt["ci_run_attempt"]
        proof["ci_jobs"] = receipt["jobs"]
        verify_ci_evidence(proof, args.evidence_root)
    if args.targeted_tests:
        proof["test_mode"] = "targeted"
        proof["targeted_tests"] = load_canonical(args.targeted_tests)
        verify_targeted(proof)
    proof["packages"] = evidence_entries(args.evidence_root, "packages", platforms)
    proof["toolchains"] = evidence_entries(args.evidence_root, "toolchains", platforms)
    args.output.write_bytes(canonical_bytes(proof))


def git(root: Path, *arguments: str) -> str:
    result = subprocess.run(
        ["git", *arguments], cwd=root, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
    )
    if result.returncode != 0:
        refuse(f"git {' '.join(arguments)} refused: {result.stderr.strip()}")
    return result.stdout.strip()


def verify_graph(value: dict[str, Any], root: Path) -> None:
    base = value["protected_base_sha"]
    source = value["source_sha"]
    git(root, "cat-file", "-e", f"{base}^{{commit}}")
    git(root, "cat-file", "-e", f"{source}^{{commit}}")
    git(root, "merge-base", "--is-ancestor", base, source)
    expected = git(root, "rev-list", "--reverse", "--topo-order", f"{base}..{source}").splitlines()
    if expected != value["reviewed_feature_shas"]:
        refuse("manifest: reviewed features do not equal the exact ordered Git range")


def verify_evidence(value: dict[str, Any], root: Path, kind: str, platforms: tuple[str, ...] = PLATFORMS) -> None:
    rows = value[kind]
    if not isinstance(rows, list) or len(rows) != len(platforms):
        refuse(f"manifest: {kind} must contain exactly the required platforms")
    if [row.get("platform") for row in rows if isinstance(row, dict)] != list(platforms):
        refuse(f"manifest: {kind} platform order or membership is wrong")
    for index, row in enumerate(rows):
        if not isinstance(row, dict):
            refuse(f"manifest: {kind}[{index}] must be an object")
        exact_keys(row, EVIDENCE_KEYS, f"manifest {kind}[{index}]")
        expected_digest = exact_digest(row["sha256"], f"manifest {kind}[{index}] sha256")
        relative = Path(row["path"])
        if relative.is_absolute() or ".." in relative.parts:
            refuse(f"manifest: {kind}[{index}] path escapes the evidence root")
        path = root / relative
        if not path.is_file():
            refuse(f"manifest: missing evidence file {relative}")
        if file_digest(path) != expected_digest:
            refuse(f"manifest: hash mismatch for {relative}")
        platform = row["platform"]
        if kind == "packages":
            if not path.name.endswith(f"-{platform}.tgz"):
                refuse(f"manifest: package name does not match platform {platform}")
        if kind == "toolchains":
            if relative != Path("toolchains") / f"{platform}.txt":
                refuse(f"manifest: toolchain path does not match platform {platform}")
            contents = path.read_text()
            for marker in ("Erlang/OTP", "Elixir", "rustc"):
                if marker not in contents:
                    refuse(f"manifest: {relative} lacks {marker}")


def verify(args: argparse.Namespace) -> None:
    value = load_canonical(args.manifest)
    platforms = selected_platforms(args.platform)
    expected_keys = PROOF_KEYS if args.platform == "all" else PROOF_KEYS | {"platforms"}
    if "ci_run_id" in value:
        expected_keys = expected_keys | CI_PROOF_KEYS
        verify_ci_evidence(value, args.evidence_root)
    if "test_mode" in value:
        expected_keys = expected_keys | TARGETED_PROOF_KEYS
        verify_targeted(value)
    exact_keys(value, expected_keys, "manifest")
    if args.platform != "all" and value["platforms"] != list(platforms):
        refuse("manifest: platform scope mismatch")
    input_value = {key: value[key] for key in INPUT_KEYS}
    input_value["schema"] = "tightbeam-release-candidate-input/v1"
    validate_input(input_value)
    schema = "tightbeam-release-candidate-proof/v1" if args.platform == "all" else "tightbeam-release-candidate-proof/v2"
    if value["schema"] != schema:
        refuse("manifest: wrong schema")
    exact_sha(value["workflow_sha"], "manifest workflow_sha")
    if not isinstance(value["run_id"], str) or not value["run_id"].isdigit():
        refuse("manifest: run_id must contain decimal digits only")
    expected = {
        "repository": args.expected_repository,
        "candidate_ref": args.expected_ref,
        "source_sha": args.expected_source_sha,
        "workflow_sha": args.expected_workflow_sha,
    }
    for field, wanted in expected.items():
        if value[field] != wanted:
            refuse(f"manifest: {field} mismatch; expected {wanted}, found {value[field]}")
    verify_graph(value, args.repository_root)
    verify_evidence(value, args.evidence_root, "packages", platforms)
    verify_evidence(value, args.evidence_root, "toolchains", platforms)


def verify_targeted(value: dict[str, Any]) -> None:
    # Targeted tests run on Linux only, for a main candidate dispatched at its
    # exact head; they never replace main CI evidence.
    tests = value.get("targeted_tests")
    try:
        valid = targeted_selectors(tests) == tests
    except ValueError:
        valid = False
    if (value.get("test_mode") != "targeted"
            or not valid
            or value.get("candidate_ref") != "refs/heads/main"
            or "ci_run_id" in value
            or value.get("platforms") != ["linux-x86_64"]):
        refuse("manifest: targeted mode must record canonical Linux selectors for a main candidate")


def verify_ci_evidence(value: dict[str, Any], root: Path) -> None:
    run_id = value["ci_run_id"]
    if not isinstance(run_id, str) or not run_id.isdigit():
        refuse("manifest: CI run ID must contain decimal digits only")
    receipt = load_canonical(root / "ci-run.json")
    if (receipt.get("schema") != "tightbeam-candidate-ci/v1"
            or receipt.get("ci_run_id") != run_id
            or receipt.get("repository") != value["repository"]
            or receipt.get("source_sha") != value["source_sha"]
            or not isinstance(value.get("ci_run_attempt"), str)
            or not value["ci_run_attempt"].isdigit()
            or receipt.get("ci_run_attempt") != value["ci_run_attempt"]
            or receipt.get("jobs") != value.get("ci_jobs")
            or value["candidate_ref"] != "refs/heads/main"
            or [job.get("name") for job in receipt.get("jobs", [])] != ["linux", "macos"]):
        refuse("manifest: CI evidence does not bind both suite jobs to this exact main source, run and attempt")


def parser() -> argparse.ArgumentParser:
    top = argparse.ArgumentParser()
    commands = top.add_subparsers(dest="command", required=True)
    create_parser = commands.add_parser("create")
    create_parser.add_argument("--candidate-input", type=Path, required=True)
    create_parser.add_argument("--evidence-root", type=Path, required=True)
    create_parser.add_argument("--workflow-sha", required=True)
    create_parser.add_argument("--run-id", required=True)
    create_parser.add_argument("--ci-run-id", default="")
    create_parser.add_argument("--targeted-tests", type=Path)
    create_parser.add_argument("--output", type=Path, required=True)
    create_parser.add_argument("--platform", choices=("all", *PLATFORMS), default="all")
    create_parser.set_defaults(run=create)
    verify_parser = commands.add_parser("verify")
    verify_parser.add_argument("--manifest", type=Path, required=True)
    verify_parser.add_argument("--evidence-root", type=Path, required=True)
    verify_parser.add_argument("--repository-root", type=Path, required=True)
    verify_parser.add_argument("--expected-repository", required=True)
    verify_parser.add_argument("--expected-ref", required=True)
    verify_parser.add_argument("--expected-source-sha", required=True)
    verify_parser.add_argument("--expected-workflow-sha", required=True)
    verify_parser.add_argument("--platform", choices=("all", *PLATFORMS), default="all")
    verify_parser.set_defaults(run=verify)
    return top


def main() -> int:
    args = parser().parse_args()
    try:
        args.run(args)
    except (OSError, Refusal) as error:
        print(f"release candidate manifest: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
