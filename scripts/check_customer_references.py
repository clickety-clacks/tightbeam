#!/usr/bin/env python3
"""Check A: resolve customer-facing references against a built release package."""
import argparse
import ast
import ipaddress
import json
import os
import re
import subprocess
import tempfile
import urllib.request
from urllib.parse import urlsplit
from pathlib import Path

from customer_boundary import finish, package, source_commit, texts
from verify_shipped_privacy import WORD, digest

RECORD = re.compile(r'\b(?:wi|asg|att|art|dr|s)_[0-9a-f]{8}(?:-[0-9a-f-]{27,})?\b')
FLAGS = re.compile(r'(?<![\w-])--[a-z][a-z0-9-]*')
COMMAND = re.compile(r'(?<![\w/-])tightbeam\s+([a-z][a-z0-9-]*)([^\n`]*|$)')
URL = re.compile(r'''https?://(?:<[^>\s]+>|[^\s<>`"'\)\]])+''')
INCLUDE = re.compile(r'#include\s+"([^"]+)"')
PATH = re.compile(r'`((?:~/|/|\./|\.\./|priv/|docs/|skills/|guidance/|kungfu/)[^`\n]+)`')
LINK = re.compile(r'\[[^\]]*\]\(([^\s)]+)\)')
NAME = re.compile(r'--(archetype|role|bundle|skill|rule)\s+["\']?([a-z][\w.:-]*)')
PROSE_NAME = re.compile(r'\b(archetype|role|bundle|skill|rule)\s+[`"]([a-z][\w.:-]*)[`"]')
# SHA-256 of case-folded private host names, the inventory Harklight's Check A
# also uses, so both products refuse the same names. Hashes keep names private.
PRIVATE_HOSTS = {
    '2c8c4f00dee0bb25cb5cda2ef243456e7fa9a11dbb37a24b159d3c35177a0393',
    '34831eccb70007e3ed06bb8ba0e2c80e661c440d09fb6513c96cd1fdeb5c57cc',
    '425f582e5c8a6b5a980f2cfe36b5f057b8052c7ba70ff2c9802c8f5ccf2178af',
    '833dc869548f1c4cf789a9fed733def2aae92697070cb31066b883ea6f91d4aa',
    '8b3d8d8d557b66d3a2524117171e1ad4cb6affb18b29f5ef2196755736d649ef',
    'b6ff9914366deb5d4d4a43d7d44c85ec462977d28600694816168ff707ade897',
    'c0d93ea09e20eb4c5ca5b8f26dead01bd67c5599fadc8ceb44ba7e24d48722fc',
    'c6c2307ac025abfed680cb646bc38ca3c3d6e02662a0f2faa143dcff22268a49',
    'c9bc5884fe86a6255d97633cb65e61d4a73f7eca69206fdfdc692d5bc6c6ec67',
    'd2f447346a412ee95872a46a3e2fa1348d08af52ff6ab3edd4dc48ed30c8660a',
    'e5f3fb38acf855bcada5710aad0bb6ef29e18a4a71e646df138d4e0fa88c66c2',
    'fe05771a3d1c86c1f2849cb099d8f5377f65e461ba999dbacf8337cdd501743e',
}


def redact(value):
    """Replace private host tokens in report values, so no field discloses one."""
    if isinstance(value, str):
        return WORD.sub(lambda match: f'<private host {digest(match.group())[:12]}>'
                        if digest(match.group()) in PRIVATE_HOSTS else match.group(), value)
    if isinstance(value, list):
        return [redact(item) for item in value]
    if isinstance(value, dict):
        return {key: redact(item) for key, item in value.items()}
    return value


def placeholder(value, line=''):
    # Examples can contain real leaks. Exempt only a placeholder token itself.
    return bool(re.search(r'<[^>]*>|\$\{[^}]+\}|\{[^}]+\}|\$[A-Za-z_][A-Za-z_0-9]*', value))


def reference_lines(name, content):
    """Source strings are code, not prose links or command invocations.

    Human comments and Python docstrings are still customer text. Literal shell
    invocations are checked as commands. All bytes are scanned for record IDs.
    """
    suffix = Path(name).suffix
    source = content.startswith('#!') or suffix in {'.py', '.sh', '.cjs', '.js'}
    if suffix in {'.json', '.app', '.rel', '.config', '.args'}:
        return []
    if not source:
        return content.splitlines()
    lines = [line.lstrip()[1:].strip() for line in content.splitlines()
             if line.lstrip().startswith('#') and not line.startswith('#!')]
    if 'python' in content.splitlines()[0] or suffix == '.py':
        try:
            tree = ast.parse(content)
            for node in ast.walk(tree):
                if isinstance(node, (ast.Module, ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                    lines.extend((ast.get_docstring(node) or '').splitlines())
        except SyntaxError:
            pass
    lines.extend(line for line in content.splitlines()
                 if re.match(r'^\s*(?:exec\s+)?tightbeam\s+', line))
    return lines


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
    Tightbeam.Identity.snapshot!(base, "default", :codex)
    for name <- Tightbeam.Identity.available_bundle_names() do
      isolated = Path.join(base, "bundle-" <> name)
      :initialized = Tightbeam.Identity.init!(isolated)
      case Tightbeam.Identity.learn!(isolated, name, "package-check") do
        {:ok, candidate} ->
          {:ok, _} = Tightbeam.Identity.publish_live!(isolated, candidate)
        {:noop, _} -> :ok
        other -> raise "bundle learn failed: #{name}: #{inspect(other)}"
      end
      for archetype <- Tightbeam.Identity.bundle_archetype_names!(isolated, name) do
        Tightbeam.Identity.snapshot!(isolated, archetype, :codex)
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
            if command in {'help', 'version'}:
                # These aliases are described in the top-level help footer;
                # they have no separate command-help entry.
                helps[command] = helps.get('')
                return helps[command]
            result = subprocess.run([cli, *(['help', command] if command else ['--help'])],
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
        if command != 'tightbeam':
            help_for(command)
    material = list(texts(root, report['skipped_files'])) + [('bin/tightbeam --help', top)] + [
        (f'bin/tightbeam {command} --help', value) for command, value in helps.items()
        if command and value]
    report['files_read'] = [name for name, _ in material]
    urls = {}
    for name, content in material:
        source = root / name
        code_fence = False
        for line in content.splitlines():
            for match in RECORD.finditer(line):
                finding(name, match.group(), 'Internal record identifier in shipped text')
            # Whole tokens only, so a longer word containing a name stays valid.
            # The quote names the digest, not the name, so reports stay private.
            for match in WORD.finditer(line):
                token_hash = digest(match.group())
                if token_hash in PRIVATE_HOSTS:
                    finding(name, f'private host name ({token_hash[:12]})', 'Internal host name in shipped text')
        for line in reference_lines(name, content):
            if line.lstrip().startswith('```'):
                code_fence = not code_fence
            command_spans = []
            for match in COMMAND.finditer(line):
                command, tail = match.groups()
                if placeholder(command, line):
                    continue
                # A command is a literal/code invocation or a known CLI name;
                # merely saying what the product "can" do is not an invocation.
                prefix = line[:match.start()].rstrip()
                if prefix.rfind('<') > prefix.rfind('>'):
                    continue  # The mention is inside one placeholder token.
                literal = (prefix.endswith('`') or prefix == 'exec' or
                           bool(re.search(r'\b(?:run|invoke|execute|use)\s*$', prefix)) or
                           (not prefix and (code_fence or line.startswith('    ') or
                                            content.startswith('#!'))))
                help_text = help_for(command)
                if help_text is None and not literal:
                    continue
                command_spans.append(match.group())
                if help_text is None:
                    finding(name, match.group(), f'Command {command} is absent from packaged CLI help')
                else:
                    for flag in FLAGS.findall(tail):
                        if flag not in set(FLAGS.findall(help_text)) and flag not in global_flags:
                            finding(name, match.group(), f'Flag {flag} is absent from packaged CLI help for {command}')
            flag_names = [match for span in command_spans for match in NAME.finditer(span)]
            for match in [*flag_names, *PROSE_NAME.finditer(line)]:
                kind, value = match.groups()
                if kind == 'role' and any(span.startswith('tightbeam transcript') for span in command_spans):
                    continue  # Transcript message roles are filters, not organization offices.
                if not placeholder(value, line) and value not in names[kind]:
                    finding(name, match.group(), f'{kind} {value} does not resolve after blank install/learn')
            paths = INCLUDE.findall(line) + PATH.findall(line) + [
                path for path in LINK.findall(line) if not re.match(r'[a-z]+:|#', path)]
            for value in paths:
                value = value.split('#')[0]
                if not value or placeholder(value, line):
                    continue
                if value.startswith('/') and (('?' in value) or
                        ('/' not in value[1:] and not Path(value).suffix) or ' ' in value):
                    continue  # Slash commands and HTTP routes are not file paths.
                candidates = [source.parent / value, root / value]
                # Identity includes and runtime paths may be relative to an installed tree.
                suffix = value.removeprefix('~/.tightbeam/').removeprefix('./')
                resolves = any(path.exists() for path in candidates) or any(
                    path.as_posix().endswith('/' + suffix) for path in files)
                if not resolves:
                    finding(name, value, 'File path/include does not resolve in the package or blank installation')
            for value in URL.findall(line):
                value = value.rstrip('.,;:')
                if placeholder(value, line) or '\\' in value:
                    continue
                host = urlsplit(value).hostname
                if host and any(host == domain or host.endswith('.' + domain)
                                for domain in ('example.org', 'example.com', 'example.net')):
                    continue  # Reserved documentation domains are placeholder tokens.
                local = host == 'localhost'
                try:
                    local = local or ipaddress.ip_address(host).is_loopback
                except ValueError:
                    pass
                if local:
                    report['runtime_references'].append({'file': name, 'quote': value,
                        'reason': 'Loopback service address, not a public-web link'})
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
    report = {'check': 'A', 'findings': [], 'errors': [], 'skipped_files': [], 'runtime_references': []}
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
    # Redact before allowlist matching, so an entry quotes the report's text;
    # the approval attached to a finding is redacted too.
    return finish(redact(report), args.allowlist, args.output, redact)


if __name__ == '__main__':
    raise SystemExit(main())
