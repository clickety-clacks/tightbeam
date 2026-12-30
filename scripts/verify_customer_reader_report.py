#!/usr/bin/env python3
"""Combine release-owner Check B reports, or check them against sealed stage bytes."""
import argparse
import json
import sys
import urllib.request
from pathlib import Path

from customer_boundary import digest


def verify(report, payload, tag, commit, allowlist):
    if report['tag'] != tag or str(report['build']) != tag.rsplit('+', 1)[-1]:
        raise ValueError('Check B report tag/build differs from the release being promoted')
    if report['source_commit'] != commit:
        raise ValueError('Check B report source commit differs from the candidate')
    checksums = {}
    for line in (payload / 'release/SHA256SUMS').read_text().splitlines():
        checksum, name = line.split(maxsplit=1)
        if name.endswith('.tgz'):
            checksums[name.removeprefix('*')] = checksum
    packages = {row['file']: row for row in report['packages']}
    if not checksums or set(packages) != set(checksums) or len(packages) != len(report['packages']):
        raise ValueError('Check B report must cover every sealed native package exactly once')
    entries = json.loads(allowlist.read_text())['entries']
    for entry in entries:
        if not all(entry.get(key) for key in ('file', 'quote', 'reason', 'approved_by')):
            raise ValueError('Allowlist entry is missing file, quote, reason or approved_by')
    open_findings = []
    unclean = []
    for name, checksum in checksums.items():
        row = packages[name]
        reading = row['report']
        if (row['sha256'] != checksum or reading['package_sha256'] != checksum or
                digest(payload / 'release' / name) != checksum):
            raise ValueError(f'Check B report does not identify the sealed bytes: {name}')
        if (reading['check'] != 'B' or reading['digest_kind'] != 'archive' or
                reading['source_commit'] != commit or reading.get('blankness_passed') is not True):
            raise ValueError(f'Check B report has no context-blank archive read for {name}')
        if not reading.get('reader_command') or not reading.get('reader_model'):
            raise ValueError(f'Check B report is missing its reader identity: {name}')
        if reading.get('errors') or any(not call.get('recovered') for call in reading.get('calls', [])):
            raise ValueError(f'Check B reader calls failed for {name}: {reading.get("errors", [])}')
        if reading.get('clean') is not True:
            unclean.append(name)
        for finding in reading['findings']:
            approved = any(entry['file'] == finding['file'] and entry['quote'] == finding['quote']
                           for entry in entries)
            if finding.get('quote_exact') is False or not approved:
                open_findings.append(f'{name}: {finding["file"]}: {finding["quote"]}: {finding["reason"]}')
    if open_findings:
        raise ValueError('Check B has open findings:\n' + '\n'.join(open_findings))
    if unclean:
        raise ValueError('Check B report is not clean: ' + ', '.join(unclean))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    combine = commands.add_parser('combine', help='Assemble one promotion report from native package reads')
    combine.add_argument('--tag', required=True)
    combine.add_argument('--output', required=True, type=Path)
    combine.add_argument('reports', nargs='+', type=Path)
    gate = commands.add_parser('verify', help='Require matching sealed packages and no open findings')
    gate.add_argument('--payload', required=True, type=Path)
    gate.add_argument('--tag', required=True)
    gate.add_argument('--source-commit', required=True)
    source = gate.add_mutually_exclusive_group(required=True)
    source.add_argument('--report-json')
    source.add_argument('--report-url')
    gate.add_argument('--report-sha256')
    gate.add_argument('--output', required=True, type=Path)
    gate.add_argument('--allowlist', type=Path, default=Path(__file__).resolve().parents[1] /
                      'packaging/customer-boundary-allowlist.json')
    args = parser.parse_args()
    try:
        if args.command == 'combine':
            readings = [json.loads(path.read_text()) for path in args.reports]
            report = {'tag': args.tag, 'build': args.tag.rsplit('+', 1)[-1],
                      'source_commit': readings[0]['source_commit'], 'packages': [
                          {'file': row['package_file'], 'sha256': row['package_sha256'], 'report': row}
                          for row in readings]}
        else:
            if args.report_url:
                if not args.report_sha256:
                    raise ValueError('A report URL requires its SHA-256')
                with urllib.request.urlopen(args.report_url, timeout=30) as response:
                    raw = response.read()
                import hashlib
                if hashlib.sha256(raw).hexdigest() != args.report_sha256:
                    raise ValueError('Downloaded Check B report SHA-256 differs from dispatch input')
            else:
                raw = args.report_json.encode()
            report = json.loads(raw)
            args.output.parent.mkdir(parents=True, exist_ok=True)
            args.output.write_text(json.dumps(report, indent=2) + '\n')
            verify(report, args.payload, args.tag, args.source_commit, args.allowlist)
        args.output.write_text(json.dumps(report, indent=2) + '\n')
        print(f'Check B promotion report: {args.command} succeeded')
        return 0
    except (OSError, ValueError, KeyError, TypeError, IndexError) as error:
        print(f'Check B promotion refused: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
