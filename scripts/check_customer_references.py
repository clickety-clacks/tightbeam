#!/usr/bin/env python3
"""Check A: resolve customer-facing references against a built release package."""
import argparse
import json
import os
import re
import subprocess
import tempfile
import urllib.request
from pathlib import Path

from customer_boundary import finish, package, source_commit, texts

RECORD = re.compile(r'\b(?:wi|asg|att|art|dr|s)_[0-9a-f]{8}(?:-[0-9a-f-]{27,})?\b')
FLAGS = re.compile(r'(?<![\w-])--[a-z][a-z0-9-]*')
COMMAND = re.compile(r'(?<![\w/-])tightbeam\s+([a-z][a-z0-9-]*)([^\n`]*|$)')
URL = re.compile(r'https?://[^\s<>`"\)\]]+')
INCLUDE = re.compile(r'#include\s+"([^"]+)"')
PATH = re.compile(r'`((?:~/|/|\./|\.\./|priv/|docs/|skills/|guidance/|kungfu/)[^`\n]+)`')
LINK = re.compile(r'\[[^\]]*\]\(([^\s)]+)\)')
NAME = re.compile(r'--(archetype|role|bundle|skill|rule)\s+["\']?([a-z][\w.:-]*)')
PROSE_NAME = re.compile(r'\b(archetype|role|bundle|skill|rule)\s+[`"]([a-z][\w.:-]*)[`"]')


def placeholder(value, line=''):
    return ('<' in value or '>' in value or '${' in value or '$' in value or
            bool(re.search(r'\b(?:example|placeholder|e\.g\.)\b', line, re.I)))


def installed_inventory(root, env, room):
    """Exercise the package's real neutral install and each shipped bundle learn.

    This uses Identity's install/learn implementation, also covered by the
    existing Elixir blank-organization tests; it does not reimplement import.
    Each bundle gets a fresh organization, so no private state can resolve it.
    """
    program = '''
    Application.ensure_all_started(:crypto)
    base = System.fetch_env!("CUSTOMER_CHECK_ORG")
    :initialized = Tightbeam.Identity.init!(base)
    for name <- Tightbeam.Identity.available_bundle_names() do
      isolated = Path.join(base, "bundle-" <> name)
      :initialized = Tightbeam.Identity.init!(isolated)
      case Tightbeam.Identity.learn!(isolated, name, "package-check") do
        {:ok, candidate} ->
          {:ok, _} = Tightbeam.Identity.publish_live!(isolated, candidate)
        {:noop, _} -> :ok
        other -> raise "bundle learn failed: #{name}: #{inspect(other)}"
      end
    end
    '''
    run = subprocess.run([str(root / 'release/bin/tightbeam_gateway'), 'eval', program],
                         cwd=room, env={**env, 'CUSTOMER_CHECK_ORG': str(room / 'org')},
                         text=True, capture_output=True)
    if run.returncode:
        raise ValueError('Blank organization install/learn failed: ' + run.stdout + run.stderr)
    return [path for path in (room / 'org').rglob('*') if '.git' not in path.parts]


def check(args, root, report, env, room):
    findings = report['findings']

    def finding(name, quote, reason):
        row = {'file': name, 'quote': quote, 'reason': reason}
        if row not in findings:
            findings.append(row)

    installed = []
    try:
        installed = installed_inventory(root, env, room)
        report['blank_install_passed'] = True
    except (OSError, ValueError) as error:
        report['errors'].append(str(error))
    files = [path for path in root.rglob('*') if path.is_file()] + installed
    names = {kind: set() for kind in ('archetype', 'role', 'bundle', 'skill', 'rule')}
    for path in files:
        for directory, kind in [('archetypes', 'archetype'), ('rules', 'rule'),
                                ('skills', 'skill'), ('kungfu', 'bundle')]:
            if directory in path.parts:
                index = path.parts.index(directory)
                relative = path.parts[index + 1:]
                if relative:
                    name = Path(relative[0]).stem
                    names[kind].add(name)
                    # Bundle-qualified archetype and skill names are public names too.
                    if 'kungfu' in path.parts and kind != 'bundle':
                        bundle = path.parts[path.parts.index('kungfu') + 1]
                        names[kind].add(bundle + '.' + name)
    names['role'] = names['archetype'].copy()
    cli = str(root / 'bin/tightbeam')
    helps = {}

    def help_for(command):
        if command not in helps:
            result = subprocess.run([cli, *([command] if command else []), '--help'],
                                    cwd=room, env=env, text=True, capture_output=True)
            helps[command] = result.stdout if result.returncode == 0 else None
        return helps[command]

    top = help_for('')
    if top is None:
        report['errors'].append('Packaged CLI help failed')
        top = ''
    global_flags = set(FLAGS.findall(top.split('COMMANDS:')[0])) | {'--help', '--version'}
    # Read every command entry in the packaged CLI's help as shipped text too.
    for command in re.findall(r'^  ([a-z][a-z0-9-]*)(?:\s|$)', top, re.M):
        help_for(command)
    material = list(texts(root)) + [('bin/tightbeam --help', top)] + [
        (f'bin/tightbeam {command} --help', value) for command, value in helps.items()
        if command and value]
    report['files_read'] = [name for name, _ in material]
    urls = {}
    for name, content in material:
        source = root / name
        for line in content.splitlines():
            for match in RECORD.finditer(line):
                if not placeholder(match.group(), line):
                    finding(name, match.group(), 'Internal record identifier in shipped text')
            for match in COMMAND.finditer(line):
                command, tail = match.groups()
                if placeholder(command, line):
                    continue
                help_text = help_for(command)
                if help_text is None:
                    finding(name, match.group(), f'Command {command} is absent from packaged CLI help')
                else:
                    for flag in FLAGS.findall(tail):
                        if flag not in help_text and flag not in global_flags:
                            finding(name, match.group(), f'Flag {flag} is absent from packaged CLI help for {command}')
            for match in [*NAME.finditer(line), *PROSE_NAME.finditer(line)]:
                kind, value = match.groups()
                if not placeholder(value, line) and value not in names[kind]:
                    finding(name, match.group(), f'{kind} {value} does not resolve after blank install/learn')
            paths = INCLUDE.findall(line) + PATH.findall(line) + [
                path for path in LINK.findall(line) if not re.match(r'[a-z]+:|#', path)]
            for value in paths:
                value = value.split('#')[0]
                if not value or placeholder(value, line):
                    continue
                candidates = [source.parent / value, root / value]
                # Identity includes and runtime paths may be relative to an installed tree.
                suffix = value.removeprefix('~/.tightbeam/').removeprefix('./')
                resolves = any(path.exists() for path in candidates) or any(
                    path.as_posix().endswith('/' + suffix) for path in files)
                if not resolves:
                    finding(name, value, 'File path/include does not resolve in the package or blank installation')
            for value in URL.findall(line):
                value = value.rstrip('.,;:')
                if placeholder(value, line):
                    continue
                if value not in urls:
                    try:
                        request = urllib.request.Request(value, headers={'User-Agent': 'customer-package-check'})
                        with urllib.request.urlopen(request, timeout=30) as response:
                            final = response.geturl()
                            urls[value] = (None if not re.search(r'/(login|signin|sign-in)(?:[/?]|$)', final)
                                           else 'Link redirects to sign-in')
                    except Exception as error:
                        urls[value] = f'Public link does not resolve without signing in: {error}'
                if urls[value]:
                    finding(name, value, urls[value])
    report['public_links_checked'] = len(urls)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('package', type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--source-commit')
    parser.add_argument('--allowlist', type=Path, default=Path(__file__).resolve().parents[1] /
                        'packaging/customer-boundary-allowlist.json')
    args = parser.parse_args()
    report = {'check': 'A', 'findings': [], 'errors': []}
    with package(args.package) as (root, checksum, kind), tempfile.TemporaryDirectory(
            prefix='customer-reference-') as directory:
        room = Path(directory)
        home = room / 'home'
        home.mkdir()
        env = {key: value for key, value in os.environ.items() if not key.startswith(
            ('TIGHTBEAM_', 'RELEASE_', 'GIT_', 'XDG_')) and key != 'HOME'}
        env.update(HOME=str(home), GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull)
        report.update(package_sha256=checksum, digest_kind=kind,
                      source_commit=args.source_commit or source_commit(root))
        try:
            check(args, root, report, env, room)
        except (OSError, ValueError) as error:
            report['errors'].append(str(error))
    return finish(report, args.allowlist, args.output)


if __name__ == '__main__':
    raise SystemExit(main())
