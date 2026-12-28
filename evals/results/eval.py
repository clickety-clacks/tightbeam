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
    ids = [case['id'] for case in edition['cases']]
    if len(set(ids)) != 8:
        raise ValueError('edition case ids must be unique')
    source = Path(__file__).read_bytes()
    (root / 'results-source.py').write_bytes(source)
    runner = command(args.runner)
    scorer = command(args.scorer)
    revisions = {'results': digest(source), 'runtime': args.runtime_revision,
                 'scoring': args.scoring_revision}
    write(root / 'version.json', version)
    write(root / 'edition-fingerprint.json', {'files': files, 'revisions': revisions})
    baseline = None
    baseline_path = args.baseline
    history = []
    if args.history:
        for candidate in Path(args.history).glob('*/plan.json'):
            previous = read(candidate)
            history.append({'run_id': previous['run_id'], 'created_at': previous['created_at'],
                            'path': str(candidate.parent.resolve()),
                            'version_fingerprint': previous['version_fingerprint'],
                            'coverage': summarize(candidate.parent)['coverage']})
        if not baseline_path and args.adopted_version:
            eligible = [entry for entry in history if entry['version_fingerprint'] == args.adopted_version
                        and entry['coverage'] == 'complete'
                        and read(Path(entry['path']) / 'plan.json')['edition_fingerprint'] == digest(canonical(files))]
            if eligible:
                baseline_path = min(eligible, key=lambda entry: entry['created_at'])['path']
    write(root / 'history.json', history)
    if baseline_path:
        baseline_root = Path(baseline_path).resolve()
        baseline = read(baseline_root / 'plan.json')
        # Preserve the chosen historical record before observing any new result.
        shutil.copytree(baseline_root, root / 'baseline')
    plan = {'schema_version': SCHEMA, 'run_id': str(uuid.uuid4()), 'created_at': time.time(),
            'mode': args.mode, 'version_fingerprint': digest(canonical(config)),
            'edition_fingerprint': digest(canonical(files)), 'revisions': revisions,
            'baseline': None if baseline is None else {'run_id': baseline['run_id'],
                'plan_sha256': digest((root / 'baseline/plan.json').read_bytes())},
            'intended_difference': version.get('intended_difference'),
            'runner': runner, 'scorer': scorer, 'historical_runs': history,
            'slots': [{'id': f'{repeat + 1:02}-{case["id"]}', 'case': case['id'],
                       'repeat': repeat + 1} for repeat in range(6) for case in edition['cases']]}
    write(root / 'plan.json', plan)
    write(root / 'state.json', {'state': 'running'})
    cases = {case['id']: case for case in edition['cases']}
    try:
        for slot in plan['slots']:
            case = cases[slot['case']]
            directory = root / 'attempts' / slot['id'] / '1'
            directory.mkdir(parents=True)
            attempt = {'slot': slot['id'], 'case': slot['case'], 'attempt': 1,
                       'retry_of': None, 'started_at': time.time(), 'state': 'started'}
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
                write(directory / 'attempt.json', attempt)
            automatic_grade(root, case, directory, scorer)
    except KeyboardInterrupt:
        write(root / 'state.json', {'state': 'interrupted'})
        return
    write(root / 'state.json', {'state': 'finished'})
    write(root / 'report.json', summarize(root))


def automatic_grade(root, case, directory, scorer):
    attempt = read(directory / 'attempt.json')
    observation = directory / 'observation.json'
    grade = {'outcome': 'unscored', 'reason': 'missing observation', 'evidence_refs': [],
             'prevented_mistakes': []}
    if observation.exists() and attempt['state'] == 'finished':
        key = root / 'edition' / case['key']
        try:
            response = subprocess.run(scorer + ['--case', case['id'], '--key', str(key),
                                      '--observation', str(observation)], capture_output=True, check=False)
            (directory / 'scorer-stdout.txt').write_bytes(response.stdout)
            (directory / 'scorer-stderr.txt').write_bytes(response.stderr)
            if response.returncode:
                grade['reason'] = f'scorer failed: exit {response.returncode}'
            else:
                grade = json.loads(response.stdout)
                if grade['outcome'] not in OUTCOMES or not grade.get('reason'):
                    raise ValueError('invalid outcome or missing reason')
        except (OSError, ValueError, KeyError) as error:
            grade = {'outcome': 'unscored', 'reason': str(error)}
    elif attempt['state'] != 'finished':
        grade['reason'] = 'runtime ' + attempt['state']
    write(directory / 'automatic-grade.json', grade)


def attempts(root, slot):
    return sorted((root / 'attempts' / slot['id']).glob('*/attempt.json'), key=lambda p: int(p.parent.name))


def effective_grade(directory):
    grades = list(directory.glob('human-grade-*.json')) + list(directory.glob('regrade-*.json'))
    path = directory / 'automatic-grade.json'
    original = read(path) if path.exists() else {'outcome': 'unscored', 'reason': 'grading incomplete'}
    if grades:
        return dict(original, **read(max(grades, key=lambda p: read(p)['recorded_at'])))
    return original


def summarize(root):
    root = Path(root)
    plan = read(root / 'plan.json')
    cases = {}
    usage = []
    for slot in plan['slots']:
        row = cases.setdefault(slot['case'], {'pass': 0, 'miss': 0, 'needs_human': 0,
                  'unscored': 0, 'omitted': 0, 'attempts': [], 'independent': True})
        paths = attempts(root, slot)
        if not paths:
            row['omitted'] += 1
            row['attempts'].append({'slot': slot['id'], 'reason': 'planned attempt omitted'})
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
            obs = read(obs_path) if obs_path.exists() else {}
            if attempt['state'] != 'finished' or obs.get('complete') is False or obs.get('setup_status') == 'unscored' or obs.get('outcome_status') == 'unscored':
                if len(paths) == 1:
                    row[grade['outcome']] -= 1
                    row['unscored'] += 1
                row['attempts'][-1]['grade'] = dict(grade, outcome='unscored', reason='incomplete runtime evidence')
            observed = obs.get('actual_settings')
            if not observed or obs.get('independent') is not True or obs.get('mode') != 'real':
                row['independent'] = False
            row.setdefault('actual_settings', []).append(observed)
            usage.append({'slot': slot['id'], 'attempt': attempt['attempt'],
                          'usage': obs.get('usage'), 'resources': obs.get('resources'),
                          'observed_roles': obs.get('roles'), 'missing_reason': obs.get('usage_missing_reason')
                          or ('missing quantities: ' + ', '.join(k for k in ('turns', 'model_calls', 'input_tokens', 'output_tokens', 'reported_usd') if (obs.get('usage') or {}).get(k) is None)
                              if any((obs.get('usage') or {}).get(k) is None for k in ('turns', 'model_calls', 'input_tokens', 'output_tokens', 'reported_usd')) else None),
                          'elapsed_seconds': attempt.get('finished_at', time.time()) - attempt['started_at']})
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
    for judgment_path in (root / 'attempts').glob('*/*/human-judgment-*.json'):
        judgment = read(judgment_path)
        human_grading.append({'judgment': str(judgment_path.relative_to(root)),
                              'grader': judgment['grader'],
                              'seconds': judgment.get('grading_seconds'),
                              'missing_reason': None if judgment.get('grading_seconds') is not None
                              else 'human grading time not reported'})
    return {'schema_version': SCHEMA, 'run_id': plan['run_id'], 'mode': plan['mode'],
            'version_fingerprint': plan['version_fingerprint'], 'cases': cases, 'usage': usage,
            'known_usage_totals': totals, 'missing_usage': missing_usage,
            'human_grading': human_grading,
            'forecast_next_48': {'basis': 'all recorded attempts, including failures and retries',
                'known_totals_scaled': {k: v * 48 / len(usage) for k, v in totals.items()} if usage else {},
                'complete': not missing_usage and len(usage) == 48},
            'stored_bytes': sum(p.stat().st_size for p in root.rglob('*') if p.is_file()),
            'coverage': 'complete' if all(len(attempts(root, s)) == 1 and
                effective_grade(attempts(root, s)[0].parent)['outcome'] in ('pass', 'miss')
                for s in plan['slots']) else 'incomplete',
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
    nr, previous = summarize(new), summarize(old)
    nf, of = read(new / 'edition-fingerprint.json'), read(old / 'edition-fingerprint.json')
    rows, probabilities = [], []
    new_edition, old_edition = read(new / 'edition/edition.json'), read(old / 'edition/edition.json')
    old_cases = {c['id']: c for c in old_edition['cases']}
    for case in new_edition['cases']:
        case_id = case['id']
        a, b = nr['cases'][case_id], previous['cases'].get(case_id)
        reasons = []
        if np['mode'] != 'real' or op['mode'] != 'real':
            reasons.append('scripted evidence is not model performance')
        assessment = read(new / 'assessment.json') if (new / 'assessment.json').exists() else None
        same_assessment = assessment is not None and (old / 'assessment.json').exists() and assessment == read(old / 'assessment.json')
        old_case = old_cases.get(case_id)
        if old_case is None or case_files(case, nf['files'], not same_assessment) != case_files(old_case, of['files'], not same_assessment):
            reasons.append('case material or grading changed; regrade both saved originals when appropriate')
        revisions_new, revisions_old = dict(np['revisions']), dict(op['revisions'])
        if same_assessment:
            revisions_new['scoring'] = revisions_old['scoring'] = assessment['scoring_revision']
        if revisions_new != revisions_old:
            reasons.append('runner or scoring revisions differ')
        for label, row in [('new', a), ('baseline', b)]:
            if not row or row['pass'] + row['miss'] != 6 or not row['independent']:
                reasons.append(label + ' lacks six comparable independent scored attempts')
            elif any(s != row['actual_settings'][0] for s in row['actual_settings']):
                reasons.append(label + ' actual settings varied within case')
        p = fisher(a['pass'], a['miss'], b['pass'], b['miss']) if not reasons else 1.
        probabilities.append(p)
        rows.append({'case': case_id, 'new': {k: a[k] for k in ('pass', 'miss', 'unscored', 'omitted')},
                     'baseline': None if b is None else {k: b[k] for k in ('pass', 'miss', 'unscored', 'omitted')},
                     'excluded_reasons': reasons, 'p': None if reasons else p})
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
    result = {'planned_checks': 8, 'alpha': .05, 'cases': rows,
              'intended_difference': np['intended_difference'],
              'configuration_changes': differences(read(old / 'version.json'), read(new / 'version.json')),
              'new_usage': nr['usage'], 'baseline_usage': previous['usage'],
              'caveats': ['No meaningful pairing between attempts.',
                          'Repeated reference use and tuning need confirmation on fresh cases.',
                          'Unknown provider revisions limit attribution to intended changes.']}
    write(args.out, result)


def differences(a, b, prefix=''):
    changes = []
    if isinstance(a, dict) and isinstance(b, dict):
        for key in sorted(a.keys() | b.keys()):
            if key not in ('name', 'intended_difference'):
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
               'reason': args.reason, 'state': 'started', 'started_at': time.time()}
    write(directory / 'attempt.json', attempt)
    case = next(c for c in read(root / 'edition/edition.json')['cases'] if c['id'] == slot['case'])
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
    mapping = {}
    for slot, directory in entries:
        token = uuid.uuid4().hex
        obs = read(directory / 'observation.json')
        # Runtime provides a deliberately limited evidence view with no settings or version labels.
        if 'human_evidence' not in obs:
            raise ValueError('human_evidence missing; do not expose a raw observation to graders')
        mapping[token] = str(directory.relative_to(root))
        write(dest / (token + '.json'), {'id': token, 'case': slot['case'],
                                       'human_criteria': effective_grade(directory).get('human_criteria'),
                                       'evidence': obs['human_evidence']})
    map_path = root / ('blind-map-' + uuid.uuid4().hex + '.json')
    write(map_path, mapping)
    print(json.dumps({'mapping': str(map_path), 'packets': len(mapping)}))


def grade(args):
    root = Path(args.run).resolve()
    mapping = read(args.mapping)
    for item in read(args.grades):
        if item['outcome'] not in OUTCOMES or not item.get('reason') or not item.get('evidence_refs'):
            raise ValueError('each human judgment needs outcome, reason and evidence references')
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
        result = json.loads(response.stdout)
        if result['outcome'] not in OUTCOMES or not result.get('reason'):
            raise ValueError('invalid human scoring response')
        write(directory / ('human-grade-' + stamp + '.json'),
              dict(result, grader=args.grader, recorded_at=time.time(), judgment=str(judgment_path.relative_to(root))))


def regrade(args):
    source, dest = Path(args.run).resolve(), Path(args.out).resolve()
    shutil.copytree(source, dest)
    criteria_dir = dest / ('regrade-edition-' + uuid.uuid4().hex)
    criteria = snapshot(Path(args.edition), criteria_dir)
    assessment = {'scoring_revision': args.scoring_revision, 'criteria': criteria,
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
                result = json.loads(response.stdout)
                if result['outcome'] not in OUTCOMES or not result.get('reason'):
                    raise ValueError('invalid regrade')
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
    # Controller invokes this outside the guest; credentials never enter the evidence bundle.
    for path in sorted(root.rglob('*')):
        if not path.is_file() or path.name == 'publication.json':
            continue
        data = path.read_bytes()
        response = cli_json(cli + ['artifact-record', '--kind', 'data', '--title', 'Eval ' + path.name,
                                  '--path', str(path), '--work-item', args.work_item,
                                  '--produced-by-assignment', args.assignment])
        item = response.get('item', response)
        artifact_id = item['artifactId']
        if fetch_bytes(cli, artifact_id) != data:
            raise ValueError('artifact readback differs from saved evidence')
        manifest['files'][path.relative_to(root).as_posix()] = {'artifact_id': artifact_id, 'sha256': digest(data)}
    write(root / 'publication.json', manifest)
    response = cli_json(cli + ['artifact-record', '--kind', 'data', '--title', 'Eval run index',
        '--path', str(root / 'publication.json'), '--work-item', args.work_item,
        '--produced-by-assignment', args.assignment])
    artifact_id = response.get('item', response)['artifactId']
    if fetch_bytes(cli, artifact_id) != (root / 'publication.json').read_bytes():
        raise ValueError('index readback differs')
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
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
