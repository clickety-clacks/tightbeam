#!/usr/bin/env python3
"""Select or verify a main commit's completed, successful hosted CI run."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess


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
        selected.append({'name': name, 'job_id': job['id']})
    return {'schema': 'tightbeam-candidate-ci/v1', 'repository': repository,
            'source_sha': sha, 'ci_run_id': str(run['id']), 'jobs': selected}


def verify(repository, run_id, sha):
    run = api(f'repos/{repository}/actions/runs/{run_id}')
    require(str(run['id']) == str(run_id), 'CI run ID mismatch')
    jobs = list(pages(f'repos/{repository}/actions/runs/{run_id}/jobs?filter=latest', 'jobs'))
    return validate(run, jobs, repository, sha)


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
                return verify(repository, run['id'], commit)
            except ValueError:
                continue
    raise ValueError('no completed green hosted CI push run for the selected main candidate')


def prior_source(repository):
    # Retrying a run must reuse its selection, even if newer main CI is green.
    if int(os.environ.get('GITHUB_RUN_ATTEMPT', '1')) <= 1 or not os.environ.get('GITHUB_RUN_ID'):
        return ''
    run_id = os.environ['GITHUB_RUN_ID']
    prefix = 'candidate-input-'
    sources = {row['name'][len(prefix):]
               for row in pages(f'repos/{repository}/actions/runs/{run_id}/artifacts', 'artifacts')
               if row['name'].startswith(prefix)}
    require(len(sources) <= 1, 'candidate run has more than one selected source')
    return next(iter(sources), '')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('command', choices=('select', 'verify'))
    parser.add_argument('--repository', required=True)
    parser.add_argument('--sha', default='')
    parser.add_argument('--run-id')
    parser.add_argument('--repository-root', type=Path, default=Path('.'))
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    if args.command == 'select':
        receipt = select(args.repository, args.sha or prior_source(args.repository), args.repository_root)
    else:
        require(args.run_id and args.run_id.isdigit(), 'CI run ID must be decimal digits')
        receipt = verify(args.repository, args.run_id, args.sha)
    args.output.write_text(json.dumps(receipt, sort_keys=True, separators=(',', ':')) + '\n')
    if os.environ.get('GITHUB_OUTPUT'):
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            output.write(f'sha={receipt["source_sha"]}\nci_run_id={receipt["ci_run_id"]}\n')
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as output:
            server = os.environ.get('GITHUB_SERVER_URL', 'https://github.com')
            output.write(f'Full Linux and macOS CI for `{receipt["source_sha"]}`: '
                         f'{server}/{args.repository}/actions/runs/{receipt["ci_run_id"]}\n')


if __name__ == '__main__':
    main()
