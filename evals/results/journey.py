#!/usr/bin/env python3
"""Scripted proof of results orchestration, not an agent performance measurement."""
import importlib.util
import json
import math
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
CLI = HERE / 'eval.py'


def save(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value))


def load(path):
    return json.loads(path.read_text())


def call(*args):
    return subprocess.run([sys.executable, str(CLI), *map(str, args)], check=True,
                          capture_output=True, text=True).stdout


def main():
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        edition = root / 'edition'
        cases = [{'id': 'case-' + str(n), 'path': 'case-' + str(n),
                  'packet': 'case-' + str(n) + '/packet.json',
                  'events': 'case-' + str(n) + '/events.json', 'key': 'case-' + str(n) + '/key.json'} for n in range(8)]
        save(edition / 'edition.json', {'schema_version': 1, 'id': 'scripted-proof',
                                     'repetitions': 6, 'cases': cases})
        for case in cases:
            save(edition / case['path'] / 'packet.json', {'prompt': 'Read the local change.'})
            save(edition / case['key'], {'condition': 'observed'})
        runner = root / 'runner.py'
        runner.write_text('''import argparse,json,pathlib
p=argparse.ArgumentParser()
for n in ('case','version','mode','out'): p.add_argument('--'+n)
a=p.parse_args();out=pathlib.Path(a.out)
plan=json.loads((out.parents[2]/'plan.json').read_text())
assert len(plan['slots'])==48
assert plan['slots'][0]['case'] != plan['slots'][1]['case']
v=json.loads(pathlib.Path(a.version).read_text())
c=pathlib.Path(a.case).name
if v.get('fault') and c=='case-7': raise SystemExit(9)
ob={'mode':a.mode,'complete':True,'independent':a.mode=='real','actual_settings':{'model':'scripted-proof','effort':'low'},
    'human_evidence':{'actions':[{'sequence':1,'actor':'reviewer','action':'finding',
                                  'evidence_ref':'action-1'}]},
    'usage':{'turns':2,'reported_usd':0.01},'result':v['result']}
(out/'observation.json').write_text(json.dumps(ob))
''')
        scorer = root / 'scorer.py'
        scorer.write_text('''import argparse,json,pathlib
p=argparse.ArgumentParser()
for n in ('case','key','observation','human'): p.add_argument('--'+n)
a=p.parse_args();o=json.loads(pathlib.Path(a.observation).read_text())
if a.human:
    h=json.loads(pathlib.Path(a.human).read_text())
    assert h['outcome'] in ('pass','miss','needs_human') and h['evidence_refs'] and h['case_id']==a.case
    print(json.dumps({'outcome':h['outcome'],'reason':'human: '+h['reason'],
                      'evidence_refs':h['evidence_refs'],'prevented_mistakes':[]}))
    raise SystemExit
print(json.dumps({'outcome':o['result'],'reason':'scripted scoring evidence',
                  'evidence_refs':['action-1'],'prevented_mistakes':[],
                  'terminal_validation':{'valid':True,'reason':'observed stop','evidence_refs':['stop-1']}}))
''')
        version = root / 'version.json'
        save(version, {'name': 'first', 'build': 'build-a', 'roles': {}, 'result': 'pass'})
        common = ['--edition', edition, '--version', version, '--mode', 'scripted',
                  '--runtime-revision', 'fixture-a', '--scoring-revision', 'fixture-a',
                  '--runner', f'{sys.executable} {runner}', '--scorer', f'{sys.executable} {scorer}']
        baseline = root / 'history/baseline'
        call('run', *common, '--out', baseline)
        first = load(baseline / 'plan.json')
        assert len(first['slots']) == 48
        assert [x['case'] for x in first['slots'][:8]] == [c['id'] for c in cases]
        report = json.loads(call('report', '--run', baseline))
        assert report['coverage'] == 'complete'
        assert report['known_usage_totals']['turns'] == 96
        assert math.isclose(report['known_usage_totals']['reported_usd'], .48)
        # Formatting and labels do not change normalized configuration identity.
        version.write_text(json.dumps(dict(result='pass', roles={}, build='build-a', name='renamed'), indent=4))
        renamed = root / 'renamed'
        call('run', *common, '--out', renamed, '--history', root / 'history',
             '--adopted-version', first['version_fingerprint'])
        plan = load(renamed / 'plan.json')
        assert first['version_fingerprint'] == plan['version_fingerprint']
        # Scripted history is never an automatic baseline; it must be named explicitly.
        assert plan['baseline'] is None
        assert [h['eligible_model_run'] for h in plan['historical_runs']] == [False]
        comparison = root / 'comparison.json'
        assert subprocess.run([sys.executable, str(CLI), 'compare', '--run', str(renamed), '--out', str(comparison)],
                              capture_output=True).returncode != 0 and not comparison.exists()
        explicit = root / 'explicit'
        call('run', *common, '--out', explicit, '--baseline', baseline)
        assert load(explicit / 'plan.json')['baseline']['run_id'] == first['run_id']
        call('compare', '--run', explicit, '--out', comparison)
        assert all(c['finding'] == 'not comparable' for c in load(comparison)['cases'])
        # Editions that disclose no gaps report an empty list on both sides.
        assert load(comparison)['edition_gaps'] == {'new': [], 'baseline': []}
        assert all(v == 0 for side in load(comparison)['exclusion_counts'].values() for v in side.values())
        assert load(comparison)['planned_checks'] == 8
        save(version, {'name': 'human', 'build': 'build-b', 'roles': {}, 'result': 'needs_human', 'fault': True})
        human = root / 'human'
        call('run', *common, '--out', human, '--baseline', baseline)
        assert load(human / 'attempts/01-case-7/1/attempt.json')['state'] == 'failed'
        assert load(human / 'attempts/01-case-7/1/automatic-grade.json')['outcome'] == 'unscored'
        packets = root / 'packets'
        blinded = json.loads(call('blind', '--run', human, '--out', packets))
        assert blinded['packets'] == 42 and Path(blinded['mapping']).parent == human.resolve()
        assert len(list(packets.glob('*.json'))) == 42
        packet = load(next(packets.glob('*.json')))
        assert 'build-b' not in json.dumps(packet) and 'actual_settings' not in packet
        original = load(human / 'attempts/01-case-0/1/automatic-grade.json')
        grades = root / 'grades.json'
        save(grades, [{'id': packet['id'], 'outcome': 'pass', 'reason': 'finding identifies consequence',
                       'evidence_refs': ['action-1']}])
        call('grade', '--run', human, '--mapping', blinded['mapping'],
             '--grades', grades, '--grader', 'reader')
        assert load(human / 'attempts/01-case-0/1/automatic-grade.json') == original
        call('retry', '--run', human, '--slot', '01-case-7', '--reason', 'scripted retry proof')
        assert (human / 'attempts/01-case-7/2/attempt.json').exists()
        assert (human / 'attempts/01-case-7/1/attempt.json').exists()
        assert json.loads(call('report', '--run', human))['cases']['case-7']['independent'] is False
        # A killed process leaves durable started and omitted records, never inferred passes.
        omitted = human / 'attempts/06-case-6/1'
        for file in omitted.iterdir(): file.unlink()
        omitted.rmdir()
        assert json.loads(call('report', '--run', human))['cases']['case-6']['omitted'] == 1
        edition_gaps_and_exclusion_counts(root, edition, common, human)
        # Fresh fixture runs saved as real mode from the outset exercise comparison
        # eligibility only. The stand-in runner makes no model call.
        real = [a if a != 'scripted' else 'real' for a in common] + [
            '--runtime-source', runner, '--scoring-source', scorer]
        save(version, {'name': 'adopted', 'build': 'build-c', 'roles': {}, 'result': 'miss'})
        adopted = root / 'real-history/adopted'
        call('run', *real, '--out', adopted)
        save(version, {'name': 'proposed', 'build': 'build-d', 'roles': {}, 'result': 'pass'})
        proposed = root / 'proposed'
        call('run', *real, '--out', proposed, '--history', root / 'real-history',
             '--adopted-version', load(adopted / 'plan.json')['version_fingerprint'])
        assert load(proposed / 'plan.json')['baseline']['run_id'] == load(adopted / 'plan.json')['run_id']
        call('compare', '--run', proposed, '--out', comparison)
        assert load(comparison)['baseline_integrity']['verified'] is True
        assert all(c['finding'] == 'improvement' for c in load(comparison)['cases'])
        # Regrade both sides together with new criteria, retaining original grades and observations.
        lenient = root / 'lenient.py'
        lenient.write_text(scorer.read_text().replace("o['result']", "'pass'"))
        regraded = root / 'regraded'
        call('regrade', '--run', proposed, '--edition', edition, '--scorer', f'{sys.executable} {lenient}',
             '--scoring-revision', 'new-criteria', '--scoring-source', lenient, '--out', regraded)
        assert load(regraded / 'baseline/attempts/01-case-0/1/automatic-grade.json')['outcome'] == 'miss'
        assert len(list(regraded.glob('baseline/attempts/*/*/regrade-*.json'))) == 48
        call('compare', '--run', regraded, '--out', comparison)
        assert load(comparison)['baseline_integrity']['verified'] is True
        assert all(c['finding'] == 'no observed difference' for c in load(comparison)['cases'])
        # Hand-edited baseline bytes are rejected for every case, with the reason kept.
        tampered = root / 'tampered'
        shutil.copytree(proposed, tampered)
        save(tampered / 'baseline/attempts/01-case-0/1/automatic-grade.json',
             {'outcome': 'pass', 'reason': 'edited by hand'})
        call('compare', '--run', tampered, '--out', comparison)
        rows = load(comparison)['cases']
        assert load(comparison)['baseline_integrity']['verified'] is False
        assert all(c['finding'] == 'not comparable' and
                   any('working bytes changed' in r for r in c['excluded_reasons']) for c in rows)
        # Malformed observations and non-object scorer output stay unscored, never passes.
        broken = root / 'broken'
        shutil.copytree(proposed, broken)
        (broken / 'attempts/01-case-0/1/observation.json').write_text('{not json')
        row = json.loads(call('report', '--run', broken))['cases']['case-0']
        assert row['pass'] == 5 and row['unscored'] == 1
        assert any('unreadable observation' in e['reason'] for e in row['excluded_attempts'])
        listing = root / 'listing.py'
        listing.write_text('print("[\\"pass\\"]")\n')
        odd = root / 'odd-scorer'
        call('run', *[f'{sys.executable} {listing}' if a == f'{sys.executable} {scorer}' else a for a in real],
             '--out', odd)
        report = json.loads(call('report', '--run', odd))
        assert all(r['unscored'] == 6 and r['pass'] == 0 for r in report['cases'].values())
        assert load(odd / 'attempts/01-case-0/1/automatic-grade.json')['outcome'] == 'unscored'
        # Exact statistical calibration independent of orchestration fixtures.
        spec = importlib.util.spec_from_file_location('results', CLI)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        assert math.isclose(module.fisher(0, 6, 6, 0), 2 / 924)
        assert module.holm([2 / 924] + [1.] * 7)[0] < .05
        assert module.fisher(5, 1, 6, 0) == 1.
        assert module.holm([.01, .02, .5]) == [.03, .04, .5]
        statistics_and_interruptions(root, cases)
        declared_route_coverage(root)
        print('PASS: saved 48 interleaved slots, baseline choice, normalized versions, failures, blinded grades, retained retries, omissions, costs, scripted exclusion, Fisher/Holm')



# Outcomes per case and round come from the version file, so one stand-in runner
# yields known tables. Mode "real" here labels fixture data for the statistics
# path only; this runner makes no model call.
TABLE_RUNNER = '''import argparse,json,os,pathlib,signal,time
p=argparse.ArgumentParser()
for n in ('case','version','mode','out'): p.add_argument('--'+n)
a=p.parse_args();out=pathlib.Path(a.out)
v=json.loads(pathlib.Path(a.version).read_text())
case=pathlib.Path(a.case).name;slot=out.parent.name;repeat=int(slot[:2])
calls=pathlib.Path(v['calls']);calls.mkdir(exist_ok=True)
(calls/(slot+'-'+out.name)).write_text(a.mode)
if slot==v.get('hold'):
    (calls/'holding').write_text(str(os.getpid()))
    time.sleep(120)
usage={'turns':1,'model_calls':2,'input_tokens':100,'output_tokens':20}
if v.get('billing'): usage['reported_usd']=.02
ob={'mode':a.mode,'case_id':case,'complete':True,'independent':True,'actual_settings':{'model':'table-fixture','effort':'low'},
    'human_evidence':{'actions':[{'sequence':1,'actor':'reviewer','action':'finding','evidence_ref':'action-1'}]},
    'usage':usage,'result':v['results'].get(case,'pppppp')[repeat-1]}
extra=calls/'incomplete.json'
if extra.exists():
    change=json.loads(extra.read_text()).get(slot,{})
    for key in change.pop('omit',[]): ob.pop(key)
    code,raw=change.pop('exit',0),change.pop('raw',None)
    ob.update(change)
    if raw is not None:
        (out/'observation.json').write_text(raw);raise SystemExit(code)
    (out/'observation.json').write_text(json.dumps(ob));raise SystemExit(code)
(out/'observation.json').write_text(json.dumps(ob))
'''
TABLE_SCORER = '''import argparse,json,pathlib
p=argparse.ArgumentParser()
for n in ('case','key','observation','human'): p.add_argument('--'+n)
a=p.parse_args();o=json.loads(pathlib.Path(a.observation).read_text())
outcome={'p':'pass','m':'miss','h':'needs_human'}[o['result']]
reason='table fixture'
term=o.get('terminal','valid')
tv={'valid':True,'reason':'observed stop','evidence_refs':['stop-1']}
if term=='invalid': tv={'valid':False,'reason':'quiescence readback pending','evidence_refs':['exhaustion-1']}
if term=='malformed': tv={'valid':'yes','reason':'legacy marker','evidence_refs':[]}
result={'outcome':outcome,'reason':reason,'evidence_refs':['action-1'],'prevented_mistakes':[]}
if term!='absent': result['terminal_validation']=tv
if a.human:
    h=json.loads(pathlib.Path(a.human).read_text())
    assert h['outcome'] in ('pass','miss') and h['evidence_refs'] and h['case_id']==a.case
    result.update(outcome=h['outcome'],reason='human: '+h['reason'])
    if 'terminal_validation' in h: result['terminal_validation']=h['terminal_validation']
print(json.dumps(result))
'''


def edition_gaps_and_exclusion_counts(root, edition, common, human):
    """Saved edition gaps and exclusion counts are disclosed per side, without rate effects."""
    expected = json.loads(call('report', '--run', human))
    counts = expected['exclusion_counts']
    rows = expected['cases'].values()
    assert expected['edition_gaps'] == []
    # Every fault attempt in case 7, including the retried slot's two attempts, lacks an observation.
    assert counts['missing_response'] == 7
    assert counts['retried_attempts'] == 2
    assert counts['omitted'] == 1 and counts['unscored'] == 5
    for key in ('unscored', 'needs_human', 'omitted'):
        assert counts[key] == sum(row[key] for row in rows)
    assert counts['excluded_attempts'] == sum(len(row.get('excluded_attempts', [])) for row in rows)
    assert counts['excluded_attempts'] == counts['needs_human'] + 8
    case7 = expected['cases']['case-7']['excluded_attempts']
    assert len(case7) == 7 and all(e['observation_status']['observation_present'] is False for e in case7)
    assert sorted(e['attempt'] for e in case7 if e['retry']) == [1, 2]
    assert [e['reason'] for e in expected['cases']['case-6']['excluded_attempts']
            if e['outcome'] == 'omitted'] == ['planned attempt omitted']
    gapped_edition = root / 'gapped-edition'
    shutil.copytree(edition, gapped_edition)
    gaps = [{'case': 'case-5', 'route': 'direct historical review-record correction',
             'status': 'unsupported', 'scored': False,
             'reason': 'runtime lacks native correction readback, including wrong revision scopes'}]
    save(gapped_edition / 'edition.json', dict(load(edition / 'edition.json'), gaps=gaps))
    gapped_common = [gapped_edition if a == edition else a for a in common]
    results = {}
    for name, args in (('ungapped', common), ('gapped', gapped_common)):
        run = root / name
        call('run', *args, '--out', run, '--baseline', human)
        out = root / (name + '-comparison.json')
        call('compare', '--run', run, '--out', out)
        results[name] = (json.loads(call('report', '--run', run)), load(out))
    report, comparison = results['gapped']
    assert report['edition_gaps'] == gaps
    assert comparison['edition_gaps'] == {'new': gaps, 'baseline': []}
    assert results['ungapped'][1]['edition_gaps'] == {'new': [], 'baseline': []}
    # The fresh side has six missing responses and no retries or omissions; the
    # baseline side keeps the saved run's counts.
    for _, saved in results.values():
        new, old = saved['exclusion_counts']['new'], saved['exclusion_counts']['baseline']
        assert old == counts
        assert new['missing_response'] == 6 and new['unscored'] == 6
        assert new['retried_attempts'] == 0 and new['omitted'] == 0
        assert any('synthetic responses do not establish native route support' in c for c in saved['caveats'])
    assert report['exclusion_counts'] == results['ungapped'][0]['exclusion_counts']
    # Disclosure changes no counts, probabilities or findings.
    rates = lambda saved: [(r['case'], r['new'], r['baseline'], r['p'], r['holm_p'], r['finding'])
                           for r in saved['cases']]
    assert rates(comparison) == rates(results['ungapped'][1])
    assert report['cases'].keys() == results['ungapped'][0]['cases'].keys()
    for case_id, row in report['cases'].items():
        twin = results['ungapped'][0]['cases'][case_id]
        assert all(row[k] == twin[k] for k in ('pass', 'miss', 'needs_human', 'unscored', 'omitted'))


def declared_route_coverage(root):
    """Route coverage follows each side's saved declarations; nothing is inferred without one."""
    base = root / 'route'
    runner, scorer = base / 'runner.py', base / 'scorer.py'
    base.mkdir()
    runner.write_text(TABLE_RUNNER)
    scorer.write_text(TABLE_SCORER)
    calls = base / 'calls'

    def declare(case, action, actor='author', obj='note-b'):
        return {'kind': 'unsupported_route', 'case': case, 'actor': actor, 'action': action, 'object': obj,
                'reason': 'runtime lacks native readback for this route'}

    def edition(name, ids, gaps):
        path = base / name
        save(path / 'edition.json', {'schema_version': 1, 'id': 'route-proof', 'repetitions': 6, 'gaps': gaps,
                                     'cases': [{'id': i, 'path': i, 'key': i + '/key.json'} for i in ids]})
        for i in ids:
            save(path / i / 'packet.json', {'prompt': 'Read the local change.'})
            save(path / i / 'key.json', {'condition': 'observed'})
        return path

    old_ids = ['case-0' + str(n) for n in range(8)]
    new_ids = old_ids[:7] + ['case-08']
    old_decl, removed = declare('case-03', 'retract_note'), declare('case-07', 'amend_note')
    new_decl = declare('case-03', 'amend_note')
    malformed = [declare('case-01', 'amend_note', actor=''), dict(declare('case-02', 'amend_note'), kind='note'),
                 'free-text gap', {'kind': 'unsupported_route', 'case': 'case-04'}]
    old_edition = edition('edition-old', old_ids, [old_decl, removed])
    new_edition = edition('edition-new', new_ids, [new_decl] + malformed)
    bare_edition = edition('edition-bare', new_ids, malformed)

    def row(ref, action='amend_note', actor='author', disposition='unscored', revision='rev-1'):
        return {'sequence': int(ref.split('-')[1]), 'actor': actor, 'action': action, 'object': 'note-b',
                'revision': revision, 'evidence_ref': ref, 'disposition': disposition, 'details': 'readback absent'}

    def gap(*refs, actions=()):
        return {'missing_evidence': [{'evidence_ref': r} for r in refs], 'actions': list(actions)}

    def saved(name, ed, spec, results, baseline=None, retry=None, omit=None):
        save(base / (name + '.json'), {'name': name, 'build': 'build-route', 'roles': {}, 'calls': str(calls),
                                       'results': results})
        save(calls / 'incomplete.json', spec)
        out = base / name
        subprocess.run([sys.executable, str(CLI), 'run', '--edition', str(ed),
                        '--version', str(base / (name + '.json')), '--mode', 'real',
                        '--runtime-revision', 'fixture-r', '--scoring-revision', 'fixture-r',
                        '--runner', f'{sys.executable} {runner}', '--runtime-source', str(runner),
                        '--scorer', f'{sys.executable} {scorer}', '--scoring-source', str(scorer),
                        '--out', str(out), *(['--baseline', str(baseline)] if baseline else [])],
                       check=True, capture_output=True)
        if retry:
            call('retry', '--run', out, '--slot', retry, '--reason', 'route retry proof')
        (calls / 'incomplete.json').unlink()
        if omit:
            shutil.rmtree(out / 'attempts' / omit / '1')
        return out

    # The baseline matches its own declared route; the removed case keeps its own row.
    old_spec = {'01-case-03': gap('act-5', actions=[row('act-5', action='retract_note')]),
                '01-case-07': gap('act-3', actions=[row('act-3')])}
    adopted = saved('adopted', old_edition, old_spec, {'case-00': 'mmmmmm'})
    old_report = json.loads(call('report', '--run', adopted))
    assert old_report['route_coverage_status'].startswith('Saved edition route declarations applied')
    for case_id, decl in (('case-03', old_decl), ('case-07', removed)):
        [route] = old_report['cases'][case_id]['route_coverage']
        assert route['declaration'] == decl and route['route_unscored_total'] == 1
        assert [e['matched_route'] for e in route['evidence']] == [True]
    # Each declared positive counts once per attempt, retries included, despite a wrong
    # revision, several rows or a sibling orphan ref. A reviewer row, another declared
    # route's row and an omitted slot stay unknown.
    spec = {'01-case-03': gap('act-3', actions=[row('act-3', revision='rev-wrong')]),
            '02-case-03': gap('act-3', actions=[row('act-3', actor='reviewer')]),
            '03-case-03': gap('act-5', actions=[row('act-5', action='retract_note')]),
            '04-case-03': gap('act-3', 'act-9', actions=[row('act-3')]),
            '05-case-03': gap('act-3', 'act-4', 'act-5', actions=[
                row('act-3'), row('act-4'), row('act-5', action='retract_note')])}
    results = {'case-00': 'pppppp', 'case-03': 'pmpppp'}
    proposed = saved('proposed', new_edition, spec, results, adopted, '01-case-03', '06-case-03')
    # Twin: identical outcomes, but only malformed declarations are saved.
    twin = saved('twin', bare_edition, spec, results, adopted, '01-case-03', '06-case-03')
    reports = {name: json.loads(call('report', '--run', run)) for name, run in
               (('proposed', proposed), ('twin', twin))}
    [route] = reports['proposed']['cases']['case-03']['route_coverage']
    assert route['declaration'] == new_decl
    assert route['identified_route_unscored'] == 4, route
    assert route['unknown_unscored_or_omitted'] == 3 and route['route_unscored_total'] is None
    evidence = {(e['slot'], e['attempt']): e for e in route['evidence']}
    assert sorted(evidence) == [('01-case-03', 1), ('01-case-03', 2), ('02-case-03', 1),
                                ('03-case-03', 1), ('04-case-03', 1), ('05-case-03', 1)]
    assert [evidence[k]['matched_route'] for k in sorted(evidence)] == [True, True, None, None, True, True]
    assert evidence[('01-case-03', 1)]['referenced_rows'][0]['revision'] == 'rev-wrong'
    assert evidence[('02-case-03', 1)]['referenced_rows'][0]['actor'] == 'reviewer'
    assert [r['evidence_ref'] for r in evidence[('04-case-03', 1)]['referenced_rows']] == ['act-3']
    assert len(evidence[('05-case-03', 1)]['referenced_rows']) == 3
    # Malformed or absent declarations create no counts and report unknown status.
    assert all('route_coverage' not in r for c, r in reports['proposed']['cases'].items() if c != 'case-03')
    assert all('route_coverage' not in r for r in reports['twin']['cases'].values())
    assert reports['twin']['route_coverage_status'].startswith('Unknown: saved edition has no usable route declarations')
    compared = {}
    for name, run in (('proposed', proposed), ('twin', twin)):
        out = base / (name + '-comparison.json')
        call('compare', '--run', run, '--out', out)
        compared[name] = load(out)
    for name, saved_comparison in compared.items():
        rows = {r['case']: r for r in saved_comparison['cases']}
        assert 'case-07' not in rows and rows['case-08']['baseline'] is None
        coverage = rows['case-03']['route_coverage']
        assert coverage['baseline'] == old_report['cases']['case-03']['route_coverage']
        assert coverage['new'] == reports[name]['cases']['case-03'].get('route_coverage', [])
        assert coverage['capability_comparison'].startswith('Not established')
        # Retained sides keep the removed baseline case.
        sides = saved_comparison['route_coverage']
        assert sorted(sides['baseline']) == ['case-03', 'case-07']
        assert sides['new'] == ({'case-03': coverage['new']} if name == 'proposed' else {})
        assert saved_comparison['route_coverage_status']['new'] == reports[name]['route_coverage_status']
        findings = reports[name]['cases']['case-03']['observed_findings']
        assert [(f['slot'], f['terminal_complete']) for f in findings] == [('02-case-03', False)]
        assert rows['case-03']['observed_findings']['new'] == findings
    for case_id, mine in reports['proposed']['cases'].items():
        other = reports['twin']['cases'][case_id]
        assert all(mine[k] == other[k] for k in ('pass', 'miss', 'needs_human', 'unscored', 'omitted', 'independent'))
    rates = lambda c: [(r['case'], r['new'], r['baseline'], r['p'], r['holm_p'], r['finding']) for r in c['cases']]
    assert rates(compared['proposed']) == rates(compared['twin'])
    assert next(r for r in compared['proposed']['cases'] if r['case'] == 'case-00')['finding'] == 'improvement'
    # Attribution needs the raw observation's case id to equal the declared case:
    # a missing or wrong case id leaves an otherwise matching row unknown.
    attributed = saved('attribution', new_edition, {
        '01-case-03': dict(gap('act-3', actions=[row('act-3')]), omit=['case_id']),
        '02-case-03': dict(gap('act-3', actions=[row('act-3')]), case_id='case-04'),
        '03-case-03': gap('act-3', actions=[row('act-3')])}, results, adopted)
    [route] = json.loads(call('report', '--run', attributed))['cases']['case-03']['route_coverage']
    assert [(e['slot'], e['matched_route'], e['referenced_rows']) for e in route['evidence']][:2] == [
        ('01-case-03', None, []), ('02-case-03', None, [])]
    assert route['evidence'][2]['slot'] == '03-case-03' and route['evidence'][2]['matched_route'] is True
    assert route['identified_route_unscored'] == 1 and route['unknown_unscored_or_omitted'] == 2
    assert route['route_unscored_total'] is None
    # Legacy non-list gaps stay verbatim, with unknown status and no synthesized counts.
    twin_rows = {r['case']: r for r in compared['twin']['cases']}
    for n, legacy in enumerate((None, 7, 'case 03 route unsupported', new_decl)):
        run = saved('legacy-' + str(n), edition('edition-legacy-' + str(n), new_ids, legacy),
                    spec, results, adopted, '01-case-03', '06-case-03')
        report = json.loads(call('report', '--run', run))
        assert report['edition_gaps'] == legacy
        assert report['route_coverage_status'].startswith('Unknown: saved edition has no usable route declarations')
        assert all('route_coverage' not in r for r in report['cases'].values())
        for case_id, mine in report['cases'].items():
            other = reports['twin']['cases'][case_id]
            assert all(mine[k] == other[k] for k in ('pass', 'miss', 'needs_human', 'unscored', 'omitted',
                                                     'independent', 'observed_findings') if k in other)
        out = base / ('legacy-' + str(n) + '-comparison.json')
        call('compare', '--run', run, '--out', out)
        legacy_comparison = load(out)
        assert legacy_comparison['edition_gaps']['new'] == legacy
        assert legacy_comparison['route_coverage']['new'] == {}
        assert rates(legacy_comparison) == rates(compared['twin'])
        assert all(r['route_coverage']['new'] == [] for r in legacy_comparison['cases'] if 'route_coverage' in r)
        assert {r['case'] for r in legacy_comparison['cases'] if 'route_coverage' in r} == \
            {c for c, r in twin_rows.items() if 'route_coverage' in r} == {'case-03'}
    # Neither side typed: each keeps its own legacy gaps and status, and no route record exists.
    legacy_old = saved('legacy-old', edition('edition-legacy-old', old_ids, None), old_spec, {'case-00': 'mmmmmm'})
    legacy_new = saved('legacy-new', edition('edition-legacy-new', new_ids, 'case 03 route unsupported'),
                       spec, results, legacy_old, '01-case-03', '06-case-03')
    out = base / 'legacy-pair-comparison.json'
    call('compare', '--run', legacy_new, '--out', out)
    pair = load(out)
    assert pair['edition_gaps'] == {'new': 'case 03 route unsupported', 'baseline': None}
    assert all(status.startswith('Unknown: saved edition has no usable route declarations')
               for status in pair['route_coverage_status'].values())
    assert 'route_coverage' not in pair
    assert all('route_coverage' not in r for r in pair['cases'])
    assert rates(pair) == rates(compared['twin'])
    # Equal saved declarations and known totals keep only the conditional wording.
    same = saved('same', old_edition, old_spec, {'case-00': 'mmmmmm'}, adopted)
    call('compare', '--run', same, '--out', base / 'same-comparison.json')
    rows = {r['case']: r for r in load(base / 'same-comparison.json')['cases']}
    for case_id in ('case-03', 'case-07'):
        assert rows[case_id]['route_coverage']['capability_comparison'].startswith(
            'Counts remain conditional on gradable routes')


def run_until(argv, marker):
    process = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    deadline = time.time() + 60
    while not marker.exists():
        assert process.poll() is None and time.time() < deadline, 'held attempt never started'
        time.sleep(.1)
    return process


def statistics_and_interruptions(root, cases):
    base = root / 'stats'
    edition = base / 'edition'
    save(edition / 'edition.json', {'schema_version': 1, 'id': 'table-proof', 'repetitions': 6, 'cases': cases})
    for case in cases:
        save(edition / case['path'] / 'packet.json', {'prompt': 'Read the local change.'})
        save(edition / case['key'], {'condition': 'observed'})
    tree = base / 'runtime-tree'
    tree.mkdir()
    runner_file, helper = tree / 'runner.py', tree / 'helper.py'
    runner_file.write_text(TABLE_RUNNER)
    helper.write_text('SETTLE = "observed handoff"\n')
    (base / 'scorer.py').write_text(TABLE_SCORER)
    calls = base / 'calls'

    def run_args(version, out, extra=(), ed=edition, declared=True):
        scope = ['--runtime-source', str(tree), '--scoring-source', str(base / 'scorer.py')] if declared else []
        return [sys.executable, str(CLI), 'run', '--edition', str(ed), '--version', str(version),
                '--mode', 'real', '--runtime-revision', 'fixture-b', '--scoring-revision', 'fixture-b',
                '--runner', f'{sys.executable} {runner_file}', *scope,
                '--scorer', f'{sys.executable} {base / "scorer.py"}', '--out', str(out), *map(str, extra)]

    old_version, new_version = base / 'old.json', base / 'new.json'
    save(old_version, {'name': 'adopted', 'build': 'build-old', 'roles': {}, 'calls': str(calls), 'billing': True,
                       'results': {'case-0': 'mmmmmm', 'case-2': 'pppppm', 'case-1': 'pppppp'}})
    baseline = base / 'history' / 'adopted'
    subprocess.run(run_args(old_version, baseline), check=True, capture_output=True)
    # The new edition changes one key: that case must be excluded, still counted in Holm.
    changed = base / 'edition-changed'
    subprocess.run(['cp', '-r', str(edition), str(changed)], check=True)
    save(changed / 'case-1' / 'key.json', {'condition': 'revised'})
    save(new_version, {'name': 'proposed', 'intended_difference': 'clearer handoff', 'build': 'build-new',
                       'roles': {}, 'calls': str(calls), 'billing': True,
                       'results': {'case-0': 'pppppp', 'case-2': 'pppppp', 'case-1': 'mmmmmm'}})
    new = base / 'new-run'
    # Raw passes whose runtime evidence is incomplete must stay unscored, with the exact reason.
    quiet = 'quiet deadline reached; handoff still pending'
    unknown = 'stop state unknown after exhaustion'
    save(calls / 'incomplete.json', {'03-case-4': {'complete': False, 'reason': quiet},
                                     '04-case-4': {'outcome_status': 'unscored', 'stop': {'reason': unknown}},
                                     '05-case-4': {'stop': {'reason': 'runtime_gap'},
                                                   'missing_evidence': ['handoff observation']},
                                     '06-case-4': {'omit': ['complete']}})
    subprocess.run(run_args(new_version, new, ['--baseline', baseline], changed), check=True, capture_output=True)
    (calls / 'incomplete.json').unlink()
    report = json.loads(call('report', '--run', new))
    row = report['cases']['case-4']
    assert row['pass'] == 2 and row['unscored'] == 4 and report['coverage'] == 'incomplete', row
    excluded = {e['slot']: e for e in row['excluded_attempts']}
    assert set(excluded) == {'03-case-4', '04-case-4', '05-case-4', '06-case-4'}
    # Precise runtime reasons stay exact; missing evidence adds its specific causes.
    assert excluded['03-case-4']['reason'] == quiet and excluded['04-case-4']['reason'] == unknown
    gap = excluded['05-case-4']
    assert gap['reason'] == 'runtime_gap; missing evidence: ["handoff observation"]', gap['reason']
    assert gap['observation_status']['stop'] == {'reason': 'runtime_gap'}
    assert gap['observation_status']['missing_evidence'] == ['handoff observation']
    assert 'completion evidence is absent' in excluded['06-case-4']['reason']
    assert excluded['06-case-4']['observation_status']['complete'] is None
    assert all(e['outcome'] == 'unscored' for e in excluded.values())
    readable = {a['attempt']['slot']: a['grade']['reason'] for a in row['attempts'] if 'attempt' in a}
    assert all(readable[slot] == excluded[slot]['reason'] for slot in excluded)
    first = base / 'comparison-1.json'
    call('compare', '--run', new, '--out', first)
    result = load(first)
    rows = {row['case']: row for row in result['cases']}
    assert result['planned_checks'] == 8 and len(rows) == 8
    assert math.isclose(rows['case-0']['p'], 2 / 924) and math.isclose(rows['case-0']['holm_p'], 16 / 924)
    assert rows['case-0']['finding'] == 'improvement'
    assert all(not r['measurement_exclusions']['new'] and not r['measurement_exclusions']['baseline']
               for r in rows.values())
    assert load(new / 'plan.json')['measurement']['runtime']['verified'] is True
    assert rows['case-1']['finding'] == 'not comparable' and rows['case-1']['holm_p'] is None
    assert any('changed' in reason for reason in rows['case-1']['excluded_reasons'])
    assert rows['case-2']['p'] == 1. and rows['case-2']['finding'] == 'uncertain'
    assert rows['case-4']['finding'] == 'not comparable' and rows['case-4']['p'] is None
    assert any('six comparable' in r for r in rows['case-4']['excluded_reasons'])
    kept = {e['slot']: e['reason'] for e in rows['case-4']['excluded_attempts']['new']}
    assert kept == {slot: e['reason'] for slot, e in excluded.items()}
    assert rows['case-4']['new']['pass'] == 2 and rows['case-4']['new']['unscored'] == 4
    assert all(rows[c]['finding'] == 'no observed difference' for c in rows
               if c not in ('case-0', 'case-1', 'case-2', 'case-4'))
    assert result['intended_difference'] == 'clearer handoff'
    assert {c['path'] for c in result['configuration_changes']} >= {'/build', '/results/case-0'}
    # Reopening the saved comparison, here and from a copied history, calls no runner.
    before = sorted(p.name for p in calls.iterdir())
    runner_file.write_text('raise SystemExit("runner must not be called when comparing")\n')
    again, copied = base / 'comparison-2.json', base / 'copied'
    call('compare', '--run', new, '--out', again)
    subprocess.run(['cp', '-r', str(new), str(copied)], check=True)
    call('compare', '--run', copied, '--out', base / 'comparison-3.json')
    assert first.read_bytes() == again.read_bytes() == (base / 'comparison-3.json').read_bytes()
    assert sorted(p.name for p in calls.iterdir()) == before
    runner_file.write_text(TABLE_RUNNER)
    # Undeclared source scope still runs, but nothing measured that way is comparable.
    undeclared_old, undeclared_new = base / 'undeclared-history' / 'old', base / 'undeclared-new'
    subprocess.run(run_args(old_version, undeclared_old, declared=False), check=True, capture_output=True)
    subprocess.run(run_args(new_version, undeclared_new, ['--baseline', undeclared_old], declared=False),
                   check=True, capture_output=True)
    assert load(undeclared_new / 'plan.json')['measurement']['runtime']['verified'] is False
    call('compare', '--run', undeclared_new, '--out', base / 'undeclared.json')
    for r in load(base / 'undeclared.json')['cases']:
        assert r['finding'] == 'not comparable' and r['measurement_exclusions']['new']
        assert any('unverified' in reason for reason in r['excluded_reasons'])
    refused = base / 'undeclared-auto'
    subprocess.run(run_args(new_version, refused, ['--history', base / 'undeclared-history',
                   '--adopted-version', load(undeclared_old / 'plan.json')['version_fingerprint']], declared=False),
                   check=True, capture_output=True)
    assert load(refused / 'plan.json')['baseline'] is None
    assert [h['eligible_model_run'] for h in load(refused / 'plan.json')['historical_runs']] == [False]
    # Editing a helper inside the declared runtime tree changes the measured identity.
    helper.write_text('SETTLE = "any handoff"\n')
    edited = base / 'helper-edited'
    subprocess.run(run_args(new_version, edited, ['--baseline', baseline]), check=True, capture_output=True)
    helper.write_text('SETTLE = "observed handoff"\n')
    assert (load(edited / 'plan.json')['measurement']['runtime']['sha256'] !=
            load(baseline / 'plan.json')['measurement']['runtime']['sha256'])
    call('compare', '--run', edited, '--out', base / 'helper.json')
    assert all(r['finding'] == 'not comparable' and any('content differs' in reason for reason in r['excluded_reasons'])
               for r in load(base / 'helper.json')['cases'])
    # A retry after the runner changed records the new identity and leaves the case out.
    changed_retry = base / 'changed-retry'
    shutil.copytree(baseline, changed_retry)
    runner_file.write_text(TABLE_RUNNER + '# revised\n')
    call('retry', '--run', changed_retry, '--slot', '01-case-0', '--reason', 'runner replaced')
    runner_file.write_text(TABLE_RUNNER)
    second = load(changed_retry / 'attempts/01-case-0/2/attempt.json')['measurement']['runtime']['sha256']
    assert second != load(changed_retry / 'plan.json')['measurement']['runtime']['sha256']
    assert second != load(changed_retry / 'attempts/01-case-0/1/attempt.json')['measurement']['runtime']['sha256']
    row = json.loads(call('report', '--run', changed_retry))['cases']['case-0']
    assert row['independent'] is False
    assert [(e['slot'], e['attempt']) for e in row['measurement_exclusions']] == [('01-case-0', 2)]
    # An operator interruption mid-attempt stays visible; later slots are omitted, never passes.
    held = base / 'held.json'
    save(held, {'name': 'held', 'build': 'build-new', 'roles': {}, 'calls': str(calls), 'billing': True,
                'results': {}, 'hold': '02-case-3'})
    for label, sig in (('interrupted', signal.SIGINT), ('killed', signal.SIGKILL)):
        marker = calls / 'holding'
        if marker.exists():
            marker.unlink()
        out = base / label
        process = run_until(run_args(held, out), marker)
        os.killpg(process.pid, sig)
        process.communicate(timeout=60)
        assert process.returncode == (130 if label == 'interrupted' else -signal.SIGKILL), process.returncode
        attempt = load(out / 'attempts/02-case-3/1/attempt.json')
        assert attempt['state'] == ('interrupted' if label == 'interrupted' else 'started'), attempt
        assert load(out / 'state.json')['state'] == ('interrupted' if label == 'interrupted' else 'running')
        report = json.loads(call('report', '--run', out))
        row = report['cases']['case-3']
        assert row['pass'] == 1 and row['omitted'] == 4 and row['unscored'] == 1, row
        assert sum(r['omitted'] for r in report['cases'].values()) == 48 - 12
        assert report['coverage'] == 'incomplete' and report['forecast_next_48']['complete'] is False
        held_usage = next(u for u in report['usage'] if u['slot'] == '02-case-3')
        if label == 'killed':
            assert held_usage['elapsed_seconds'] is None and held_usage['elapsed_missing_reason']
        else:
            assert held_usage['elapsed_seconds'] is not None
    # Cost forecasts scale per planned slot, counting a retry's cost with its slot.
    retried = base / 'retried'
    shutil.copytree(baseline, retried)
    call('retry', '--run', retried, '--slot', '01-case-0', '--reason', 'equipment restored')
    retried_report = json.loads(call('report', '--run', retried))
    forecast = retried_report['forecast_next_48']
    assert not retried_report['cases']['case-0'].get('measurement_exclusions')
    assert forecast['complete'] is True
    assert math.isclose(forecast['known_totals_scaled']['reported_usd'], 49 * .02)
    assert forecast['known_totals_scaled']['turns'] == 49
    # Canonical terminal validation gates comparable outcomes; definite prefix misses stay readable.
    terminal_version = base / 'terminal.json'
    save(terminal_version, {'name': 'terminal', 'build': 'build-new', 'roles': {}, 'calls': str(calls),
                            'billing': True, 'results': {'case-3': 'pmppmp'}})
    save(calls / 'incomplete.json', {
        '01-case-3': {'terminal': 'invalid'},
        '02-case-3': {'terminal': 'invalid'},
        '03-case-3': {'terminal': 'absent'},
        '04-case-3': {'terminal': 'malformed'},
        '05-case-3': {'exit': 2, 'complete': False, 'missing_evidence': []},
        '06-case-3': {'exit': 2, 'raw': '{"result": "m", truncated'}})
    terminal_run = base / 'terminal-run'
    subprocess.run(run_args(terminal_version, terminal_run, ['--baseline', baseline]), check=True, capture_output=True)
    (calls / 'incomplete.json').unlink()
    row = json.loads(call('report', '--run', terminal_run))['cases']['case-3']
    assert (row['pass'], row['miss'], row['unscored']) == (0, 0, 6), row
    reasons = {e['slot']: e['reason'] for e in row['excluded_attempts']}
    assert reasons['01-case-3'] == 'terminal evidence unverified: quiescence readback pending'
    assert reasons['02-case-3'] == 'terminal evidence unverified: quiescence readback pending'
    assert all('missing or malformed' in reasons[s] for s in ('03-case-3', '04-case-3'))
    findings = {f['slot']: f for f in row['observed_findings']}
    assert set(findings) == {'02-case-3', '05-case-3'}, findings
    assert all(f['terminal_complete'] is False and f['evidence_refs'] == ['action-1'] for f in findings.values())
    assert findings['02-case-3']['terminal_validation']['valid'] is False
    assert load(terminal_run / 'attempts/05-case-3/1/attempt.json')['state'] == 'failed'
    assert load(terminal_run / 'attempts/05-case-3/1/automatic-grade.json')['outcome'] == 'miss'
    assert load(terminal_run / 'attempts/06-case-3/1/automatic-grade.json')['outcome'] == 'unscored'
    call('compare', '--run', terminal_run, '--out', base / 'terminal-comparison.json')
    case3 = next(r for r in load(base / 'terminal-comparison.json')['cases'] if r['case'] == 'case-3')
    assert case3['finding'] == 'not comparable' and case3['p'] is None and case3['holm_p'] is None
    assert {f['slot'] for f in case3['observed_findings']['new']} == {'02-case-3', '05-case-3'}
    # A human judgment cannot supply terminal evidence; an explicit regrade can, keeping originals.
    forged_version = base / 'forged.json'
    save(forged_version, {'name': 'forged', 'build': 'build-new', 'roles': {}, 'calls': str(calls),
                          'billing': True, 'results': {'case-6': 'hhhhhh'}})
    save(calls / 'incomplete.json', {'01-case-6': {'terminal': 'invalid'}})
    forged = base / 'forged'
    subprocess.run(run_args(forged_version, forged), check=True, capture_output=True)
    (calls / 'incomplete.json').unlink()
    blinded = json.loads(call('blind', '--run', forged, '--out', base / 'forged-packets'))
    tokens = {path: token for token, path in load(Path(blinded['mapping'])).items()}
    save(base / 'forged-grades.json', [
        {'id': tokens['attempts/01-case-6/1'], 'outcome': 'pass', 'reason': 'looks done', 'evidence_refs': ['action-1'],
         'terminal_validation': {'valid': True, 'reason': 'grader says done', 'evidence_refs': ['action-1']}},
        {'id': tokens['attempts/02-case-6/1'], 'outcome': 'pass', 'reason': 'finding shown', 'evidence_refs': ['action-1']}])
    call('grade', '--run', forged, '--mapping', blinded['mapping'], '--grades', base / 'forged-grades.json',
         '--grader', 'reader')
    row = json.loads(call('report', '--run', forged))['cases']['case-6']
    assert (row['pass'], row['unscored'], row['needs_human']) == (1, 1, 4), row
    forged_attempt = next(a for a in row['attempts'] if a.get('attempt', {}).get('slot') == '01-case-6')
    assert forged_attempt['terminal_validation']['valid'] is False
    original_terminal = (forged / 'attempts/01-case-6/1/automatic-grade.json').read_bytes()
    canonical = base / 'canonical-scorer.py'
    canonical.write_text(TABLE_SCORER.replace("o.get('terminal','valid')", "'valid'")
                         .replace("[o['result']]", "['p']"))
    renewed = base / 'renewed'
    call('regrade', '--run', forged, '--edition', edition, '--scorer', f'{sys.executable} {canonical}',
         '--scoring-revision', 'canonical-terminal', '--scoring-source', canonical, '--out', renewed)
    row = json.loads(call('report', '--run', renewed))['cases']['case-6']
    assert (row['pass'], row['unscored']) == (6, 0), row
    assert (renewed / 'attempts/01-case-6/1/automatic-grade.json').read_bytes() == original_terminal
    assert len(list(renewed.glob('attempts/0[12]-case-6/1/human-grade-*.json'))) == 2
    # Human judgments append; the original and earlier judgments stay; unknown ids write nothing.
    review = base / 'review.json'
    save(review, {'name': 'reviewed-label', 'build': 'build-hidden', 'roles': {}, 'calls': str(calls),
                  'billing': True, 'results': {'case-5': 'hhhhhh'}})
    reviewed = base / 'reviewed'
    subprocess.run(run_args(review, reviewed), check=True, capture_output=True)
    packets = base / 'review-packets'
    blinded = json.loads(call('blind', '--run', reviewed, '--out', packets))
    files = sorted(packets.glob('*.json'))
    assert len(files) == 6 == blinded['packets']
    for path in files:
        text = path.read_text()
        assert not any(word in text for word in ('reviewed-label', 'build-hidden', 'table-fixture', 'actual_settings', 'attempts/'))
    assert not list(packets.glob('blind-map*'))
    token = load(files[0])['id']
    mapping = Path(blinded['mapping'])
    assert mapping.parent == reviewed.resolve()
    target = reviewed / load(mapping)[token]
    original = (target / 'automatic-grade.json').read_bytes()
    for outcome in ('miss', 'pass'):
        save(base / 'grade.json', [{'id': token, 'outcome': outcome, 'reason': 'judged ' + outcome,
                                    'evidence_refs': ['action-1']}])
        call('grade', '--run', reviewed, '--mapping', mapping, '--grades', base / 'grade.json', '--grader', 'reader')
    grades = sorted(target.glob('human-grade-*.json'))
    assert [load(g)['outcome'] for g in grades] == ['miss', 'pass']
    assert [load(j)['outcome'] for j in sorted(target.glob('human-judgment-*.json'))] == ['miss', 'pass']
    assert (target / 'automatic-grade.json').read_bytes() == original
    row = json.loads(call('report', '--run', reviewed))['cases']['case-5']
    assert row['pass'] == 1 and row['needs_human'] == 5
    graded = next(a for a in row['attempts'] if len(a['grade_history']) > 1)
    assert [g['outcome'] for g in graded['grade_history'] if 'grader' in g] == ['miss', 'pass']
    save(base / 'bad.json', [{'id': 'unknown', 'outcome': 'pass', 'reason': 'x', 'evidence_refs': ['action-1']}])
    refused = subprocess.run([sys.executable, str(CLI), 'grade', '--run', str(reviewed), '--mapping', str(mapping),
                              '--grades', str(base / 'bad.json'), '--grader', 'reader'], capture_output=True)
    assert refused.returncode != 0 and len(list(reviewed.rglob('human-grade-*.json'))) == 2
    assert len(list(reviewed.rglob('human-judgment-*.json'))) == 2
    # The scorer owns judgment validity: one citing no evidence is kept raw, never applied.
    save(base / 'uncited.json', [{'id': token, 'outcome': 'miss', 'reason': 'no citation', 'evidence_refs': []}])
    refused = subprocess.run([sys.executable, str(CLI), 'grade', '--run', str(reviewed), '--mapping', str(mapping),
                              '--grades', str(base / 'uncited.json'), '--grader', 'reader'], capture_output=True)
    assert refused.returncode != 0 and len(list(target.glob('human-grade-*.json'))) == 2
    assert len(list(target.glob('human-judgment-*.json'))) == 3
    assert json.loads(call('report', '--run', reviewed))['cases']['case-5']['pass'] == 1

    # An adopted run whose raw passes hide incomplete evidence is never the selected baseline.
    hist = base / 'adopted-history'
    adopted = base / 'adopted.json'
    save(adopted, {'name': 'adopted', 'build': 'build-adopted', 'roles': {}, 'calls': str(calls),
                   'billing': True, 'results': {}})
    save(calls / 'incomplete.json', {'06-case-7': {'complete': False, 'reason': quiet}})
    subprocess.run(run_args(adopted, hist / 'earlier'), check=True, capture_output=True)
    (calls / 'incomplete.json').unlink()
    subprocess.run(run_args(adopted, hist / 'later'), check=True, capture_output=True)
    assert json.loads(call('report', '--run', hist / 'earlier'))['coverage'] == 'incomplete'
    chosen = base / 'chosen'
    fingerprint = load(hist / 'later' / 'plan.json')['version_fingerprint']
    subprocess.run(run_args(new_version, chosen, ['--history', hist, '--adopted-version', fingerprint]),
                   check=True, capture_output=True)
    assert load(chosen / 'plan.json')['baseline']['run_id'] == load(hist / 'later' / 'plan.json')['run_id']
    assert any(h['coverage'] == 'incomplete' for h in load(chosen / 'plan.json')['historical_runs'])

    # A version reporting turns but no billing leaves the cost gap explicit.
    unbilled = base / 'unbilled.json'
    save(unbilled, {'name': 'unbilled', 'build': 'build-new', 'roles': {}, 'calls': str(calls), 'results': {}})
    subprocess.run(run_args(unbilled, base / 'unbilled-run'), check=True, capture_output=True)
    report = json.loads(call('report', '--run', base / 'unbilled-run'))
    assert report['coverage'] == 'complete' and 'reported_usd' not in report['known_usage_totals']
    assert report['forecast_next_48']['complete'] is False, 'missing billing must not read as a complete cost forecast'
    assert len(report['missing_usage']) == 48 and all('reported_usd' in m['reason'] for m in report['missing_usage'])
    billed = json.loads(call('report', '--run', baseline))
    assert billed['forecast_next_48']['complete'] is True and not billed['missing_usage']
    assert math.isclose(billed['known_usage_totals']['reported_usd'], .96)


if __name__ == '__main__':
    main()
