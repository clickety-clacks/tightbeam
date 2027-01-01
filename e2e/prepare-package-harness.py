"""Stage the package's native journey beside the archive, outside the install payload."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile


def portable(member):
    member.uid = member.gid = 0
    member.uname = member.gname = ""
    return member


def source_files():
    # Preserve local edits to tracked sources without scooping up build products
    # or developer state left in a checkout.
    if Path(".git").exists():
        files = subprocess.check_output(["git", "ls-files", "-z"]).split(b"\0")
        return [Path(os.fsdecode(name)) for name in files if name and os.path.lexists(name)]

    # Source distributions have no Git index. Select the native harness inputs
    # and omit the dependencies and compiler output produced during assembly.
    paths = [Path(name) for name in (
        "mix.exs", "mix.lock", ".tool-versions", "rust-toolchain.toml",
        "cli/Cargo.toml", "cli/Cargo.lock", "native/topline_unicode/Cargo.toml",
        "native/topline_unicode/Cargo.lock", "guidance-last-updated.txt",
        "test/known_models_site_pull_test.py",
        ".github/workflows/publish-release.yml",
        ".github/workflows/release-candidate.yml",
    )]
    for name in ("config", "lib", "native/topline_unicode/src", "priv", "e2e",
                 "scripts", "packaging", "compat/harklight", "test/support", "test/fixtures", "docs", "identity"):
        for path in Path(name).rglob("*"):
            if path.is_symlink() or path.is_file():
                if "__pycache__" not in path.parts and path.suffix not in (".so", ".dylib"):
                    paths.append(path)
    return paths


def prepare(package):
    out = package.parent / "e2e"
    out.mkdir(exist_ok=True)
    with tarfile.open(out / "source.tar.gz", "w:gz", compresslevel=1) as archive:
        for path in source_files():
            archive.add(path, recursive=False, filter=portable)
    for artifact, marker in [(package, "package-sha256"), (out / "source.tar.gz", "source-sha256")]:
        digest = hashlib.sha256()
        with artifact.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        (out / marker).write_text(digest.hexdigest() + "\n")
    (out / "package-name").write_text(package.name + "\n")
    shutil.copyfile("e2e/package-run.sh", out / "run")
    print(f"Package journeys: sh {out}/run COMPONENT PLATFORM [runner options]")


if __name__ == "__main__":
    prepare(Path(sys.argv[1]))
