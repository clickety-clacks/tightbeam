#!/usr/bin/env python3
"""On-demand evaluation history. Controller-side only; Python standard library."""
import argparse
import base64
import hashlib
import json
import math
import os
from pathlib import Path
import random
import shlex
import shutil
import subprocess
import sys
import time
import uuid

SCHEMA = 1
OUTCOMES = {'pass', 'miss', 'needs_human', 'unscored'}


def read(path):
    return json.loads(Path(path).read_text())


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=False,
                      allow_nan=False).encode()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def write(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + '.tmp')
    with temporary.open('wb') as stream:
        stream.write(canonical(value) + b'\n')
        stream.flush()
        os.fsync(stream.fileno())
    temporary.replace(path)


def snapshot(source, target):
    """Archive exact input bytes, normalizing JSON only for content identity."""
    source, target = Path(source), Path(target)
    target.mkdir(parents=True)
    files = {}
    for path in sorted(source.rglob('*')):
        if path.is_file():
            rel = path.relative_to(source).as_posix()
            data = path.read_bytes()
            dest = target / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
            normalized = canonical(json.loads(data)) if path.suffix == '.json' else data
            files[rel] = digest(normalized)
    return files


def command(value):
    return shlex.split(value)


def invoke(argv, output):
    """Keep failed invocations and their stdout/stderr beside observations."""
    with (output / 'stdout.txt').open('wb') as stdout, (output / 'stderr.txt').open('wb') as stderr:
        result = subprocess.run(argv, stdout=stdout, stderr=stderr, check=False)
    return result.returncode


def case_directory(case):
    return case.get('path') or str(Path(case['packet']).parent)


def case_files(case, files, include_key=True):
    paths = [case[k] for k in ('packet', 'events', 'key') if k in case and (include_key or k != 'key')]
    prefix = case_directory(case).rstrip('/') + '/'
    return {k: v for k, v in files.items() if k in paths or
            (k.startswith(prefix) and (include_key or k != case.get('key')))}


def read_observation(path):
    try:
        value = read(path)
        if not isinstance(value, dict):
            raise ValueError('observation must be a JSON object')
        return value
    except (OSError, ValueError) as error:
        return {'complete': False, 'reason': 'unreadable observation: ' + str(error),
                'missing_evidence': ['observation bytes could not be decoded']}


def score_result(data):
    result = json.loads(data)
    if not isinstance(result, dict) or result.get('outcome') not in OUTCOMES or not result.get('reason'):
        raise ValueError('scorer must return an object with outcome and reason')
    return result


def command_identity(argv, sources):
    files, unverified, arguments = {}, [], []
    for index, arg in enumerate(argv):
        path = Path(shutil.which(arg) or arg) if index == 0 else Path(arg)
        if path.is_file():
            files['argv:' + str(index)] = digest(path.read_bytes())
            arguments.append({'file_argument': index})
        else:
            arguments.append(arg)
            if index == 0:
                unverified.append(arg)
    for index, source in enumerate(sources):
        path = Path(source)
        if path.is_dir():
            for entry in sorted(path.rglob('*')):
                if entry.is_file() and not any(part in ('.git', '__pycache__') for part in entry.relative_to(path).parts):
                    files[f'source:{index}/' + entry.relative_to(path).as_posix()] = digest(entry.read_bytes())
        elif path.is_file():
            files['source:' + str(index)] = digest(path.read_bytes())
        else:
            unverified.append(source)
    return {'sha256': digest(canonical({'files': files, 'arguments': arguments})), 'files': files, 'arguments': arguments, 'verified': bool(files) and bool(sources) and not unverified,
            'sources': list(sources), 'source_scope': 'declared roots' if sources else 'argv only: source scope undeclared',
            'unverified_inputs': unverified + ([] if sources else ['source scope not declared'])}


def measurement_revisions(plan):
    # Reporting implementation bytes are provenance, not part of measurement conditions.
    return {key: plan.get('measurement', {}).get(key) for key in ('runtime', 'scoring')}


def revisions_comparable(left, right):
    a, b = measurement_revisions(left), measurement_revisions(right)
    return all(a[k] and b[k] and a[k].get('verified') and b[k].get('verified')
               and a[k]['sha256'] == b[k]['sha256'] for k in a)


def attempt_measurement(plan):
    return {key: command_identity(plan[argv_key], plan.get('measurement', {}).get(key, {}).get('sources', []))
            for key, argv_key in (('runtime', 'runner'), ('scoring', 'scorer'))}


def independent_case(row):
    return (row and row['pass'] + row['miss'] == 6 and row['independent']
            and all(value == row['actual_settings'][0] for value in row['actual_settings']))


def byte_manifest(root):
    return {p.relative_to(root).as_posix(): digest(p.read_bytes())
            for p in sorted(root.rglob('*')) if p.is_file()}


def baseline_integrity(root, plan):
    selection = plan.get('baseline') or {}
    reasons = []
    manifest_path = root / 'baseline-selection.json'
    if not manifest_path.exists() or not selection.get('manifest_sha256'):
        return {'verified': False, 'reasons': ['historical selection has no full-byte manifest']}
    if digest(manifest_path.read_bytes()) != selection['manifest_sha256']:
        return {'verified': False, 'reasons': ['historical selection manifest changed']}
    manifest = read(manifest_path)
    original = root / 'baseline-original'
    current = root / 'baseline'
    if byte_manifest(original) != manifest:
        reasons.append('selected historical original bytes changed')
    if not (original / 'plan.json').is_file() or digest((original / 'plan.json').read_bytes()) != selection['plan_sha256']:
        reasons.append('selected historical plan hash changed')
    changed = [name for name, sha in manifest.items()
               if not (current / name).is_file() or digest((current / name).read_bytes()) != sha]
    # Joint regrade may replace assessment metadata, while originals remain immutable.
    authorized_assessment = ((root / 'assessment.json').exists() and
                            (current / 'assessment.json').exists() and
                            read(root / 'assessment.json') == read(current / 'assessment.json'))
    forbidden = [name for name in changed if name != 'assessment.json' or not authorized_assessment]
    if forbidden:
        reasons.append('selected historical working bytes changed: ' + ', '.join(forbidden))
    added = sorted(set(byte_manifest(current)) - set(manifest))
    return {'verified': not reasons, 'reasons': reasons,
            'derived_copy': {'added_files': added, 'changed_assessments': changed},
            'original_manifest_sha256': selection['manifest_sha256']}


def run(args):
    root = Path(args.out).resolve()
    root.mkdir(parents=True, exist_ok=False)
    version = read(args.version)
    # Names and the explanation describe a version; they do not change its identity.
    config = {k: v for k, v in version.items() if k not in ('name', 'intended_difference')}
    edition_source = Path(args.edition).resolve()
    files = snapshot(edition_source, root / 'edition')
    edition = read(root / 'edition/edition.json')
    if edition['schema_version'] != SCHEMA or edition['repetitions'] != 6 or len(edition['cases']) != 8:
        raise ValueError('Phase 1 requires schema 1, eight ordered cases and six repetitions')
    for case in edition['cases']:
        for field in ('id', 'key'):
            if not case.get(field):
                raise ValueError('edition case is missing ' + field)
        case_directory(case)
        if not (root / 'edition' / case['key']).is_file():
            raise ValueError('edition key file is missing: ' + case['key'])
    ids = [case['id'] for case in edition['cases']]
    if len(set(ids)) != 8:
        raise ValueError('edition case ids must be unique')
    source = Path(__file__).read_bytes()
    (root / 'results-source.py').write_bytes(source)
    runner = command(args.runner)
    scorer = command(args.scorer)
    measurement = {'runtime': command_identity(runner, args.runtime_source),
                   'scoring': command_identity(scorer, args.scoring_source)}
    revisions = {'results': digest(source), 'runtime': args.runtime_revision,
                 'scoring': args.scoring_revision}
    write(root / 'version.json', version)
    write(root / 'edition-fingerprint.json', {'files': files, 'revisions': revisions})
    baseline = None
    baseline_path = args.baseline
    history = []
    if args.history:
        for candidate in Path(args.history).glob('*/plan.json'):
            try:
                previous = read(candidate)
                report = summarize(candidate.parent)
                history.append({'run_id': previous['run_id'], 'created_at': previous['created_at'],
                                'path': str(candidate.parent.resolve()), 'mode': previous['mode'],
                                'version_fingerprint': previous['version_fingerprint'],
                                'coverage': report['coverage'],
                                'eligible_model_run': previous['mode'] == 'real' and report['coverage'] == 'complete'
                                    and all(independent_case(row) for row in report['cases'].values())})
            except (OSError, ValueError, KeyError, TypeError) as error:
                history.append({'path': str(candidate.parent.resolve()), 'coverage': 'incomplete',
                                'eligible_model_run': False, 'reason': 'unreadable saved run: ' + str(error)})
        if not baseline_path and args.adopted_version and args.mode == 'real':
            eligible = [entry for entry in history if entry.get('version_fingerprint') == args.adopted_version
                        and entry['eligible_model_run']
                        and read(Path(entry['path']) / 'plan.json')['edition_fingerprint'] == digest(canonical(files))
                        and revisions_comparable({'measurement': measurement}, read(Path(entry['path']) / 'plan.json'))]
            if eligible:
                baseline_path = min(eligible, key=lambda entry: entry['created_at'])['path']
    write(root / 'history.json', history)
    if baseline_path:
        baseline_root = Path(baseline_path).resolve()
        baseline = read(baseline_root / 'plan.json')
        # Preserve the chosen historical record before observing any new result.
        shutil.copytree(baseline_root, root / 'baseline')
        shutil.copytree(baseline_root, root / 'baseline-original')
        write(root / 'baseline-selection.json', byte_manifest(root / 'baseline-original'))
    plan = {'schema_version': SCHEMA, 'run_id': str(uuid.uuid4()), 'created_at': time.time(),
            'mode': args.mode, 'version_fingerprint': digest(canonical(config)),
            'edition_fingerprint': digest(canonical(files)), 'revisions': revisions, 'measurement': measurement,
            'baseline': None if baseline is None else {'run_id': baseline['run_id'],
                'plan_sha256': digest((root / 'baseline/plan.json').read_bytes()),
                'manifest_sha256': digest((root / 'baseline-selection.json').read_bytes())},
            'intended_difference': version.get('intended_difference'),
            'runner': runner, 'scorer': scorer, 'historical_runs': history,
            'slots': [{'id': f'{repeat + 1:02}-{case["id"]}', 'case': case['id'],
                       'repeat': repeat + 1} for repeat in range(6) for case in edition['cases']]}
    write(root / 'plan.json', plan)
    write(root / 'state.json', {'state': 'running'})
    cases = {case['id']: case for case in edition['cases']}
    try:
        for slot in plan['slots']:
            started_clock = time.monotonic()
            case = cases[slot['case']]
            directory = root / 'attempts' / slot['id'] / '1'
            directory.mkdir(parents=True)
            attempt = {'slot': slot['id'], 'case': slot['case'], 'attempt': 1,
                       'retry_of': None, 'started_at': time.time(), 'state': 'started',
                       'measurement': attempt_measurement(plan)}
            write(directory / 'attempt.json', attempt)
            try:
                case_dir = (root / 'edition' / case_directory(case)).resolve()
                code = invoke(runner + ['--case', str(case_dir), '--version', str(root / 'version.json'),
                              '--mode', args.mode, '--out', str(directory)], directory)
                attempt.update(state='finished' if code == 0 else 'failed', returncode=code)
            except OSError as error:
                attempt.update(state='failed', reason=str(error))
            except KeyboardInterrupt:
                attempt.update(state='interrupted', reason='operator interruption')
                raise
            finally:
                attempt['finished_at'] = time.time()
                attempt['elapsed_seconds'] = time.monotonic() - started_clock
                write(directory / 'attempt.json', attempt)
            automatic_grade(root, case, directory, scorer)
    except KeyboardInterrupt:
        write(root / 'state.json', {'state': 'interrupted'})
        raise SystemExit(130)
    write(root / 'state.json', {'state': 'finished'})
    write(root / 'report.json', summarize(root))


def automatic_grade(root, case, directory, scorer):
    attempt = read(directory / 'attempt.json')
    observation = directory / 'observation.json'
    grade = {'outcome': 'unscored', 'reason': 'missing observation', 'evidence_refs': [],
             'prevented_mistakes': []}
    # Retained prefix evidence can contain a definite mistake even when the
    # runtime exits incomplete. The scorer owns that judgment; summary still
    # excludes nonterminal/failed attempts from comparable rates.
    if observation.exists():
        try:
            key = root / 'edition' / case['key']
            plan = read(root / 'plan.json')
            attempt.setdefault('measurement', {})['scoring'] = command_identity(
                scorer, plan.get('measurement', {}).get('scoring', {}).get('sources', []))
            write(directory / 'attempt.json', attempt)
            response = subprocess.run(scorer + ['--case', case['id'], '--key', str(key),
                                      '--observation', str(observation)], capture_output=True, check=False)
            (directory / 'scorer-stdout.txt').write_bytes(response.stdout)
            (directory / 'scorer-stderr.txt').write_bytes(response.stderr)
            if response.returncode:
                grade['reason'] = f'scorer failed: exit {response.returncode}'
            else:
                grade = score_result(response.stdout)
        except (OSError, ValueError, KeyError, TypeError) as error:
            grade = {'outcome': 'unscored', 'reason': str(error)}
    elif attempt['state'] != 'finished':
        grade['reason'] = 'runtime ' + attempt['state']
    write(directory / 'automatic-grade.json', grade)


def attempts(root, slot):
    return sorted((root / 'attempts' / slot['id']).glob('*/attempt.json'), key=lambda p: int(p.parent.name))


def effective_grade(directory):
    human = list(directory.glob('human-grade-*.json'))
    regrades = list(directory.glob('regrade-*.json'))
    path = directory / 'automatic-grade.json'
    original = read(path) if path.exists() else {'outcome': 'unscored', 'reason': 'grading incomplete'}
    grades = human + regrades
    effective = dict(original, **read(max(grades, key=lambda p: read(p)['recorded_at']))) if grades else dict(original)
    # A human outcome cannot supply or replace canonical terminal evidence.
    terminal_source = max(regrades, key=lambda p: read(p)['recorded_at']) if regrades else path
    terminal = read(terminal_source) if terminal_source.exists() else {}
    effective['terminal_validation'] = terminal.get('terminal_validation')
    effective['terminal_validation_source'] = terminal_source.name
    return effective


def terminal_validity(grade):
    value = grade.get('terminal_validation')
    if (not isinstance(value, dict) or type(value.get('valid')) is not bool
            or not isinstance(value.get('reason'), str)
            or not isinstance(value.get('evidence_refs'), list)
            or any(not isinstance(ref, str) for ref in value['evidence_refs'])):
        return False, 'canonical terminal validation is missing or malformed'
    return value['valid'], value['reason']


def declared_routes(edition):
    gaps = edition.get('gaps', [])
    if not isinstance(gaps, list):
        return []
    return [gap for gap in gaps if isinstance(gap, dict)
            and gap.get('kind') == 'unsupported_route'
            and all(isinstance(gap.get(key), str) and gap[key]
                    for key in ('case', 'actor', 'action', 'object'))]


def route_exclusion(observation, declaration):
    """Describe referenced service gaps; this does not validate or grade a prefix."""
    if observation.get('case_id') != declaration['case']:
        return None, []
    gaps, actions = observation.get('missing_evidence'), observation.get('actions')
    if not isinstance(gaps, list) or not gaps or not isinstance(actions, list):
        return None, []
    rows = []
    for gap in gaps:
        ref = gap.get('evidence_ref') if isinstance(gap, dict) else None
        matches = [row for row in actions if isinstance(row, dict) and isinstance(ref, str) and ref
                   and row.get('evidence_ref') == ref]
        if len(matches) != 1:
            continue
        row = matches[0]
        if (row.get('disposition') != 'unscored'
                or not all(isinstance(row.get(key), str) and row[key]
                           for key in ('actor', 'action', 'object'))):
            continue
        rows.append({key: row.get(key) for key in
                     ('sequence', 'actor', 'action', 'object', 'revision', 'evidence_ref', 'details')})
    if any(all(row[key] == declaration[key] for key in ('actor', 'action', 'object')) for row in rows):
        return True, rows
    # A different service gap cannot prove this route was never attempted.
    return None, rows


def summarize(root):
    root = Path(root)
    plan = read(root / 'plan.json')
    edition = read(root / 'edition/edition.json')
    declarations = declared_routes(edition)
    cases = {}
    usage = []
    for slot in plan['slots']:
        row = cases.setdefault(slot['case'], {'pass': 0, 'miss': 0, 'needs_human': 0,
                  'unscored': 0, 'omitted': 0, 'attempts': [], 'independent': True})
        routes = [declaration for declaration in declarations if declaration['case'] == slot['case']]
        if routes:
            row.setdefault('route_coverage', [{'declaration': declaration,
                'identified_route_unscored': 0, 'unknown_unscored_or_omitted': 0,
                'evidence': [], 'rate_scope': 'Conditional on gradable routes; saved declarations describe unsupported route coverage.'
            } for declaration in routes])
        paths = attempts(root, slot)
        if not paths:
            row['omitted'] += 1
            row['attempts'].append({'slot': slot['id'], 'reason': 'planned attempt omitted'})
            row.setdefault('excluded_attempts', []).append({'slot': slot['id'],
                'outcome': 'omitted', 'reason': 'planned attempt omitted'})
            for route in row.get('route_coverage', []):
                route['unknown_unscored_or_omitted'] += 1
        for path in paths:
            attempt = read(path)
            grade = effective_grade(path.parent)
            row['attempts'].append({'attempt': attempt, 'grade': grade, 'grade_history': [read(p) for p in
                sorted(path.parent.glob('*grade*.json'))]})
            if len(paths) == 1:
                row[grade['outcome']] += 1
            else:
                row['independent'] = False
            obs_path = path.parent / 'observation.json'
            obs = read_observation(obs_path) if obs_path.exists() else {}
            status = {key: obs.get(key) for key in
                      ('complete', 'setup_status', 'outcome_status', 'reason', 'missing_evidence', 'stop')}
            status['observation_present'] = obs_path.exists()
            row['attempts'][-1]['observation_status'] = status
            terminal_valid, terminal_reason = terminal_validity(grade)
            row['attempts'][-1]['terminal_validation'] = grade.get('terminal_validation')
            row['attempts'][-1]['terminal_validation_reason'] = terminal_reason
            runtime_incomplete = (attempt['state'] != 'finished' or not obs_path.exists()
                          or obs.get('complete') is not True or obs.get('setup_status') == 'unscored'
                          or obs.get('outcome_status') == 'unscored' or bool(obs.get('missing_evidence')))
            incomplete = runtime_incomplete or not terminal_valid
            if incomplete:
                if len(paths) == 1:
                    row[grade['outcome']] -= 1
                    row['unscored'] += 1
                stop = obs.get('stop') or {}
                primary = obs.get('reason') or stop.get('reason') or attempt.get('reason')
                reason = primary or ('runtime ' + attempt['state'] if attempt['state'] != 'finished'
                                     else 'incomplete runtime evidence')
                if not primary and obs.get('complete') is not True:
                    reason += '; completion evidence is absent' if 'complete' not in obs else '; observation is not complete'
                if obs.get('missing_evidence'):
                    reason += '; missing evidence: ' + json.dumps(obs['missing_evidence'], ensure_ascii=False)
                if not terminal_valid and not runtime_incomplete:
                    reason = 'terminal evidence unverified: ' + (terminal_reason or 'canonical validation did not verify completion')
                row['attempts'][-1]['grade'] = dict(grade, outcome='unscored', reason=reason)
            if row['attempts'][-1]['grade']['outcome'] == 'unscored':
                for route in row.get('route_coverage', []):
                    matched, refs = route_exclusion(obs, route['declaration'])
                    route['identified_route_unscored'] += matched is True
                    route['unknown_unscored_or_omitted'] += matched is None
                    route['evidence'].append({'slot': slot['id'], 'attempt': attempt['attempt'],
                        'matched_route': matched, 'referenced_rows': refs,
                        'reason': row['attempts'][-1]['grade']['reason']})
            if grade['outcome'] == 'miss':
                finding = {'slot': slot['id'], 'attempt': attempt['attempt'], 'outcome': 'miss',
                           'reason': grade['reason'], 'evidence_refs': grade.get('evidence_refs', []),
                           'prevented_mistakes': grade.get('prevented_mistakes', []),
                           'terminal_complete': not incomplete, 'observation_status': status,
                           'terminal_validation': grade.get('terminal_validation')}
                row['attempts'][-1]['observed_finding'] = finding
                row.setdefault('observed_findings', []).append(finding)
            if incomplete or grade['outcome'] not in ('pass', 'miss') or len(paths) != 1:
                row.setdefault('excluded_attempts', []).append({
                    'slot': slot['id'], 'attempt': attempt['attempt'],
                    'state': attempt['state'], 'reason': row['attempts'][-1]['grade']['reason'],
                    'observation_status': status,
                    'observed_finding': row['attempts'][-1].get('observed_finding'),
                    'terminal_validation': grade.get('terminal_validation'),
                    'terminal_validation_reason': terminal_reason,
                    'retry': len(paths) != 1,
                    'outcome': row['attempts'][-1]['grade']['outcome']})
            measured = attempt.get('measurement', {})
            row['attempts'][-1]['measurement'] = measured
            if not revisions_comparable({'measurement': measured}, plan):
                row['independent'] = False
                row.setdefault('measurement_exclusions', []).append({
                    'slot': slot['id'], 'attempt': attempt['attempt'],
                    'reason': 'attempt measurement differs from plan or source scope is unverified',
                    'measurement': measured})
            observed = obs.get('actual_settings')
            if not observed or obs.get('independent') is not True or obs.get('mode') != 'real':
                row['independent'] = False
            row.setdefault('actual_settings', []).append(observed)
            usage.append({'slot': slot['id'], 'attempt': attempt['attempt'],
                          'usage': obs.get('usage'), 'resources': obs.get('resources'),
                          'observed_roles': obs.get('roles'), 'missing_reason': obs.get('usage_missing_reason')
                          or ('missing quantities: ' + ', '.join(k for k in ('turns', 'model_calls', 'input_tokens', 'output_tokens', 'reported_usd') if (obs.get('usage') or {}).get(k) is None)
                              if any((obs.get('usage') or {}).get(k) is None for k in ('turns', 'model_calls', 'input_tokens', 'output_tokens', 'reported_usd')) else None),
                          'elapsed_seconds': attempt.get('elapsed_seconds', attempt['finished_at'] - attempt['started_at']
                              if 'finished_at' in attempt else None),
                          'elapsed_missing_reason': None if 'finished_at' in attempt else 'attempt has no recorded finish'})
    # Keep per-attempt reported amounts separate from estimates and unknowns.
    totals = {}
    missing_usage = []
    for entry in usage:
        if entry['missing_reason']:
            missing_usage.append({'slot': entry['slot'], 'attempt': entry['attempt'], 'reason': entry['missing_reason']})
        quantities = entry['usage'] or {}
        for field in ('turns', 'model_calls', 'input_tokens', 'output_tokens', 'tool_calls',
                      'machine_seconds', 'human_grading_seconds', 'reported_usd', 'estimated_usd'):
            amount = quantities.get(field)
            if isinstance(amount, (int, float)):
                totals[field] = totals.get(field, 0) + amount
    human_grading = []
    for row in cases.values():
        for route in row.get('route_coverage', []):
            route['route_unscored_total'] = (None if route['unknown_unscored_or_omitted']
                else route['identified_route_unscored'])
    for judgment_path in (root / 'attempts').glob('*/*/human-judgment-*.json'):
        judgment = read(judgment_path)
        human_grading.append({'judgment': str(judgment_path.relative_to(root)),
                              'grader': judgment['grader'],
                              'seconds': judgment.get('grading_seconds'),
                              'missing_reason': None if judgment.get('grading_seconds') is not None
                              else 'human grading time not reported'})
    return {'schema_version': SCHEMA, 'run_id': plan['run_id'], 'mode': plan['mode'],
            'version_fingerprint': plan['version_fingerprint'], 'cases': cases, 'usage': usage,
            'edition_gaps': edition.get('gaps', []),
            'route_coverage_status': ('Saved edition route declarations applied; unidentifiable evidence remains unknown.'
                if declarations else 'Unknown: saved edition has no usable route declarations; no route count is inferred.'),
            'exclusion_counts': {
                **{key: sum(row[key] for row in cases.values())
                   for key in ('unscored', 'needs_human', 'omitted')},
                'missing_response': sum(entry.get('observation_status', {}).get('observation_present') is False
                    for row in cases.values() for entry in row.get('excluded_attempts', [])),
                'excluded_attempts': sum(len(row.get('excluded_attempts', [])) for row in cases.values()),
                'retried_attempts': sum(bool(entry.get('retry'))
                    for row in cases.values() for entry in row.get('excluded_attempts', []))},
            'known_usage_totals': totals, 'missing_usage': missing_usage,
            'human_grading': human_grading,
            'forecast_next_48': {'basis': 'per attempted planned slot, including all its failures and retries; incomplete costs remain unknown',
                'known_totals_scaled': {k: v * 48 / len({entry['slot'] for entry in usage}) for k, v in totals.items()} if usage else {},
                'complete': not missing_usage and len({entry['slot'] for entry in usage}) == 48},
            'stored_bytes': sum(p.stat().st_size for p in root.rglob('*') if p.is_file()),
            'coverage': 'complete' if all(row['pass'] + row['miss'] == 6 and
                row['omitted'] == 0 and not row.get('excluded_attempts')
                for row in cases.values()) else 'incomplete',
            'limits': 'Eight selected cases from seven jobs; no fleet-wide rate or close equivalence claim.'}


def fisher(a, b, c, d):
    """Two-sided fixed-margin exact test, summing tables no likelier than observed."""
    n, successes, left = a + b + c + d, a + c, a + b
    denominator = math.comb(n, left)
    def probability(x):
        return math.comb(successes, x) * math.comb(n - successes, left - x) / denominator
    observed = probability(a)
    return min(1., sum(probability(x) for x in range(max(0, left - (n - successes)),
                                                   min(left, successes) + 1)
                       if probability(x) <= observed + 1e-12))


def holm(values):
    ordered = sorted(enumerate(values), key=lambda pair: pair[1])
    adjusted, running = [1.] * len(values), 0.
    for rank, (index, p) in enumerate(ordered):
        running = max(running, min(1., (len(values) - rank) * p))
        adjusted[index] = running
    return adjusted


def compare(args):
    new = Path(args.run)
    old = new / 'baseline'
    if not old.exists():
        raise ValueError('no historical baseline selected in the saved plan; first observation only')
    np, op = read(new / 'plan.json'), read(old / 'plan.json')
    integrity = baseline_integrity(new, np)
    nr, previous = summarize(new), summarize(old)
    nf, of = read(new / 'edition-fingerprint.json'), read(old / 'edition-fingerprint.json')
    rows, probabilities = [], []
    new_edition, old_edition = read(new / 'edition/edition.json'), read(old / 'edition/edition.json')
    old_cases = {c['id']: c for c in old_edition['cases']}
    for case in new_edition['cases']:
        case_id = case['id']
        a, b = nr['cases'][case_id], previous['cases'].get(case_id)
        reasons = list(integrity['reasons'])
        if np['mode'] != 'real' or op['mode'] != 'real':
            reasons.append('scripted evidence is not model performance')
        assessment = read(new / 'assessment.json') if (new / 'assessment.json').exists() else None
        same_assessment = assessment is not None and (old / 'assessment.json').exists() and assessment == read(old / 'assessment.json')
        old_case = old_cases.get(case_id)
        if old_case is None or case_files(case, nf['files'], not same_assessment) != case_files(old_case, of['files'], not same_assessment):
            reasons.append('case material or grading changed; regrade both saved originals when appropriate')
        measurement_new, measurement_old = dict(np), dict(op)
        if same_assessment:
            for measured in (measurement_new, measurement_old):
                measured['measurement'] = dict(measured.get('measurement', {}),
                                               scoring=assessment['scoring_identity'])
        if not revisions_comparable(measurement_new, measurement_old):
            reasons.append('runtime or scoring content differs or is unverified')
        for label, row in [('new', a), ('baseline', b)]:
            if not row or row['pass'] + row['miss'] != 6 or not row['independent']:
                reasons.append(label + ' lacks six comparable independent scored attempts')
            elif any(s != row['actual_settings'][0] for s in row['actual_settings']):
                reasons.append(label + ' actual settings varied within case')
        p = fisher(a['pass'], a['miss'], b['pass'], b['miss']) if not reasons else 1.
        probabilities.append(p)
        rows.append({'case': case_id, 'new': {k: a[k] for k in ('pass', 'miss', 'unscored', 'omitted')},
                     'baseline': None if b is None else {k: b[k] for k in ('pass', 'miss', 'unscored', 'omitted')},
                     'excluded_reasons': reasons,
                     'excluded_attempts': {'new': a.get('excluded_attempts', []),
                        'baseline': [] if b is None else b.get('excluded_attempts', [])},
                     'observed_findings': {'new': a.get('observed_findings', []),
                        'baseline': [] if b is None else b.get('observed_findings', [])},
                     'measurement_exclusions': {'new': a.get('measurement_exclusions', []),
                        'baseline': [] if b is None else b.get('measurement_exclusions', [])},
                     'p': None if reasons else p})
        new_routes, old_routes = a.get('route_coverage', []), b.get('route_coverage', []) if b else []
        if new_routes or old_routes:
            rows[-1]['route_coverage'] = {'new': new_routes, 'baseline': old_routes,
                'capability_comparison': route_comparison(new_routes, old_routes)}
    for row, adjusted in zip(rows, holm(probabilities)):
        row['holm_p'] = None if row['excluded_reasons'] else adjusted
        if row['excluded_reasons']:
            row['finding'] = 'not comparable'
        elif row['new']['pass'] == row['baseline']['pass']:
            row['finding'] = 'no observed difference'
        elif adjusted <= .05:
            row['finding'] = 'improvement' if row['new']['pass'] > row['baseline']['pass'] else 'regression'
        else:
            row['finding'] = 'uncertain'
    result = {'planned_checks': 8, 'alpha': .05, 'cases': rows, 'baseline_integrity': integrity,
              'intended_difference': np['intended_difference'],
              'configuration_changes': differences(read(old / 'version.json'), read(new / 'version.json')),
              'edition_gaps': {'new': nr['edition_gaps'], 'baseline': previous['edition_gaps']},
              'route_coverage_status': {'new': nr['route_coverage_status'], 'baseline': previous['route_coverage_status']},
              'exclusion_counts': {'new': nr['exclusion_counts'], 'baseline': previous['exclusion_counts']},
              'new_usage': nr['usage'], 'baseline_usage': previous['usage'],
              'caveats': ['No meaningful pairing between attempts.',
                          'Saved edition gaps remain coverage limits; synthetic responses do not establish native route support.',
                          'Repeated reference use and tuning need confirmation on fresh cases.',
                          'Unknown provider revisions limit attribution to intended changes.']}
    route_sides = {label: {case: row['route_coverage'] for case, row in report['cases'].items()
                          if row.get('route_coverage')}
                   for label, report in (('new', nr), ('baseline', previous))}
    if any(route_sides.values()):
        result['route_coverage'] = route_sides
    write(args.out, result)


def route_comparison(new, baseline):
    def counts(routes):
        return {canonical({key: route['declaration'][key] for key in ('case', 'actor', 'action', 'object')}):
                route['route_unscored_total'] for route in routes}
    a, b = counts(new), counts(baseline)
    if not a or not b or a != b or None in a.values() or None in b.values():
        return 'Not established: declared-route unscored coverage differs or is unknown.'
    return 'Counts remain conditional on gradable routes and existing comparison requirements.'


def differences(a, b, prefix=''):
    changes = []
    if isinstance(a, dict) and isinstance(b, dict):
        for key in sorted(a.keys() | b.keys()):
            if prefix or key not in ('name', 'intended_difference'):
                changes += differences(a.get(key), b.get(key), prefix + '/' + key)
    elif a != b:
        changes.append({'path': prefix, 'baseline': a, 'new': b})
    return changes


def retry(args):
    root = Path(args.run).resolve()
    plan = read(root / 'plan.json')
    slot = next(s for s in plan['slots'] if s['id'] == args.slot)
    prior = attempts(root, slot)
    number = len(prior) + 1
    directory = root / 'attempts' / args.slot / str(number)
    directory.mkdir(parents=True, exist_ok=False)
    attempt = {'slot': args.slot, 'case': slot['case'], 'attempt': number,
               'retry_of': None if not prior else str(prior[-1].parent.relative_to(root)),
               'reason': args.reason, 'state': 'started', 'started_at': time.time(),
               'measurement': attempt_measurement(plan)}
    write(directory / 'attempt.json', attempt)
    case = next(c for c in read(root / 'edition/edition.json')['cases'] if c['id'] == slot['case'])
    started_clock = time.monotonic()
    try:
        code = invoke(plan['runner'] + ['--case', str(root / 'edition' / case_directory(case)),
            '--version', str(root / 'version.json'), '--mode', plan['mode'], '--out', str(directory)], directory)
        attempt.update(state='finished' if code == 0 else 'failed', returncode=code)
    except OSError as error:
        attempt.update(state='failed', reason=str(error))
    except KeyboardInterrupt:
        attempt.update(state='interrupted', reason='operator interruption')
        raise
    finally:
        attempt['finished_at'] = time.time()
        attempt['elapsed_seconds'] = time.monotonic() - started_clock
        write(directory / 'attempt.json', attempt)
    automatic_grade(root, case, directory, plan['scorer'])


def blind(args):
    root, dest = Path(args.run), Path(args.out)
    dest.mkdir(parents=True, exist_ok=False)
    entries = []
    sources = [root] + ([root / 'baseline'] if (root / 'baseline').exists() else [])
    for source in sources:
        for slot in read(source / 'plan.json')['slots']:
            for attempt in attempts(source, slot):
                if effective_grade(attempt.parent)['outcome'] == 'needs_human':
                    entries.append((slot, attempt.parent))
    random.SystemRandom().shuffle(entries)
    mapping, excluded = {}, []
    for slot, directory in entries:
        token = uuid.uuid4().hex
        obs = read_observation(directory / 'observation.json')
        # Runtime provides a deliberately limited evidence view with no settings or version labels.
        if obs.get('complete') is not True or obs.get('missing_evidence') or 'human_evidence' not in obs:
            excluded.append({'attempt': str(directory.relative_to(root)),
                             'reason': obs.get('reason') or 'complete anonymized human evidence unavailable',
                             'missing_evidence': obs.get('missing_evidence')})
            continue
        mapping[token] = str(directory.relative_to(root))
        write(dest / (token + '.json'), {'id': token, 'case': slot['case'],
                                       'human_criteria': effective_grade(directory).get('human_criteria'),
                                       'evidence': obs['human_evidence']})
    map_path = root / ('blind-map-' + uuid.uuid4().hex + '.json')
    write(map_path, mapping)
    print(json.dumps({'mapping': str(map_path), 'packets': len(mapping), 'excluded_attempts': excluded}))


def grade(args):
    root = Path(args.run).resolve()
    mapping = read(args.mapping)
    for item in read(args.grades):
        # The edition scorer owns judgment validity, including unresolved outcomes.
        directory = root / mapping[item['id']]
        case_id = read(directory / 'attempt.json')['case']
        source = directory.parents[2]
        plan = read(source / 'plan.json')
        edition_root = source / 'edition'
        scorer = plan['scorer']
        if (source / 'assessment.json').exists():
            assessment = read(source / 'assessment.json')
            edition_root = root / assessment['criteria_directory']
            scorer = assessment['scorer']
        case = next(c for c in read(edition_root / 'edition.json')['cases'] if c['id'] == case_id)
        stamp = str(time.time_ns())
        judgment = dict(item, case_id=case_id, grader=args.grader, recorded_at=time.time())
        judgment_path = directory / ('human-judgment-' + stamp + '.json')
        write(judgment_path, judgment)
        response = subprocess.run(scorer + ['--case', case_id, '--key', str(edition_root / case['key']),
            '--observation', str(directory / 'observation.json'), '--human', str(judgment_path)],
            capture_output=True, check=True)
        result = score_result(response.stdout)
        write(directory / ('human-grade-' + stamp + '.json'),
              dict(result, grader=args.grader, recorded_at=time.time(), judgment=str(judgment_path.relative_to(root))))


def regrade(args):
    source, dest = Path(args.run).resolve(), Path(args.out).resolve()
    shutil.copytree(source, dest)
    criteria_dir = dest / ('regrade-edition-' + uuid.uuid4().hex)
    criteria = snapshot(Path(args.edition), criteria_dir)
    assessment = {'scoring_revision': args.scoring_revision, 'criteria': criteria,
                  'scoring_identity': command_identity(command(args.scorer), args.scoring_source),
                  'criteria_directory': criteria_dir.name, 'scorer': command(args.scorer)}
    edition = read(criteria_dir / 'edition.json')
    cases = {c['id']: c for c in edition['cases']}
    stamp = str(time.time_ns())
    sources = [dest] + ([dest / 'baseline'] if (dest / 'baseline').exists() else [])
    for root in sources:
        for slot in read(root / 'plan.json')['slots']:
            case = cases[slot['case']]
            for attempt in attempts(root, slot):
                directory = attempt.parent
                if not (directory / 'observation.json').exists():
                    continue
                response = subprocess.run(command(args.scorer) + ['--case', slot['case'],
                    '--key', str(criteria_dir / case['key']),
                    '--observation', str(directory / 'observation.json')], capture_output=True, check=True)
                result = score_result(response.stdout)
                result.update(scoring_revision=args.scoring_revision, recorded_at=time.time())
                write(directory / ('regrade-' + stamp + '.json'), result)
        write(root / 'assessment.json', assessment)


def cli_json(argv):
    return json.loads(subprocess.check_output(argv))


def fetch_bytes(cli, artifact_id):
    response = cli_json(cli + ['artifact-content-fetch', artifact_id])
    item = response.get('item', response)
    data = base64.b64decode(item['contentBase64'], validate=True)
    if digest(data) != item['contentSha256'] or len(data) != item['contentSize']:
        raise ValueError('artifact bytes failed readback verification')
    return data


def publish(args):
    root, cli = Path(args.run).resolve(), command(args.cli)
    manifest = {'schema_version': SCHEMA, 'run_id': read(root / 'plan.json')['run_id'], 'files': {}}
    progress_path = root / 'publication-progress.json'
    progress = read(progress_path) if progress_path.exists() else {'run_id': manifest['run_id'], 'files': {}}
    if progress['run_id'] != manifest['run_id']:
        raise ValueError('publication progress belongs to another run')
    try:
        for path in sorted(root.rglob('*')):
            if not path.is_file() or path in (root / 'publication.json', progress_path):
                continue
            data = path.read_bytes()
            relative, sha = path.relative_to(root).as_posix(), digest(data)
            prior = progress['files'].get(relative)
            if prior and prior['sha256'] == sha:
                artifact_id = prior['artifact_id']
            else:
                response = cli_json(cli + ['artifact-record', '--kind', 'data', '--title', 'Eval ' + path.name,
                    '--path', str(path), '--work-item', args.work_item,
                    '--produced-by-assignment', args.assignment])
                artifact_id = response.get('item', response)['artifactId']
                progress['files'][relative] = {'artifact_id': artifact_id, 'sha256': sha, 'verified': False}
                write(progress_path, progress)
            if fetch_bytes(cli, artifact_id) != data:
                raise ValueError('artifact readback differs from saved evidence')
            progress['files'][relative]['verified'] = True
            write(progress_path, progress)
            manifest['files'][relative] = {'artifact_id': artifact_id, 'sha256': sha}
        write(root / 'publication.json', manifest)
        index_bytes = (root / 'publication.json').read_bytes()
        if progress.get('index_sha256') == digest(index_bytes):
            artifact_id = progress['index_artifact']
        else:
            response = cli_json(cli + ['artifact-record', '--kind', 'data', '--title', 'Eval run index',
                '--path', str(root / 'publication.json'), '--work-item', args.work_item,
                '--produced-by-assignment', args.assignment])
            artifact_id = response.get('item', response)['artifactId']
            progress.update(index_artifact=artifact_id, index_sha256=digest(index_bytes))
            write(progress_path, progress)
        if fetch_bytes(cli, artifact_id) != index_bytes:
            raise ValueError('index readback differs')
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        raise ValueError(f'publication incomplete; {len(progress["files"])} recorded file references '
                         f'retained in {progress_path}: {error}') from error
    print(json.dumps({'index_artifact': artifact_id, 'files_verified': len(manifest['files'])}))


def restore(args):
    root, cli = Path(args.out), command(args.cli)
    root.mkdir(parents=True, exist_ok=False)
    manifest = json.loads(fetch_bytes(cli, args.artifact))
    for relative, item in manifest['files'].items():
        path = root / relative
        if not path.resolve().is_relative_to(root.resolve()):
            raise ValueError('artifact index path escapes output directory')
        data = fetch_bytes(cli, item['artifact_id'])
        if digest(data) != item['sha256']:
            raise ValueError('artifact content differs from index')
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    write(root / 'publication.json', manifest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='action', required=True)
    p = sub.add_parser('run')
    for name in ('edition', 'version', 'out', 'runtime-revision', 'scoring-revision'):
        p.add_argument('--' + name, required=True)
    p.add_argument('--runner', default='evals/runtime/run-attempt')
    p.add_argument('--scorer', default='python3 evals/editions/score.py')
    p.add_argument('--mode', choices=['scripted', 'real'], required=True)
    p.add_argument('--baseline', help='saved historical run selected before execution; omit for first measurement')
    p.add_argument('--history', help='directory of saved runs, including incomplete runs')
    p.add_argument('--adopted-version', help='normalized adopted version fingerprint; choose its first complete run')
    p.add_argument('--runtime-source', action='append', default=[], help='additional measured runtime source file or directory')
    p.add_argument('--scoring-source', action='append', default=[], help='additional measured scoring source file or directory')
    p.set_defaults(func=run)
    p = sub.add_parser('retry')
    for name in ('run', 'slot', 'reason'):
        p.add_argument('--' + name, required=True)
    p.set_defaults(func=retry)
    p = sub.add_parser('compare')
    p.add_argument('--run', required=True)
    p.add_argument('--out', required=True)
    p.set_defaults(func=compare)
    p = sub.add_parser('report')
    p.add_argument('--run', required=True)
    p.set_defaults(func=lambda a: print(json.dumps(summarize(Path(a.run)), indent=2)))
    p = sub.add_parser('blind')
    p.add_argument('--run', required=True)
    p.add_argument('--out', required=True)
    p.set_defaults(func=blind)
    p = sub.add_parser('grade')
    for name in ('run', 'mapping', 'grades', 'grader'):
        p.add_argument('--' + name, required=True)
    p.set_defaults(func=grade)
    p = sub.add_parser('regrade')
    for name in ('run', 'edition', 'scorer', 'scoring-revision', 'out'):
        p.add_argument('--' + name, required=True)
    p.add_argument('--scoring-source', action='append', default=[])
    p.set_defaults(func=regrade)
    p = sub.add_parser('publish')
    for name in ('run', 'work-item', 'assignment'):
        p.add_argument('--' + name, required=True)
    p.add_argument('--cli', default='tightbeam')
    p.set_defaults(func=publish)
    p = sub.add_parser('restore')
    p.add_argument('--artifact', required=True)
    p.add_argument('--out', required=True)
    p.add_argument('--cli', default='tightbeam')
    p.set_defaults(func=restore)
    args = parser.parse_args()
    args.func(args)


if __name__ == '__main__':
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except (ValueError, OSError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
