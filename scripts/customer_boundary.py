#!/usr/bin/env python3
"""Shared package inventory and exact-passage exceptions for release checks."""
import hashlib
import json
import subprocess
import tempfile
from contextlib import contextmanager
from pathlib import Path


def digest(path):
    result = hashlib.sha256()
    with Path(path).open('rb') as source:
        for block in iter(lambda: source.read(1024 * 1024), b''):
            result.update(block)
    return result.hexdigest()


def tree_digest(root):
    result = hashlib.sha256()
    for path in sorted(root.rglob('*')):
        if path.is_file():
            result.update(path.relative_to(root).as_posix().encode() + b'\0')
            result.update(bytes.fromhex(digest(path)))
    return result.hexdigest()


@contextmanager
def package(path):
    path = Path(path).resolve()
    if path.is_dir():
        yield path, tree_digest(path), 'unpacked-tree'
    else:
        with tempfile.TemporaryDirectory(prefix='customer-package-') as directory:
            subprocess.run(['python3', str(Path(__file__).resolve().parents[1] /
                            'packaging/extract-payload.py'), str(path), directory], check=True)
            yield Path(directory) / 'tightbeam', digest(path), 'archive'


def texts(root, skipped=None):
    """Read product text from the package inventory, including new directories.

    Exclude the bundled VM and third-party libraries. Product files are selected
    by ownership, not an extension or maintained list of guidance directories.
    """
    for path in sorted(root.rglob('*')):
        if not path.is_file():
            continue
        relative = path.relative_to(root).as_posix()
        if relative == 'libexec/harklight-agent':
            if skipped is not None:
                skipped.append({'file': relative,
                                'reason': 'Bundled Harklight Agent and its embedded skill are checked by Harklight Agent release checks'})
            continue
        if 'THIRD_PARTY_NOTICES' in path.name:
            if skipped is not None:
                skipped.append({'file': relative, 'reason': 'Third-party dependency license notices'})
            continue
        if relative.startswith('release/erts-'):
            if skipped is not None:
                skipped.append({'file': relative, 'reason': 'Bundled virtual machine, not product text'})
            continue
        if relative.startswith('release/lib/') and not relative.startswith('release/lib/tightbeam-'):
            if skipped is not None:
                skipped.append({'file': relative, 'reason': 'Third-party runtime library'})
            continue
        try:
            value = path.read_text(encoding='utf-8')
            if '\0' not in value:
                yield relative, value
            elif skipped is not None:
                skipped.append({'file': relative, 'reason': 'Binary file (NUL bytes)'})
        except UnicodeError:
            if skipped is not None:
                skipped.append({'file': relative, 'reason': 'Not UTF-8 text'})
            continue


def source_commit(root):
    for name in ('release-provenance.json', 'setup-build.json'):
        path = root / name
        if path.exists():
            value = json.loads(path.read_text())
            for key in ('commit', 'candidate_sha', 'source_commit', 'source_sha'):
                if value.get(key):
                    return value[key]
    raise ValueError('Package has no source commit; supply --source-commit')


def finish(report, allowlist, output, redact=lambda value: value):
    entries = json.loads(Path(allowlist).read_text())['entries']
    for entry in entries:
        if not all(entry.get(key) for key in ('file', 'quote', 'reason', 'approved_by')):
            raise ValueError('Allowlist entries need file, quote, reason and approved_by')
    for finding in report['findings']:
        entry = next((entry for entry in entries if entry['file'] == finding['file']
                      and entry['quote'] == finding['quote']), None)
        finding['allowlisted'] = entry is not None
        if entry:
            finding['approval'] = redact(entry)
    report['clean'] = not report.get('errors') and not any(
        not finding['allowlisted'] for finding in report['findings'])
    Path(output).parent.mkdir(parents=True, exist_ok=True)
    Path(output).write_text(json.dumps(report, indent=2) + '\n')
    print(f"Check {report['check']}: {'clean' if report['clean'] else 'blocked'}; report: {output}")
    return 0 if report['clean'] else 1
