#!/usr/bin/env python3
"""Scripted proof of results orchestration, not an agent performance measurement."""
import importlib.util
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile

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
ob={'mode':'scripted','complete':True,'independent':False,'actual_settings':{'model':'scripted-proof','effort':'low'},
    'human_evidence':{'actions':[{'sequence':1,'actor':'reviewer','action':'finding',
                                  'evidence_ref':'action-1'}]},
    'usage':{'turns':2,'reported_usd':0.01},'result':v['result']}
(out/'observation.json').write_text(json.dumps(ob))
''')
        scorer = root / 'scorer.py'
        scorer.write_text('''import argparse,json,pathlib
p=argparse.ArgumentParser()
for n in ('case','key','observation'): p.add_argument('--'+n)
a=p.parse_args();o=json.loads(pathlib.Path(a.observation).read_text())
print(json.dumps({'outcome':o['result'],'reason':'scripted scoring evidence',
                  'evidence_refs':['action-1'],'prevented_mistakes':[]}))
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
        assert plan['baseline']['run_id'] == first['run_id']
        comparison = root / 'comparison.json'
        call('compare', '--run', renamed, '--out', comparison)
        assert all(c['finding'] == 'not comparable' for c in load(comparison)['cases'])
        assert load(comparison)['planned_checks'] == 8
        save(version, {'name': 'human', 'build': 'build-b', 'roles': {}, 'result': 'needs_human', 'fault': True})
        human = root / 'human'
        call('run', *common, '--out', human, '--baseline', baseline)
        assert load(human / 'attempts/01-case-7/1/attempt.json')['state'] == 'failed'
        assert load(human / 'attempts/01-case-7/1/automatic-grade.json')['outcome'] == 'unscored'
        packets = root / 'packets'
        call('blind', '--run', human, '--out', packets)
        assert len(list(packets.glob('*.json'))) == 42
        packet = load(next(packets.glob('*.json')))
        assert 'build-b' not in json.dumps(packet) and 'actual_settings' not in packet
        original = load(human / 'attempts/01-case-0/1/automatic-grade.json')
        grades = root / 'grades.json'
        save(grades, [{'id': packet['id'], 'outcome': 'pass', 'reason': 'finding identifies consequence',
                       'evidence_refs': ['action-1']}])
        call('grade', '--run', human, '--mapping', human / 'blind-map-packets.json',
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
        # Synthetic saved model metadata exercises comparison eligibility only.
        # This is NOT a model run or behavior evidence.
        import shutil
        synthetic = root / 'synthetic'
        shutil.copytree(renamed, synthetic)
        for folder, outcome in [(synthetic, 'pass'), (synthetic / 'baseline', 'miss')]:
            p = load(folder / 'plan.json'); p['mode'] = 'real'; save(folder / 'plan.json', p)
            for obs_path in (folder / 'attempts').glob('*/*/observation.json'):
                ob = load(obs_path); ob.update(mode='real', independent=True); save(obs_path, ob)
                save(obs_path.parent / 'automatic-grade.json', {'outcome': outcome, 'reason': 'synthetic comparison metadata'})
        call('compare', '--run', synthetic, '--out', comparison)
        assert all(c['finding'] == 'improvement' for c in load(comparison)['cases'])
        # Regrade both sides together, retaining original grades and observations.
        regraded = root / 'regraded'
        call('regrade', '--run', synthetic, '--edition', edition, '--scorer', f'{sys.executable} {scorer}',
             '--scoring-revision', 'new-criteria', '--out', regraded)
        assert load(regraded / 'baseline/attempts/01-case-0/1/automatic-grade.json')['outcome'] == 'miss'
        assert len(list(regraded.glob('attempts/*/*/regrade-*.json'))) == 48
        call('compare', '--run', regraded, '--out', comparison)
        assert all(c['finding'] == 'no observed difference' for c in load(comparison)['cases'])
        # Exact statistical calibration independent of orchestration fixtures.
        spec = importlib.util.spec_from_file_location('results', CLI)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        assert math.isclose(module.fisher(0, 6, 6, 0), 2 / 924)
        assert module.holm([2 / 924] + [1.] * 7)[0] < .05
        assert module.fisher(5, 1, 6, 0) == 1.
        assert module.holm([.01, .02, .5]) == [.03, .04, .5]
        print('PASS: saved 48 interleaved slots, baseline choice, normalized versions, failures, blinded grades, retained retries, omissions, costs, scripted exclusion, Fisher/Holm')


if __name__ == '__main__':
    main()
