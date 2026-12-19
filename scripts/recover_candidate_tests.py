#!/usr/bin/env python3
"""Request and execute targeted tests in an original release-candidate run.

The targeted-request and targeted-execute commands serve test_mode=targeted
main candidates: they run exactly the named selectors on Linux, with the same
selector validation, and need not match a prior failure."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from zipfile import ZipFile

WORKFLOW = '.github/workflows/release-candidate.yml'
PLATFORMS = ('linux-x86_64', 'darwin-aarch64')
SELECTOR = re.compile(r'test/[A-Za-z0-9_./-]+\.exs:[1-9][0-9]*')
CARGO_SELECTOR = re.compile(r'[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)*')
GATE = 'Run authoritative gates'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def api(path, method='GET'):
    return subprocess.check_output(['gh', 'api', '--method', method, path])


def api_json(path):
    return json.loads(api(path))


def pages(path, field):
    rows = []
    page = 1
    while True:
        batch = api_json(f'{path}{"&" if "?" in path else "?"}per_page=100&page={page}')[field]
        rows.extend(batch)
        if len(batch) < 100:
            return rows
        page += 1


def write_json(path, value):
    Path(path).write_text(json.dumps(value, sort_keys=True, indent=2) + '\n')


def selectors(value):
    require(isinstance(value, list) and value, 'each failed platform needs specific test selectors')
    require(all(isinstance(s, str) and
                ((SELECTOR.fullmatch(s) and '..' not in s.split('/')) or CARGO_SELECTOR.fullmatch(s))
                for s in value), 'tests must be test/*.exs:line selectors or exact cargo test names')
    require(len(value) == len(set(value)), 'duplicate test selectors')
    return sorted(value)


def log_text(log):
    # The Actions step log is timestamped and may contain ANSI colour sequences.
    text = re.sub(r'\x1b\[[0-9;]*m', '', log)
    return re.sub(r'^\ufeff?\d{4}-\d\d-\d\dT\S+Z ', '', text, flags=re.M)


STAMP = r'^\ufeff?\d{4}-\d\d-\d\dT\S+Z '


def gate_log(job_log, workflow):
    """Cut the gate step's text out of its job's log.

    A job log is its steps' logs in order. The gate's text starts at the
    runner's `Run <first script line>` header and ends at the runner's exit
    line. Step output can print lines like either, so take the first such
    header and the last exit line: a wrong cut can only add text, and the gate
    checks refuse added text (a second exit line, or anything after Cargo's
    summary) just as they would refuse it inside the step itself."""
    step = workflow.split(f'      - name: {GATE}\n', 1)[-1].split('\n      - ', 1)[0]
    script = re.search(r'^        run: \|\n +(\S[^\n]*)$', step, re.M)
    start = script and re.search(STAMP + re.escape(f'##[group]Run {script[1]}') + '$', job_log, re.M)
    require(start, 'failed job did not reach authoritative gates')
    exits = re.compile(STAMP + r'##\[error\]Process completed with exit code \d+\.$\n?', re.M)
    end = max((line.end() for line in exits.finditer(job_log, start.start())), default=len(job_log))
    return job_log[start.start():end]


def gate_failures(log):
    text = log_text(log)
    exits = re.findall(r'^##\[error\]Process completed with exit code (\d+)\.$', text, re.M)
    require(exits in (['2'], ['101']),
            'the gate did not end with an ordinary ExUnit (exit 2) or cargo (exit 101) test failure')
    if exits == ['2']:
        # An ExUnit assertion can quote Cargo output. Classify by the actual
        # gate exit and validate its completed ExUnit summary as before.
        return {'tests': selectors(exunit_failures(text)), 'cargo_targets': {}}
    tests = []
    if re.search(r'^Finished in ', text, re.M):
        tests = exunit_failures(text, allow_passed=True)
    # --no-fail-fast finishes all targets and reports an aggregate after the
    # per-target rerun hints. A fail-fast run lacks that coverage evidence.
    aggregate = re.search(r'^error: (\d+) targets? failed:\n((?:    `[^`]+`\n)+)', text, re.M)
    require(aggregate is not None, 'missing completed cargo target aggregate; fail-fast runs cannot be recovered')
    completed = re.findall(r'^    `([^`]+)`$', aggregate[2], re.M)
    body, tail = text[:aggregate.start()], text[aggregate.end():]
    require(re.fullmatch(r'\s*##\[error\]Process completed with exit code 101\.\s*', tail) is not None,
            'cargo output after target aggregate is incomplete or unaccounted')
    blocks = re.split(r'^error: test failed, to rerun pass `([^`]+)`$', body, flags=re.M)
    hints = blocks[1::2]
    require(len(hints) == int(aggregate[1]) and sorted(hints) == sorted(completed),
            'cargo target aggregate differs from reported target failures')
    require(not re.search(r'^(?:##\[error\])?error(?:\[|:)',
                          re.sub(r'^error: test failed, to rerun pass `[^`]+`$', '', body, flags=re.M), re.M),
            'compile, build or setup errors cannot be recovered')
    targets = {}
    accounted = []
    for block, target in zip(blocks[::2], hints):
        require(re.fullmatch(r'--(?:bin|test) [\w-]+|--lib', target), 'unsupported cargo test target')
        summaries = re.findall(r'^test result: FAILED\. \d+ passed; (\d+) failed;[^\n]*$', block, re.M)
        listed = re.findall(r'^failures:\n\n?((?:    [^\n]+\n)+)\ntest result: FAILED\.', block, re.M)
        names = re.findall(r'^test (\S+) \.\.\. FAILED$', block, re.M)
        require(len(summaries) == len(listed) == 1 and int(summaries[0]) > 0,
                'missing completed cargo suite: compile errors and crashes cannot be recovered')
        failures = [line.strip() for line in listed[0].splitlines()]
        require(len(names) == int(summaries[0]) and sorted(names) == sorted(failures),
                'cargo failure list is incomplete or contains a non-test failure')
        for name in selectors(failures):
            require(name not in targets, 'ambiguous cargo test name across targets')
            targets[name] = target.split()
        accounted.extend(names)
    require(sorted(re.findall(r'^test (\S+) \.\.\. FAILED$', body, re.M)) == sorted(accounted) and
            len(re.findall(r'^test result: FAILED\.', body, re.M)) == len(hints) and
            not re.search(r'^failures:', blocks[-1], re.M),
            'cargo failure list is incomplete or contains unaccounted trailing failures')
    tests.extend(targets)
    return {'tests': selectors(tests), 'cargo_targets': targets}


def exunit_failures(text, allow_passed=False):
    summaries = re.findall(r'^(?:\d+ doctests?, )?\d+ tests?, (\d+) failures?([^\n]*)$', text, re.M)
    require(len(summaries) == 1 and (allow_passed or int(summaries[0][0]) > 0) and
            re.search(r'^Finished in .+ seconds ', text, re.M),
            'missing completed ExUnit suite: compile errors and crashes cannot be recovered')
    require(re.fullmatch(r'(?:, \d+ skipped)?(?: \(\d+ excluded\))?', summaries[0][1]) is not None,
            'ExUnit summary contains invalid or unsupported results; only skipped and excluded are recoverable')
    entries = re.findall(r'^  \d+\) ([^\n]+)$', text, re.M)
    require(all(re.match(r'(?:test|doctest) ', entry) for entry in entries),
            'module or setup_all failure cannot be recovered with named tests')
    failures = re.findall(r'^  (\d+)\) (?:test|doctest) [^\n]+\n(?:##\[error\])?\s*(test/[^\s:]+\.exs:[1-9][0-9]*)\s*$',
                          text, re.M)
    count = int(summaries[0][0])
    require([int(n) for n, _ in failures] == list(range(1, count + 1)),
            'failure list is incomplete or contains a non-test failure')
    return [selector for _, selector in failures]


def failed_tests(log):
    return gate_failures(log)['tests']


def cargo_test_passed(log, test):
    text = log_text(log)
    return bool(re.search(r'^test ' + re.escape(test) + r' \.\.\. ok$', text, re.M) and
                re.search(r'^test result: ok\. 1 passed; 0 failed; 0 ignored; 0 measured; '
                          r'\d+ filtered out; finished in .+$', text, re.M))


def validate(run, jobs, logs, requested, repository, branch, sha, workflow=None):
    require(run['path'] == WORKFLOW and run['repository']['full_name'] == repository,
            'prior run is not this repository release-candidate workflow')
    require(run['status'] == 'completed' and run['conclusion'] == 'failure',
            'prior run must be a completed failed candidate')
    require(run['head_sha'] == sha and run['head_branch'] == branch,
            'prior run must have the exact candidate commit and branch')
    require(isinstance(requested, dict) and requested and set(requested) <= set(PLATFORMS),
            'recovery_tests must map failed platforms to test selector lists')
    requested = {platform: selectors(tests) for platform, tests in requested.items()}
    # A skipped matrix job keeps its unexpanded name, so skipped jobs may share one.
    ran = [job for job in jobs if job['conclusion'] != 'skipped']
    by_name = {job['name']: job for job in ran}
    require(len(by_name) == len(ran), 'ambiguous jobs in prior attempt')
    require(by_name.get('metadata', {}).get('conclusion') == 'success', 'prior metadata must have passed')
    for job in jobs:
        require(job['status'] == 'completed', 'every prior job must be completed')
        if job['name'] not in [f'test {p}' for p in PLATFORMS]:
            require(job['conclusion'] in ('success', 'skipped'),
                    f'non-test job did not pass: {job["name"]}')
    failed = {}
    passed = []
    for platform in PLATFORMS:
        job = by_name.get(f'test {platform}', {})
        require(job.get('head_sha') == sha, f'{platform} job commit differs from candidate')
        if job.get('conclusion') == 'success':
            passed.append({'platform': platform, 'job_id': job['id']})
            continue
        require(job.get('conclusion') == 'failure', f'{platform} did not pass or fail as a test')
        bad_steps = [step for step in job['steps'] if step['conclusion'] not in ('success', 'skipped')]
        require(len(bad_steps) == 1 and bad_steps[0]['name'] == GATE,
                f'{platform} has a setup, compile, cleanup or other non-test failure')
        failures = gate_failures(logs[platform])
        tests = failures['tests']
        if failures['cargo_targets']:
            gate = (workflow or '').split(f'      - name: {GATE}\n', 1)[-1].split('\n      - ', 1)[0]
            require(re.search(r'^\s*\(cd cli && cargo test --no-fail-fast\)\s*$', gate, re.M),
                    'original candidate workflow must run cargo test --no-fail-fast for complete target coverage')
        require(requested.get(platform) == tests, f'{platform}: named tests differ from all actual failures')
        labels = job['labels']
        if platform == 'linux-x86_64':
            require('tb-linux' in labels, 'prior Linux job was not on the expected platform')
            runner = ['self-hosted', 'tb-linux']
        elif 'tb-macos' in labels:
            runner = ['self-hosted', 'tb-macos']
        else:
            require('macos-latest' in labels, 'prior Darwin job was not on the expected platform')
            runner = ['macos-latest']
        failed[platform] = {'tests': tests, 'job_id': job['id'], 'runner': runner,
                            'cargo_targets': failures['cargo_targets'],
                            'gate_log_sha256': hashlib.sha256(logs[platform].encode()).hexdigest()}
    require(set(requested) == set(failed), 'name every failed platform, and no passed platform')
    return {'source_sha': sha, 'candidate_branch': branch, 'repository': repository,
            'prior_run_id': str(run['id']), 'prior_attempt': run['run_attempt'],
            'target_attempt': run['run_attempt'] + 1, 'failed': failed, 'reused': passed}


def name(run_id, attempt):
    return f'candidate-test-recovery-{run_id}-{attempt}'


def prepare(args):
    repo = os.environ['GITHUB_REPOSITORY']
    require(re.fullmatch(r'[0-9]+', args.prior_run_id), 'prior_run_id must be a run number')
    require(re.fullmatch(r'[0-9a-f]{40}', args.candidate_sha), 'candidate SHA must be exact 40-hex')
    run = api_json(f'repos/{repo}/actions/runs/{args.prior_run_id}')
    # Reruns use the original workflow and helper, preserving exact-head proofs.
    workflow = subprocess.check_output(['git', 'show', f'{args.candidate_sha}:{WORKFLOW}'], text=True)
    require('scripts/recover_candidate_tests.py execute' in workflow,
            'prior candidate predates targeted recovery; its original workflow cannot consume a request')
    attempt_path = f'repos/{repo}/actions/runs/{args.prior_run_id}/attempts/{run["run_attempt"]}'
    jobs = pages(attempt_path + '/jobs', 'jobs')
    logs = {}
    for job in jobs:
        if job['name'].startswith('test ') and job['conclusion'] == 'failure':
            platform = job['name'][len('test '):]
            gates = [s for s in job['steps'] if s['name'] == GATE]
            require(len(gates) == 1, 'failed job did not reach authoritative gates')
            # The attempt's whole log archive can be too large to download;
            # the failed job's own log holds every step, so cut out the gate.
            job_log = api(f'repos/{repo}/actions/jobs/{job["id"]}/logs').decode('utf-8-sig')
            logs[platform] = gate_log(job_log, workflow)
    plan = validate(run, jobs, logs, json.loads(args.tests), repo, args.candidate_branch, args.candidate_sha, workflow=workflow)
    plan['request_run_id'] = os.environ['GITHUB_RUN_ID']
    plan['request_workflow_sha'] = os.environ['GITHUB_WORKFLOW_SHA']
    write_json(args.output, plan)
    with open(os.environ['GITHUB_OUTPUT'], 'a') as out:
        out.write(f'artifact_name={name(args.prior_run_id, plan["target_attempt"])}\n')
    summarize(plan, 'Requested; waiting for targeted tests in the original candidate run')


def resolve(args):
    repo = os.environ['GITHUB_REPOSITORY']
    run_id = os.environ['GITHUB_RUN_ID']
    attempt = int(os.environ['GITHUB_RUN_ATTEMPT'])
    artifacts = pages(f'repos/{repo}/actions/artifacts?name={name(run_id, attempt)}', 'artifacts')
    if not artifacts:
        return  # An ordinary rerun retains its existing full-suite behavior.
    require(len(artifacts) == 1, 'ambiguous targeted recovery request')
    artifact = artifacts[0]
    archive = ZipFile(io.BytesIO(api(f'repos/{repo}/actions/artifacts/{artifact["id"]}/zip')))
    plan = json.loads(archive.read('request.json'))
    require(plan['repository'] == repo and plan['prior_run_id'] == run_id and
            plan['target_attempt'] == attempt and plan['source_sha'] == os.environ['CANDIDATE_SHA'],
            'recovery request does not match this exact candidate attempt')
    require(str(artifact['workflow_run']['id']) == plan['request_run_id'],
            'recovery request run differs from artifact run')
    platform = args.platform
    require(platform in plan['failed'], 'recovery request does not cover this failed platform')
    entry = plan['failed'][platform]
    selectors(entry['tests'])
    expected_os = 'macOS' if platform == 'darwin-aarch64' else 'Linux'
    expected_environment = 'self-hosted' if 'self-hosted' in entry['runner'] else 'github-hosted'
    expected_arch = 'ARM64' if platform == 'darwin-aarch64' else 'X64'
    require(os.environ['RUNNER_OS'] == expected_os and os.environ['RUNNER_ARCH'] == expected_arch and
            os.environ['RUNNER_ENVIRONMENT'] == expected_environment,
            'targeted recovery must use the same platform and runner placement')
    write_json(args.output, plan)
    with open(os.environ['GITHUB_OUTPUT'], 'a') as out:
        out.write('targeted=true\n')


def execute(args):
    plan = json.loads(Path(args.request).read_text())
    require(subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip() == plan['source_sha'],
            'targeted checkout differs from original candidate')
    tests = selectors(plan['failed'][args.platform]['tests'])
    report = dict(plan, platform=args.platform, result='running', tests=tests)
    Path(args.output).mkdir(parents=True, exist_ok=True)
    write_json(Path(args.output) / 'result.json', report)
    # argv preserves each validated selector; no flags or shell fragments are accepted.
    mix_tests = [test for test in tests if SELECTOR.fullmatch(test)]
    cargo_tests = [test for test in tests if CARGO_SELECTOR.fullmatch(test)]
    mix = None
    cargo = None
    cargo_results = {}
    cargo_evidence = {}
    with open(Path(args.output) / 'targeted.log', 'w+') as log:
        if mix_tests:
            mix = subprocess.call(['scripts/verify_mix.sh', *mix_tests], stdout=log, stderr=subprocess.STDOUT)
        if mix in (None, 0):
            if cargo_tests:
                for test in cargo_tests:
                    target = plan['failed'][args.platform]['cargo_targets'][test]
                    require(re.fullmatch(r'--(?:bin|test) [\w-]+|--lib', ' '.join(target)),
                            'unsupported cargo test target')
                    log.flush()
                    start = log.tell()
                    cargo_results[test] = subprocess.call(['cargo', 'test', *target, test, '--', '--exact'],
                                                          cwd='cli', stdout=log, stderr=subprocess.STDOUT)
                    log.seek(start)
                    cargo_evidence[test] = cargo_test_passed(log.read(), test)
                    if not cargo_evidence[test]:
                        log.write(f'Recovery did not observe the exact test run and pass: {test}\n')
                cargo = next((status for status in cargo_results.values() if status != 0), 0)
            else:
                # A failed Mix gate stopped before Cargo; finish that unrun gate.
                cargo = subprocess.call(['cargo', 'test', '--no-fail-fast'], cwd='cli', stdout=log, stderr=subprocess.STDOUT)
    print((Path(args.output) / 'targeted.log').read_text(), end='')
    report['mix_exit'] = mix
    report['cargo_exit'] = cargo
    report['cargo_tests'] = cargo_results
    report['cargo_test_evidence'] = cargo_evidence
    report['result'] = 'passed' if mix in (None, 0) and cargo == 0 and all(cargo_evidence.values()) else 'failed'
    write_json(Path(args.output) / 'result.json', report)
    summarize(report, report['result'])
    return 0 if report['result'] == 'passed' else 1


TARGETED_PLATFORM = 'linux-x86_64'


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n'


def targeted_selectors(value):
    require(isinstance(value, dict) and set(value) == {TARGETED_PLATFORM},
            'targeted_tests must map linux-x86_64, and only linux-x86_64, to test selectors')
    return {TARGETED_PLATFORM: selectors(value[TARGETED_PLATFORM])}


def targeted_request(args):
    try:
        requested = json.loads(args.tests)
    except json.JSONDecodeError as error:
        raise ValueError(f'targeted_tests is not JSON: {error}')
    tests = targeted_selectors(requested)
    Path(args.output).write_text(canonical(tests))
    if os.environ.get('GITHUB_OUTPUT'):
        with open(os.environ['GITHUB_OUTPUT'], 'a') as out:
            out.write(f'targeted_tests={canonical(tests).strip()}\n')


def exunit_ran_and_passed(log):
    summaries = re.findall(r'^(?:\d+ doctests?, )?(\d+) tests?, (\d+) failures?', log_text(log), re.M)
    return len(summaries) == 1 and int(summaries[0][0]) > 0 and int(summaries[0][1]) == 0


def targeted_execute(args):
    raw = Path(args.request).read_text()
    tests = targeted_selectors(json.loads(raw))[args.platform]
    require(raw == canonical({args.platform: tests}), 'targeted request is not canonical')
    report = {'source_sha': subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip(),
              'platform': args.platform, 'test_mode': 'targeted', 'tests': tests, 'result': 'running'}
    Path(args.output).mkdir(parents=True, exist_ok=True)
    write_json(Path(args.output) / 'result.json', report)
    # argv preserves each validated selector; no flags or shell fragments are accepted.
    mix_tests = [test for test in tests if SELECTOR.fullmatch(test)]
    cargo_tests = [test for test in tests if CARGO_SELECTOR.fullmatch(test)]
    mix_results = {}
    mix_evidence = {}
    cargo_results = {}
    cargo_evidence = {}
    with open(Path(args.output) / 'targeted.log', 'w+') as log:
        # Each selector runs alone so a selector that matches no test fails
        # instead of passing with zero tests.
        for test in mix_tests:
            log.flush()
            start = log.tell()
            mix_results[test] = subprocess.call(['scripts/verify_mix.sh', test], stdout=log, stderr=subprocess.STDOUT)
            log.seek(start)
            mix_evidence[test] = exunit_ran_and_passed(log.read())
            if not mix_evidence[test]:
                log.write(f'Targeted run did not observe at least one test run and pass: {test}\n')
        for test in cargo_tests:
            # No prior failure names the target, so every test target filters
            # by the exact name; the evidence check still requires one pass.
            log.flush()
            start = log.tell()
            cargo_results[test] = subprocess.call(['cargo', 'test', test, '--', '--exact'],
                                                  cwd='cli', stdout=log, stderr=subprocess.STDOUT)
            log.seek(start)
            cargo_evidence[test] = cargo_test_passed(log.read(), test)
            if not cargo_evidence[test]:
                log.write(f'Targeted run did not observe the exact test run and pass: {test}\n')
    print((Path(args.output) / 'targeted.log').read_text(), end='')
    report['mix_tests'] = mix_results
    report['mix_test_evidence'] = mix_evidence
    report['cargo_tests'] = cargo_results
    report['cargo_test_evidence'] = cargo_evidence
    # A Cargo name passes only when its exact test is observed to run and pass,
    # so a name that matches no test fails by the same rule.
    passed = (all(status == 0 for status in [*mix_results.values(), *cargo_results.values()])
              and all(mix_evidence.values()) and all(cargo_evidence.values()))
    report['result'] = 'passed' if passed else 'failed'
    write_json(Path(args.output) / 'result.json', report)
    text = (f'## Targeted candidate tests: {report["result"]}\n'
            f'Candidate commit: `{report["source_sha"]}`\n'
            f'- {args.platform}: {", ".join(tests)}\n')
    print(text)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as out:
            out.write(text)
    return 0 if passed else 1


def summarize(plan, result):
    lines = [f'## Targeted candidate recovery: {result}',
             f'Candidate commit: `{plan["source_sha"]}`',
             f'Prior run: {plan["prior_run_id"]}, attempt {plan["prior_attempt"]}',
             f'Recovery request run: {plan["request_run_id"]}',
             f'Target attempt: {plan["target_attempt"]}']
    for platform, entry in plan['failed'].items():
        lines.append(f'- {platform} ({", ".join(entry["runner"])}): {", ".join(entry["tests"])}')
    for entry in plan['reused']:
        lines.append(f'- Reused passed {entry["platform"]} job {entry["job_id"]}')
    text = '\n'.join(lines) + '\n'
    print(text)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as out:
            out.write(text)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    command = commands.add_parser('prepare')
    command.add_argument('--prior-run-id', required=True)
    command.add_argument('--candidate-branch', required=True)
    command.add_argument('--candidate-sha', required=True)
    command.add_argument('--tests', required=True)
    command.add_argument('--output', required=True)
    command.set_defaults(run=prepare)
    command = commands.add_parser('resolve')
    command.add_argument('--platform', choices=PLATFORMS, required=True)
    command.add_argument('--output', required=True)
    command.set_defaults(run=resolve)
    command = commands.add_parser('execute')
    command.add_argument('--request', required=True)
    command.add_argument('--platform', choices=PLATFORMS, required=True)
    command.add_argument('--output', required=True)
    command.set_defaults(run=execute)
    command = commands.add_parser('targeted-request')
    command.add_argument('--tests', required=True)
    command.add_argument('--output', required=True)
    command.set_defaults(run=targeted_request)
    command = commands.add_parser('targeted-execute')
    command.add_argument('--request', required=True)
    command.add_argument('--platform', choices=(TARGETED_PLATFORM,), required=True)
    command.add_argument('--output', required=True)
    command.set_defaults(run=targeted_execute)
    args = parser.parse_args()
    try:
        return args.run(args) or 0
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as error:
        print(f'candidate test recovery: {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
