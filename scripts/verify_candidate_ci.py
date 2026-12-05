#!/usr/bin/env python3
"""Select or verify a main commit's completed, successful hosted CI run."""

import argparse
import io
import json
import os
from pathlib import Path
import re
import subprocess
from zipfile import BadZipFile, ZipFile


def require(condition, message):
    if not condition:
        raise ValueError(message)


def api(path):
    return json.loads(subprocess.check_output(['gh', 'api', path]))


def pages(path, field):
    page = 1
    while True:
        data = api(f'{path}{"&" if "?" in path else "?"}per_page=100&page={page}')[field]
        yield from data
        if len(data) < 100:
            return
        page += 1


def validate(run, jobs, repository, sha):
    require(re.fullmatch(r'[0-9a-f]{40}', sha), 'candidate SHA must be exact lower-case 40-hex')
    require(run['repository']['full_name'] == repository and
            run['path'] == '.github/workflows/ci.yml' and run['event'] == 'push' and
            run['head_branch'] == 'main' and run['head_sha'] == sha,
            'CI run is not a main push of the exact candidate in this repository')
    require(run['status'] == 'completed' and run['conclusion'] == 'success',
            'CI run must be completed and successful')
    selected = []
    for name in ('linux', 'macos'):
        matches = [job for job in jobs if job['name'] == name]
        require(len(matches) == 1, f'CI run must have one full {name} suite')
        job = matches[0]
        require(job['status'] == 'completed' and job['conclusion'] == 'success' and
                job['head_sha'] == sha and 'self-hosted' not in job['labels'],
                f'CI {name} suite must pass on hosted runners at the exact candidate SHA')
        selected.append({'name': name, 'job_id': job['id'], 'attempt': str(job['run_attempt'])})
    return {'schema': 'tightbeam-candidate-ci/v1', 'repository': repository,
            'source_sha': sha, 'ci_run_id': str(run['id']),
            'ci_run_attempt': str(run['run_attempt']), 'jobs': selected}


def attempt_jobs(repository, run_id, attempt):
    return list(pages(f'repos/{repository}/actions/runs/{run_id}/attempts/{attempt}/jobs', 'jobs'))


def attempt_run(repository, run_id, attempt):
    run = api(f'repos/{repository}/actions/runs/{run_id}/attempts/{attempt}')
    require(str(run['id']) == str(run_id) and str(run['run_attempt']) == str(attempt),
            'CI run or attempt mismatch')
    return run


def capture(repository, run_id, attempt, sha):
    run = attempt_run(repository, run_id, attempt)
    # A successful rerun can reuse an earlier successful platform job. Keep
    # each job's actual attempt, resolving only through exact-attempt records.
    chosen = {}
    for number in range(int(attempt), 0, -1):
        jobs = attempt_jobs(repository, run_id, number)
        for name in ('linux', 'macos'):
            matches = [job for job in jobs if job['name'] == name]
            require(len(matches) <= 1, f'CI attempt has ambiguous {name} jobs')
            if name not in chosen and matches:
                chosen[name] = matches[0]
        if len(chosen) == 2:
            break
    return validate(run, list(chosen.values()), repository, sha)


def verify(repository, receipt, sha):
    run_id, attempt = receipt['ci_run_id'], receipt['ci_run_attempt']
    require(isinstance(run_id, str) and run_id.isdigit() and
            isinstance(attempt, str) and attempt.isdigit(), 'CI run and attempt must be decimal digits')
    run = attempt_run(repository, run_id, attempt)
    records = {}
    selected = []
    for job in receipt['jobs']:
        number = job['attempt']
        if number not in records:
            records[number] = attempt_jobs(repository, run_id, number)
        matching = [row for row in records[number] if row['id'] == job['job_id']]
        require(len(matching) == 1, 'archived CI job is unavailable in its pinned attempt')
        selected.append(matching[0])
    require(validate(run, selected, repository, sha) == receipt,
            'archived CI receipt differs from the exact attempt and job records')
    return receipt


def canonical(receipt):
    return (json.dumps(receipt, sort_keys=True, separators=(',', ':')) + '\n').encode()


def restore(repository, sha):
    run_id = os.environ['GITHUB_RUN_ID']
    artifacts = [row for row in pages(f'repos/{repository}/actions/runs/{run_id}/artifacts', 'artifacts')
                 if row['name'] == 'candidate-ci-selection' and not row['expired']]
    require(len(artifacts) == 1, 'original candidate CI selection is unavailable; no reselection on retries')
    try:
        archive = subprocess.check_output(['gh', 'api', f'repos/{repository}/actions/artifacts/{artifacts[0]["id"]}/zip'])
        with ZipFile(io.BytesIO(archive)) as contents:
            raw = contents.read('ci-run.json')
        receipt = json.loads(raw)
    except (subprocess.CalledProcessError, OSError, KeyError, ValueError, BadZipFile) as error:
        raise ValueError('original candidate CI selection is unavailable; no reselection on retries') from error
    require(canonical(receipt) == raw, 'archived candidate selection is not canonical')
    require(not sha or receipt['source_sha'] == sha, 'explicit source differs from the original selection')
    verify(repository, receipt, receipt['source_sha'])
    return raw


def select(repository, sha, root):
    # HEAD is the dispatched workflow revision. Later main merges belong to
    # another candidate, even if metadata waited in the runner queue.
    commits = subprocess.check_output(['git', 'rev-list', 'HEAD'], cwd=root, text=True).splitlines()
    main = set(subprocess.check_output(['git', 'rev-list', 'origin/main'], cwd=root, text=True).splitlines())
    commits = [commit for commit in commits if commit in main]
    require(not sha or sha in commits, 'candidate must be in main history')
    query = f'repos/{repository}/actions/workflows/ci.yml/runs?event=push&branch=main&status=success'
    if sha:
        query += f'&head_sha={sha}'
    runs = list(pages(query, 'workflow_runs'))
    by_sha = {}
    for run in runs:
        by_sha.setdefault(run['head_sha'], []).append(run)
    for commit in [sha] if sha else commits:
        for run in by_sha.get(commit, []):
            try:
                return capture(repository, run['id'], run['run_attempt'], commit)
            except ValueError:
                continue
    raise ValueError('no completed green hosted CI push run for the selected main candidate')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('command', choices=('select', 'verify'))
    parser.add_argument('--repository', required=True)
    parser.add_argument('--sha', default='')
    parser.add_argument('--receipt', type=Path)
    parser.add_argument('--repository-root', type=Path, default=Path('.'))
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    reused = args.command == 'select' and int(os.environ.get('GITHUB_RUN_ATTEMPT', '1')) > 1
    if reused:
        raw = restore(args.repository, args.sha)
        receipt = json.loads(raw)
    elif args.command == 'select':
        receipt = select(args.repository, args.sha, args.repository_root)
        raw = canonical(receipt)
    else:
        require(args.receipt is not None, 'verification requires the archived CI receipt')
        raw = args.receipt.read_bytes()
        receipt = verify(args.repository, json.loads(raw), args.sha)
        require(canonical(receipt) == raw, 'archived CI receipt is not canonical')
    args.output.write_bytes(raw)
    if os.environ.get('GITHUB_OUTPUT'):
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            output.write(f'sha={receipt["source_sha"]}\nci_run_id={receipt["ci_run_id"]}\n')
            output.write(f'reused={str(reused).lower()}\n')
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as output:
            server = os.environ.get('GITHUB_SERVER_URL', 'https://github.com')
            output.write(f'Full Linux and macOS CI for `{receipt["source_sha"]}`: '
                         f'{server}/{args.repository}/actions/runs/{receipt["ci_run_id"]}'
                         f'/attempts/{receipt["ci_run_attempt"]}\n')


if __name__ == '__main__':
    main()
