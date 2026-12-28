"""Admit the pinned archive and verify the extracted package used by workers."""

import hashlib
from pathlib import Path
import tarfile


CLI_VERSION = "0.1.18"
PACKAGE_SHA256 = "c06828eeea4f1d2c173ba85329da5cc288225d69acc70adf43cf7c3f22dc4e82"
CLI_SHA256 = "0090930cfeba6118a73673d22766136b683183285280b09bcf0ad3d91f3f1e5c"


def digest(stream):
    value = hashlib.sha256()
    while block := stream.read(1024 * 1024):
        value.update(block)
    return value.hexdigest()


def verify(archive, package):
    package = Path(package).resolve()
    with Path(archive).open("rb") as stream:
        actual = digest(stream)
    if actual != PACKAGE_SHA256:
        raise ValueError("runtime_package_archive_mismatch")
    names = set()
    with tarfile.open(archive, "r:gz") as source:
        for item in source:
            if item.isdir():
                continue
            relative = Path(item.name).relative_to("tightbeam")
            if ".." in relative.parts or relative.is_absolute() or str(relative) in names:
                raise ValueError("runtime_package_member_invalid")
            names.add(str(relative))
            path = package / relative
            if item.issym():
                if not path.is_symlink() or str(path.readlink()) != item.linkname:
                    raise ValueError("runtime_package_symlink_mismatch")
            elif item.isfile():
                if path.is_symlink() or not path.is_file() or (path.stat().st_mode & 0o777) != (item.mode & 0o777):
                    raise ValueError("runtime_package_file_mismatch")
                with source.extractfile(item) as original, path.open("rb") as extracted:
                    if digest(original) != digest(extracted):
                        raise ValueError("runtime_package_content_mismatch")
            else:
                raise ValueError("runtime_package_member_unsupported")
    found = {str(path.relative_to(package)) for path in package.rglob("*") if path.is_file() or path.is_symlink()}
    if names != found:
        raise ValueError("runtime_package_inventory_mismatch")
    return {"archive_sha256": actual, "extracted_members": len(names), "cli_version": CLI_VERSION}
