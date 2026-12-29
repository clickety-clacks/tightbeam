#!/usr/bin/env python3
"""Artifact bytes proof against an actual disposable packaged gateway; no model calls."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

CLI = Path(__file__).resolve().parent / 'eval.py'

# Gateway startup preflight requires a registered harness CLI on PATH. This stand-in
# answers only the two version-probe argv shapes the packaged gateway uses (direct,
# and through its trust-bypass projection); any other invocation is recorded and
# fails, so the journey can prove no harness was launched.
CODEX_STUB = '''#!/bin/sh
printf '%s\\n' "$*" >> {log}
[ "$#" -eq 1 ] && [ "$1" = --version ] && { echo "codex-cli 0.1.0"; exit 0; }
[ "$#" -eq 2 ] && [ "$1" = --dangerously-bypass-hook-trust ] && [ "$2" = --version ] && { echo "codex-cli 0.1.0"; exit 0; }
echo "unexpected harness invocation: $*" >&2
exit 97
'''


VERSION_PROBES = {'--version', '--dangerously-bypass-hook-trust --version'}

# Local packaged eval, with the gateway stopped: provisions the Main session's native
# holder workdir and writes only its path. It launches no turn and prints nothing.
HOLDER_EVAL = '''
false = Node.alive?()
{:ok, _} = Application.ensure_all_started(:tightbeam)
session = Tightbeam.Org.get(System.fetch_env!("TB_ARTIFACT_HOLDER")) || raise "holder session not found"
if session.owner_user_id != System.fetch_env!("TB_ARTIFACT_OWNER"), do: raise "holder session owner mismatch"
config = %{base_dir: System.fetch_env!("TIGHTBEAM_BASE_DIR"), db: Tightbeam.DB,
           port: String.to_integer(System.fetch_env!("TIGHTBEAM_PORT"))}
path = Tightbeam.Placement.holder_workdir(config, session)
File.write!(System.fetch_env!("TB_ARTIFACT_HOLDER_OUT"), path, [:exclusive])
:ok = Application.stop(:tightbeam)
'''


def tail(text, limit=4000):
    return text[-limit:] if isinstance(text, str) else text.decode(errors='replace')[-limit:]


def saved_run(root):
    """A complete saved run with its baseline, from the journey's stand-in table fixtures."""
    spec = importlib.util.spec_from_file_location('journey', Path(__file__).resolve().parent / 'journey.py')
    journey = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(journey)
    edition = root / 'edition'
    cases = [{'id': f'case-{n}', 'path': f'case-{n}', 'packet': f'case-{n}/packet.json',
              'key': f'case-{n}/key.json'} for n in range(8)]
    journey.save(edition / 'edition.json', {'schema_version': 1, 'id': 'artifact-proof', 'repetitions': 6, 'cases': cases})
    for case in cases:
        journey.save(edition / case['packet'], {'prompt': 'Read the local change.'})
        journey.save(edition / case['key'], {'condition': 'observed'})
    changed = root / 'edition-changed'
    shutil.copytree(edition, changed)
    journey.save(changed / 'case-1/key.json', {'condition': 'revised'})
    (root / 'table-runner.py').write_text(journey.TABLE_RUNNER)
    (root / 'table-scorer.py').write_text(journey.TABLE_SCORER)
    def run(version, out, ed, *extra):
        journey.save(root / (out + '.json'), dict(version, calls=str(root / 'calls'), billing=True, roles={}))
        subprocess.run([sys.executable, str(CLI), 'run', '--edition', str(ed), '--version', str(root / (out + '.json')),
                        '--mode', 'real', '--runtime-revision', 'fixture', '--scoring-revision', 'fixture',
                        '--runner', f'{sys.executable} {root / "table-runner.py"}',
                        '--runtime-source', str(root / 'table-runner.py'),
                        '--scoring-source', str(root / 'table-scorer.py'),
                        '--scorer', f'{sys.executable} {root / "table-scorer.py"}', '--out', str(root / out), *extra],
                       check=True, capture_output=True)
        return root / out
    old = run({'name': 'adopted', 'build': 'old', 'results': {'case-0': 'mmmmmm'}}, 'adopted', edition)
    return run({'name': 'proposed', 'build': 'new', 'results': {}}, 'proposed', changed, '--baseline', str(old))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--package', required=True, help='extracted package directory')
    args = parser.parse_args()
    package = Path(args.package).resolve()
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        env = {k: v for k, v in os.environ.items() if not k.startswith(('TIGHTBEAM_', 'RELEASE_'))}
        for name in ('home', 'base', 'tmp', 'bin'):
            (root / name).mkdir()
        codex_log = root / 'codex-invocations.log'
        codex_log.touch()
        (root / 'bin/codex').write_text(CODEX_STUB.replace('{log}', __import__('shlex').quote(str(codex_log))))
        (root / 'bin/codex').chmod(0o755)
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0)); port = sock.getsockname()[1]
        env.update(HOME=str(root / 'home'), TMPDIR=str(root / 'tmp'),
                   TIGHTBEAM_BASE_DIR=str(root / 'base'), TIGHTBEAM_PORT=str(port), TIGHTBEAM_LOOPBACK_ONLY='true',
                   TIGHTBEAM_UPDATE_FEED_URL='http://127.0.0.1:9/', ERL_FLAGS='+S 2:2 +SDcpu 1 +SDio 1',
                   PATH=str(root / 'bin') + os.pathsep + os.environ.get('PATH', ''))
        executable = str(package / 'bin/tightbeam')
        origin = f'http://127.0.0.1:{port}'
        gateway_command = str(package / 'bin/tightbeam-gateway')
        with (root / 'gateway.log').open('wb') as log:
            current = {}

            def start_gateway():
                gateway = current['gateway'] = subprocess.Popen([gateway_command], env=env, cwd=root,
                                                                stdout=log, stderr=log)
                deadline = time.monotonic() + 120
                while True:
                    try:
                        with urllib.request.urlopen(origin + '/version', timeout=2) as response:
                            assert json.load(response)['protocolVersion'] == 1
                        return
                    except (OSError, urllib.error.URLError):
                        if gateway.poll() is not None or time.monotonic() > deadline:
                            raise RuntimeError(f'disposable gateway did not boot (exit {gateway.poll()})')
                        time.sleep(.2)

            def stop_gateway():
                gateway = current.pop('gateway', None)
                if gateway is None:
                    return
                gateway.terminate()
                try:
                    gateway.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    gateway.kill(); gateway.wait()

            try:
                start_gateway()
                # Ordinary first-device setup; temporary org credentials remain in memory.
                request = urllib.request.Request(origin + '/api/setup/device',
                    data=json.dumps({'deviceId': 'artifact-proof-device', 'claimedName': 'Artifact proof',
                                     'deviceInfo': {'platform': 'test', 'model': 'disposable'}}).encode(),
                    headers={'Content-Type': 'application/json'})
                with urllib.request.urlopen(request, timeout=20) as response:
                    device = json.load(response)
                user = device['userId']
                # Setup's own route ensures the device user's Main session and seeds its
                # first-run records; it evaluates no turn.
                request = urllib.request.Request(origin + '/api/setup/main-session', data=b'{}',
                    headers={'Content-Type': 'application/json', 'Authorization': 'Bearer ' + device['token']})
                with urllib.request.urlopen(request, timeout=20) as response:
                    ensured = json.load(response)
                session = ensured.get('sessionKey') if isinstance(ensured, dict) else None
                if not isinstance(session, str) or not session:
                    raise RuntimeError('main-session reply has no sessionKey; keys: ' +
                                       str(sorted(ensured) if isinstance(ensured, dict) else type(ensured).__name__))
                def checked(argv, cwd=root):
                    done = subprocess.run(argv, env=env, cwd=cwd, capture_output=True)
                    if done.returncode:
                        raise RuntimeError(f'command failed (exit {done.returncode}): {argv[:3]}\n'
                                           f'stderr tail:\n{tail(done.stderr)}\nstdout tail:\n{tail(done.stdout)}')
                    return done.stdout
                def tb(*argv):
                    return json.loads(checked([executable, *argv, '--as-user', user]))
                def record_id(result, kind):
                    value = result.get('id') if isinstance(result.get('id'), str) else (result.get(kind) or {}).get('id')
                    if not isinstance(value, str) or not value:
                        raise RuntimeError(f'{kind} result has no id; keys: {sorted(result)}')
                    return value
                # The gateway's own CLI listing must contain the returned key; owner fields,
                # when the record carries them, must name the device user.
                listing = tb('list')
                sessions = listing.get('sessions', []) if isinstance(listing, dict) else []
                entry = next((s for s in sessions if isinstance(s, dict) and s.get('sessionKey') == session), None)
                owner_fields = {} if entry is None else {k: entry[k] for k in ('ownerUserId', 'origin') if k in entry}
                if entry is None or any(v not in (user, 'user:' + user) for v in owner_fields.values()):
                    raise RuntimeError(f'Main session {session} not listed for its user; list keys: '
                                       f'{sorted(listing) if isinstance(listing, dict) else None}, sessions: {len(sessions)}, '
                                       f'record keys: {sorted(entry) if entry else None}, owner fields: {owner_fields}')
                work = record_id(tb('work-item-create', '--title', 'Evaluation history'), 'workItem')
                assignment = record_id(tb('assign', '--session', session, '--subject', 'Run evidence',
                                          '--work-item', work, '--effect-kind', 'evidence'), 'assignment')
                run = saved_run(root)
                # The producer assignment must be held by the recording session, so publish as
                # the Main session itself from its natively provisioned holder workdir.
                stop_gateway()
                holder_out = root / 'holder-path'
                done = subprocess.run([gateway_command, 'eval', HOLDER_EVAL], cwd=root, stdout=log, stderr=log,
                                      env=dict(env, TB_ARTIFACT_HOLDER=session, TB_ARTIFACT_OWNER=user,
                                               TB_ARTIFACT_HOLDER_OUT=str(holder_out)),
                                      timeout=120)
                if done.returncode or not holder_out.exists():
                    raise RuntimeError(f'holder workdir eval failed (exit {done.returncode})')
                holder = Path(holder_out.read_text())
                holder_out.unlink()
                if not holder.is_dir() or root.resolve() not in holder.resolve().parents:
                    raise RuntimeError('holder workdir is not a directory under the scratch root')
                start_gateway()
                # Normal CLI readback: the holder directory's identity is the Main session, which
                # holds the producer assignment on the device user's work item.
                identity = json.loads(checked([executable, 'identity', 'current'], cwd=holder))
                if not isinstance(identity, dict) or identity.get('sessionKey') != session:
                    raise RuntimeError('holder identity is not the Main session; keys: ' +
                                       str(sorted(identity) if isinstance(identity, dict) else type(identity).__name__))
                item = tb('work-item-get', work)
                held = [a for a in item.get('assignments', []) if isinstance(a, dict) and a.get('id') == assignment]
                owner = (item.get('workItem') or {}).get('ownerUserId')
                if (len(held) != 1 or held[0].get('holderKey') != session or held[0].get('workItemId') != work
                        or owner != user):
                    raise RuntimeError(f'producer assignment readback mismatch; work item keys: {sorted(item)}, '
                                       f'assignment keys: {sorted(held[0]) if held else None}')
                # The wrapper adds no identity flag; the CLI finds the holder's session credential
                # from its working directory. No token or credential is read or saved here.
                wrapper = root / 'cli-wrapper'
                wrapper.write_text('#!/bin/sh\nexec ' + __import__('shlex').quote(executable) + ' "$@"\n')
                wrapper.chmod(0o700)
                def results(*argv):
                    return checked([sys.executable, str(CLI), *map(str, argv)], cwd=holder)
                publication = json.loads(results('publish', '--run', run, '--work-item', work,
                                         '--assignment', assignment, '--cli', wrapper))
                restored = root / 'restored'
                results('restore', '--artifact', publication['index_artifact'], '--out', restored, '--cli', wrapper)
                # The root transport ledger is deliberately unpublished; all nested history is kept.
                ledger = json.loads((run / 'publication-progress.json').read_text())
                originals = {p.relative_to(run).as_posix(): p.read_bytes() for p in run.rglob('*')
                             if p.is_file() and p != run / 'publication-progress.json'}
                copies = {p.relative_to(restored).as_posix(): p.read_bytes() for p in restored.rglob('*') if p.is_file()}
                assert originals == copies and publication['files_verified'] == len(originals) - 1
                assert any(name.startswith('baseline/attempts/') for name in copies)
                assert all(entry['verified'] for entry in ledger['files'].values())
                assert len(ledger['files']) == publication['files_verified']
                assert ledger['index_artifact'] == publication['index_artifact']
                # Comparison from restored bytes matches the original, with no runner call.
                calls = sorted(p.name for p in (root / 'calls').iterdir())
                (root / 'table-runner.py').write_text('raise SystemExit("no runner during comparison")\n')
                results('compare', '--run', run, '--out', root / 'original-comparison.json')
                results('compare', '--run', restored, '--out', root / 'restored-comparison.json')
                comparison = (root / 'original-comparison.json').read_bytes()
                assert comparison == (root / 'restored-comparison.json').read_bytes()
                assert sorted(p.name for p in (root / 'calls').iterdir()) == calls
                rows = {r['case']: r for r in json.loads(comparison)['cases']}
                assert rows['case-0']['finding'] == 'improvement' and rows['case-1']['finding'] == 'not comparable'
                summary = {'result': 'pass', 'verified_files': publication['files_verified'],
                           'package_cli_sha256': hashlib.sha256(Path(executable).read_bytes()).hexdigest(),
                           'assertions': ['actual disposable gateway', 'version-only harness stub',
                                          'published by the Main session holding the producer assignment', 'recorded artifacts',
                                          'retrieved bytes match originals', 'restored index matches'],
                           'coverage_limit': 'artifact publication and restore only; no runtime or model coverage'}
            except BaseException:
                # Keep bounded diagnostics in the run log before the scratch directory is removed.
                log.flush()
                print('gateway log tail:\n' + tail((root / 'gateway.log').read_text(errors='replace')),
                      file=sys.stderr)
                print('harness stub invocations:\n' + codex_log.read_text(), file=sys.stderr)
                raise
            finally:
                stop_gateway()
        # Audited after shutdown: the packaged preflight probed the stand-in, and nothing
        # invoked it any other way during the run or while stopping.
        invocations = codex_log.read_text().splitlines()
        if not invocations or not set(invocations) <= VERSION_PROBES:
            print('gateway log tail:\n' + tail((root / 'gateway.log').read_text(errors='replace')), file=sys.stderr)
            raise AssertionError(f'harness stub invocations were not version-only: {invocations}')
        summary['harness_stub_version_probes'] = len(invocations)
        print(json.dumps(summary))


if __name__ == '__main__':
    main()
