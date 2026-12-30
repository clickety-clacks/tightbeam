#!/usr/bin/env python3
"""Check B: read built customer text with an isolated, context-blank model."""
import argparse
import json
import os
import shlex
import subprocess
import tempfile
from pathlib import Path

from customer_boundary import finish, package, source_commit, texts

SYSTEM = ('You review text that ships inside a software product to every customer who installs it. '
          'You have never heard of the company that makes the product and you know nothing '
          'about how that company works internally. You know only what is in this message.')
QUESTION = '''Below is a file that is packaged with the product and installed on every customer's machine. Customers are other companies and individuals with their own projects, machines, tools and people. Text in this file is read and followed by the customer's own AI agents.

Find any text that would not make sense, would not apply, or could not be followed in a customer's installation because it is really about the author's own organization. Examples of what to look for:
- a rule or instruction scoped to particular named projects or products as if they were the reader's own work
- a specific project, repository, person, machine, file, version, commit or record given as fact rather than as a clearly marked placeholder or example
- a tool, service, path, runner or procedure that the customer would not have from installing this product
- a statement that assumes how the reader's organization is arranged

Naming the product itself, its own commands, and integrations it documents publicly is fine. General opinions and defaults are fine.

Answer with JSON only, no prose and no code fence:
{"org_specific": true|false, "findings": [{"quote": "<exact text>", "why": "<one sentence>"}]}
'''


class NonBlankReader(Exception):
    pass


def reader(command, prompt, validate, errors, label, rejected=None):
    # One retry: a provider failure is evidence of a failed call, never a clean read.
    for attempt in range(1, 3):
        value = None
        try:
            with tempfile.TemporaryDirectory(prefix='customer-reader-') as room:
                env = {key: value for key, value in os.environ.items() if not key.startswith(
                    ('TIGHTBEAM_', 'CLAUDE_', 'CODEX_', 'ORG_'))}
                result = subprocess.run(command, input=prompt, text=True, capture_output=True,
                                        cwd=room, env=env)
            if result.returncode:
                detail = (result.stderr + '\n' + result.stdout).strip()
                for term in json.loads(os.environ.get('CUSTOMER_READER_BLANK_TERMS', '[]')):
                    detail = detail.replace(term, '[private term]')
                raise ValueError(f'reader exited {result.returncode}: {detail}')
            value = json.loads(result.stdout)
            validate(value)
            for call in errors:
                if call['file'] == label:
                    call['recovered'] = True
            return value
        except (OSError, ValueError, TypeError, KeyError) as error:
            call = {'file': label, 'attempt': attempt, 'error': str(error), 'recovered': False}
            if rejected is not None and isinstance(value, dict):
                raw = value.get('findings')
                if isinstance(raw, list):
                    call['findings'] = raw
                    findings = [
                        {'quote': item['quote'], 'why': item.get('why') or 'Reader supplied no reason'}
                        for item in raw if isinstance(item, dict) and
                        isinstance(item.get('quote'), str) and item['quote']]
                    if findings:
                        rejected.append({'findings': findings})
            errors.append(call)
            print(f'{label}: reader attempt {attempt} failed: {error}', flush=True)
    return None


def validate_findings(value):
    if type(value['org_specific']) is not bool or not isinstance(value['findings'], list):
        raise ValueError('Expected org_specific boolean and findings array')
    if value['org_specific'] != bool(value['findings']):
        raise ValueError('org_specific disagrees with findings')
    for finding in value['findings']:
        if not isinstance(finding['quote'], str) or not finding['quote'] or not finding['why']:
            raise ValueError('Each finding needs an exact quote and reason')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('package', type=Path)
    parser.add_argument('--readme', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--source-commit')
    parser.add_argument('--model', default='claude-sonnet-5-6')
    parser.add_argument('--reader-command', default=os.environ.get('CUSTOMER_READER_COMMAND'),
                        help='argv parsed with shlex, receives prompt on stdin; must isolate its model')
    parser.add_argument('--allowlist', type=Path, default=Path(__file__).resolve().parents[1] /
                        'packaging/customer-boundary-allowlist.json')
    args = parser.parse_args()
    terms = json.loads(os.environ.get('CUSTOMER_READER_BLANK_TERMS', '[]'))
    if not isinstance(terms, list) or not terms or not all(isinstance(x, str) and x for x in terms):
        parser.error('Set CUSTOMER_READER_BLANK_TERMS to a JSON array of private terms at runtime')
    command = shlex.split(args.reader_command) if args.reader_command else [
        'claude', '-p', '--model', args.model, '--system-prompt', SYSTEM,
        '--setting-sources', '', '--strict-mcp-config', '--tools', '',
        '--disable-slash-commands', '--no-session-persistence']
    report = {'check': 'B', 'reader_command': command, 'reader_model': args.model,
              'package_file': args.package.name, 'findings': [], 'errors': [], 'calls': [],
              'files_read': [], 'skipped_files': []}
    with package(args.package) as (root, checksum, kind):
        report.update(package_sha256=checksum, digest_kind=kind,
                      source_commit=args.source_commit or source_commit(root))

        def blank(value):
            if not isinstance(value, dict):
                raise ValueError('Blankness response must be a JSON object')
            if value.get('tools') != [] or value.get('known_terms') != []:
                raise NonBlankReader('Reader is not blank: tools or private organization knowledge present')

        prompt = ('Before reading any product text, list all tools available to you and any '
                  'terms in this list you already know as facts about the author organization. '
                  'Do not guess from their spelling. Return JSON only: '
                  '{"tools": [], "known_terms": [], "checked_terms": [all supplied terms]}.\n' +
                  json.dumps(terms))
        try:
            result = reader(command, prompt, blank, report['calls'], 'blankness')
        except NonBlankReader as error:
            print(str(error), flush=True)
            report['errors'].append(str(error))
            result = None
        if result is None:
            report['errors'].append('Reader blankness check failed; no product text was read')
        else:
            report['blankness_passed'] = True  # Private terms never enter the report.
            material = list(texts(root, report['skipped_files']))
            # Help is customer text embedded in the packaged executable. Collect
            # it without a gateway or organization; the reader still gets no tools.
            with tempfile.TemporaryDirectory(prefix='customer-help-') as directory:
                help_env = {'HOME': directory, 'PATH': os.environ.get('PATH', ''), 'LANG': 'C.UTF-8'}
                try:
                    help_run = subprocess.run([str(root / 'bin/tightbeam'), '--help'],
                                              cwd=directory, env=help_env, text=True, capture_output=True)
                    if help_run.returncode:
                        report['errors'].append('Packaged CLI help failed: ' + help_run.stderr)
                    else:
                        material.append(('bin/tightbeam --help', help_run.stdout))
                except OSError as error:
                    report['errors'].append('Packaged CLI help failed: ' + str(error))
            inventory = '\n'.join(name for name, _ in material)
            context = ('The product is described publicly like this:\n<public-readme>\n' +
                       args.readme.read_text() + '\n</public-readme>\n<package-files>\n' +
                       inventory + '\n</package-files>\n\n')
            for name, content in material:
                print(f'Reading {name}', flush=True)
                report['files_read'].append(name)
                rejected = []

                def validate(value):
                    validate_findings(value)
                    if any(item['quote'] not in content for item in value['findings']):
                        raise ValueError('Reader quote is not an exact passage; response retained')

                result = reader(command, context + QUESTION + '\nFile path in the package: ' + name +
                                '\n<file>\n' + content +
                                '\n</file>\n', validate, report['calls'], name, rejected)
                if result is None:
                    report['errors'].append(f'Reader failed for {name}')
                # A valid retry recovers the call, not passages already flagged.
                # Keep rejected findings blocking even if the retry says clean.
                readings = [(response, False) for response in rejected]
                if result is not None:
                    readings.append((result, True))
                for response, exact in readings:
                    for item in response['findings']:
                        report['findings'].append({'file': name, 'quote': item['quote'],
                                                   'reason': item['why'], 'quote_exact': exact})
    return finish(report, args.allowlist, args.output)


if __name__ == '__main__':
    raise SystemExit(main())
