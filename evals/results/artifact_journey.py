#!/usr/bin/env python3
"""Artifact bytes proof against an actual disposable packaged gateway; no model calls."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

CLI = Path(__file__).resolve().parent / 'eval.py'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--package', required=True, help='extracted package directory')
    args = parser.parse_args()
    package = Path(args.package).resolve()
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        env = {k: v for k, v in os.environ.items() if not k.startswith(('TIGHTBEAM_', 'RELEASE_'))}
        for name in ('home', 'base', 'tmp'):
            (root / name).mkdir()
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0)); port = sock.getsockname()[1]
        env.update(HOME=str(root / 'home'), TMPDIR=str(root / 'tmp'),
                   TIGHTBEAM_BASE_DIR=str(root / 'base'), TIGHTBEAM_PORT=str(port), TIGHTBEAM_LOOPBACK_ONLY='true',
                   TIGHTBEAM_UPDATE_FEED_URL='http://127.0.0.1:9/', ERL_FLAGS='+S 2:2 +SDcpu 1 +SDio 1')
        executable = str(package / 'bin/tightbeam')
        origin = f'http://127.0.0.1:{port}'
        with (root / 'gateway.log').open('wb') as log:
            gateway = subprocess.Popen([str(package / 'bin/tightbeam-gateway')], env=env,
                                       cwd=root, stdout=log, stderr=log)
            try:
                deadline = time.monotonic() + 120
                while True:
                    try:
                        with urllib.request.urlopen(origin + '/version', timeout=2) as response:
                            assert json.load(response)['protocolVersion'] == 1
                        break
                    except (OSError, urllib.error.URLError):
                        if gateway.poll() is not None or time.monotonic() > deadline:
                            raise RuntimeError('disposable gateway did not boot')
                        time.sleep(.2)
                # Ordinary first-device setup; temporary org credentials remain in memory.
                request = urllib.request.Request(origin + '/api/setup/device',
                    data=json.dumps({'deviceId': 'artifact-proof-device', 'claimedName': 'Artifact proof',
                                     'deviceInfo': {'platform': 'test', 'model': 'disposable'}}).encode(),
                    headers={'Content-Type': 'application/json'})
                with urllib.request.urlopen(request, timeout=20) as response:
                    device = json.load(response)
                user = device['userId']
                # Ask the normal client API to materialize its Main session without a turn.
                request = urllib.request.Request(origin + '/api/streams', headers={'Authorization': 'Bearer ' + device['token']})
                with urllib.request.urlopen(request, timeout=20) as response:
                    response.read()
                def tb(*argv):
                    return json.loads(subprocess.check_output([executable, *argv, '--as-user', user],
                                      env=env, cwd=root, stderr=subprocess.PIPE))
                listing = tb('list')
                session = next(s['sessionKey'] for s in listing['sessions'] if s.get('ownerUserId') == user)
                work = tb('work-item-create', '--title', 'Evaluation history')['id']
                assignment = tb('assign', '--session', session, '--subject', 'Run evidence',
                                '--work-item', work, '--effect-kind', 'evidence')['id']
                run = root / 'run'; run.mkdir()
                (run / 'plan.json').write_text(json.dumps({'schema_version': 1, 'run_id': 'artifact-proof'}))
                (run / 'observation.json').write_text(json.dumps({'complete': False, 'reason': 'scripted artifact fixture'}))
                (run / 'report.txt').write_text('Disposable artifact transport proof. No behavior score.\n')
                request = urllib.request.Request(origin + '/agent/dispatch',
                    data=json.dumps({'verb': 'role-create', 'asUser': user,
                                     'params': {'name': 'artifact-proof', 'bind': session}}).encode(),
                    headers={'Content-Type': 'application/json', 'Authorization': 'Bearer ' + device['token']})
                with urllib.request.urlopen(request, timeout=20) as response:
                    response.read()
                # Wrapper supplies attribution, with no token or credential in the saved bundle.
                wrapper = root / 'cli-wrapper'
                wrapper.write_text('#!/bin/sh\nexec ' + __import__('shlex').quote(executable) +
                                   ' "$@" --as artifact-proof\n')
                wrapper.chmod(0o700)
                def results(*argv):
                    return subprocess.check_output([sys.executable, str(CLI), *map(str, argv)], env=env, cwd=root)
                publication = json.loads(results('publish', '--run', run, '--work-item', work,
                                         '--assignment', assignment, '--cli', wrapper))
                restored = root / 'restored'
                results('restore', '--artifact', publication['index_artifact'], '--out', restored, '--cli', wrapper)
                for path in run.iterdir():
                    assert path.read_bytes() == (restored / path.name).read_bytes()
                print(json.dumps({'result': 'pass', 'verified_files': publication['files_verified'],
                                  'package_cli_sha256': hashlib.sha256(Path(executable).read_bytes()).hexdigest(),
                                  'assertions': ['actual disposable gateway', 'recorded artifacts',
                                                 'retrieved bytes match originals', 'restored index matches']}))
            finally:
                gateway.terminate()
                try:
                    gateway.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    gateway.kill(); gateway.wait()


if __name__ == '__main__':
    main()
