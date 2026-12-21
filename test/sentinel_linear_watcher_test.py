#!/usr/bin/env python3
"""Synthetic webhook acceptance. Public examples do not include label delta deliveries."""
import hashlib
import hmac
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import tempfile
import time
import unittest
import sys
import urllib.request

WATCHER = Path(__file__).resolve().parents[1] / 'priv/kungfu/sentinels/sentinels/linear'
loader = importlib.machinery.SourceFileLoader('linear', str(WATCHER))
spec = importlib.util.spec_from_loader(loader.name, loader)
linear = importlib.util.module_from_spec(spec)
spec.loader.exec_module(linear)


def wait_for_listener(port, proc=None, timeout=90):
    """Wait for the watcher's loopback listener.

    Python's HTTPServer resolves its own address while binding. Where that
    reverse lookup is slow (about 35 seconds on hosted macOS runners), the port
    is bound but drops connections until the lookup returns.
    """
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc is not None and proc.poll() is not None:
            raise AssertionError('watcher exited before listening')
        try:
            with socket.create_connection(('127.0.0.1', port), timeout=5): return
        except OSError: time.sleep(.05)
    raise AssertionError('listener did not start')


def issue(action='create', **changes):
    data = dict(id='issue-uuid', identifier='ENG-42', title='A bug', teamId='team-uuid',
                team={'key': 'ENG'}, stateId='triage', state={'name': 'Triage', 'type': 'triage'},
                assigneeId='person', priority=2, labelIds=['a', 'b'], updatedAt='v1',
                url='https://linear.app/acme/issue/ENG-42')
    data.update(changes)
    return dict(type='Issue', action=action, organizationId='workspace', createdAt='change-time',
                actor={'id': 'writer'}, data=data)


class Acceptance(unittest.TestCase):
    def test_routes_and_silence(self):
        rows = linear.normalize(issue(), set())
        self.assertEqual([r[1].split('/')[-1] for r in rows], ['issue.created', 'issue.label', 'issue.label'])
        self.assertEqual(rows[0][2]['assignee_id'], 'person')
        for old, new in zip(['triage', 'todo', 'progress', 'review', 'done', 'progress'],
                            ['todo', 'progress', 'review', 'done', 'progress', 'canceled']):
            p = issue('update', stateId=new)
            p['updatedFrom'] = {'stateId': old}
            row, = linear.normalize(p, set())
            self.assertEqual(row[2]['prev_state_id'], old)
        p = issue('update', assigneeId=None, priority=0, labelIds=['b', 'c'])
        p['updatedFrom'] = {'assigneeId': 'person', 'priority': 2, 'labelIds': ['a', 'b']}
        rows = linear.normalize(p, set())
        self.assertEqual(len(rows), 4)
        self.assertEqual(rows[0][2]['assignee_id'], '')
        self.assertEqual(rows[1][2]['priority'], '0')
        self.assertEqual([(r[2]['label_id'], r[2]['action']) for r in rows[2:]], [('c', 'added'), ('a', 'removed')])
        p['updatedFrom'] = {'labelIds': ['c', 'b']}
        self.assertEqual(linear.normalize(p, set()), [])
        p['updatedFrom'] = {'title': 'old'}
        self.assertEqual(linear.normalize(p, set()), [])
        p['updatedFrom'] = {'assigneeId': None}
        p['data']['assigneeId'] = 'person'
        self.assertEqual(linear.normalize(p, set())[0][2]['prev_assignee_id'], '')
        self.assertEqual(linear.normalize(issue(), {'writer'}), [])
        p = issue(); p['actor'] = None
        self.assertEqual(linear.normalize(p, set())[0][2]['actor_id'], '')

    def test_comments(self):
        url = 'https://linear.app/acme/profiles/Alex'
        p = dict(type='Comment', action='create', organizationId='workspace', createdAt='now',
                 data=dict(id='comment', issueId='issue-uuid', userId='author', parentId='parent',
                           body=f'[Alex]({url}?x=1) {url}/#anchor {url} https://linear.app/acme/profiles/Other\n'
                                f'`{url}/Inline`\n```\n{url}/Fenced\n```\n~~~python\n{url}/Tilde\n~~~\n@alex'))
        rows = linear.normalize(p, set())
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows[0][2]['scope'], 'issue-uuid')
        self.assertNotIn('state', rows[0][2])
        self.assertEqual(rows[0][2]['parent_id'], 'parent')
        self.assertEqual(rows[1][2]['profile_url'], url)
        self.assertEqual(linear.normalize(p, {'author'}), [])
        del p['data']['issueId']
        self.assertEqual(linear.normalize(p, set()), [])

    def test_profile_markdown_boundaries(self):
        url = 'https://linear.app/acme/profiles/Alex'
        cases = [
            (f'- ~~~\n  {url}\n  ~~~', []),
            (f'- > ~~~\n  > {url}\n  > ~~~', []),
            (f'# `\n{url}\n`', [url]),
            (f'- item\n  ~~~\n  {url}\n  ~~~', []),
            (f'`\n# Heading\n{url}\n`', [url]),
            (f'`\n---\n{url}\n`', [url]),
            (f'1. ```\n   {url}\n   ```', []),
            (f'> - ~~~\n>   {url}\n>   ~~~', []),
            (f'- - ~~~\n    {url}\n    ~~~', []),
            (f'- ~~~\n  hidden\n\n{url}', [url]),
            (f'`\n\n{url}\n\n`', [url]),
            (f'`\n{url}\n`', []),
            (f'\\`{url}\\`', [url]),
            (f'\\\\`{url}\\\\`', []),
            (f'Please ask {url}.', [url]),
            (f'({url}), {url}! {url}; {url}:', [url]),
            (f'[Alex]({url}/?tab=1#bio)', [url]),
            (f'{url}/extra {url}/extra?tab=1', []),
            (f'~~~\n~~~ not a closer\n{url}\n~~~', []),
            (f'> ~~~\n> {url}\n> ~~~', []),
            (f'> > ```python\n> > {url}\n> > ```', []),
            (f'> ~~~\n> hidden\n\n{url}', [url]),
            (f'`` {url} `', [url]),
            (f'` {url} ``', [url]),
            (f'`` {url} ``', []),
            (f'`` ` {url} ` ``', []),
            (f'```python\n``\n{url}\n```', []),
            (f'~~~\n{url}\n~~~~   \n{url}Visible', [url + 'Visible']),
        ]
        for body, expected in cases:
            with self.subTest(body=body):
                self.assertEqual(linear.profile_links(body), expected)

    def test_signed_http_durable_replay_and_failures(self):
        with tempfile.TemporaryDirectory() as root:
            root = Path(root)
            (root/'tightbeam').write_text('''#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path
root = Path(os.environ['TEST_ROOT'])
if sys.argv[2] == 'demand':
    if (root/'fail').exists(): sys.exit(1)
    time.sleep(float((root/'slow').read_text()) if (root/'slow').exists() else 0)
    print((root/'demand').read_text())
else:
    if (root/'post-fail').exists(): sys.exit(1)
    with (root/'posts').open('a') as f: f.write(json.dumps(sys.argv[1:])+'\\n')
''')
            (root/'tightbeam').chmod(0o755)
            (root/'fail').touch()
            demand = {'demand': [{'kind': linear.PREFIX+'issue.created', 'filter': {'team': ['ENG'], 'scope': ['issue-uuid']}}]}
            (root/'demand').write_text(json.dumps(demand))
            with socket.socket() as s:
                s.bind(('127.0.0.1', 0)); port = s.getsockname()[1]
            env = dict(os.environ, PATH=str(root)+':'+os.environ['PATH'], TEST_ROOT=str(root),
                       LINEAR_WEBHOOK_PORT=str(port), LINEAR_WEBHOOK_SECRET='fixture-secret')
            processes = []
            def start():
                p = subprocess.Popen([str(WATCHER)], cwd=root, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                processes.append(p)
                wait_for_listener(port, p)
                return p
            def send(payload):
                raw = json.dumps(payload).encode()
                req = urllib.request.Request(f'http://127.0.0.1:{port}/linear', data=raw,
                    headers={'Linear-Signature': hmac.new(b'fixture-secret', raw, hashlib.sha256).hexdigest(), 'Linear-Delivery':'diagnostic'})
                before = time.monotonic()
                with urllib.request.urlopen(req, timeout=30) as r: self.assertEqual(r.status, 200)
                self.assertLess(time.monotonic()-before, 1)
            def wait_for(check):
                for _ in range(200):
                    if check(): return
                    time.sleep(.025)
                self.fail('queue did not converge')
            def pending():
                with sqlite3.connect(root/'linear.sqlite3') as db:
                    return db.execute('SELECT count(*) FROM occurrences WHERE terminal=0').fetchone()[0]
            try:
                p = start(); send(issue())
                bad = urllib.request.Request(f'http://127.0.0.1:{port}/linear', data=b'{}', headers={'Linear-Signature':'wrong'})
                with self.assertRaises(urllib.error.HTTPError) as refused:
                    urllib.request.urlopen(bad, timeout=30)
                self.assertEqual(refused.exception.code, 401)
                self.assertEqual(pending(), 3)
                p.kill(); p.wait()  # interrupt after committed receipt, failed demand
                (root/'fail').unlink(); (root/'slow').write_text('1.5')
                (root/'post-fail').touch()
                p = start(); send(issue())  # slow CLI cannot delay acknowledgement
                time.sleep(1.7)
                self.assertEqual(pending(), 1)  # failed post retained; no-demand labels terminal
                (root/'post-fail').unlink()
                wait_for(lambda: pending() == 0)
                posts = (root/'posts').read_text().splitlines()
                self.assertEqual(len(posts), 1)
                # Stage the post/local-ack crash window: the accepted key is pending again.
                with sqlite3.connect(root/'linear.sqlite3') as db:
                    db.execute("UPDATE occurrences SET terminal=0 WHERE event=?", (linear.PREFIX+'issue.created',))
                p.kill(); p.wait(); p = start()
                wait_for(lambda: pending() == 0)
                replay = (root/'posts').read_text().splitlines()
                self.assertEqual(replay[0], replay[1])
                # Terminal no-demand label keys must not reach later subscribers.
                demand['demand'].append({'kind':linear.PREFIX+'issue.label', 'filter':{}})
                (root/'demand').write_text(json.dumps(demand))
                changed = issue(); changed['createdAt'] = 'retry-time'; changed['data']['title'] = 'retry title'
                send(changed); time.sleep(.1)
                self.assertEqual((root/'posts').read_text().splitlines(), replay)
                with sqlite3.connect(root/'linear.sqlite3') as db:
                    stored = json.loads(db.execute('SELECT details FROM occurrences WHERE event=?', (linear.PREFIX+'issue.created',)).fetchone()[0])
                self.assertEqual(stored['title'], 'A bug')
            finally:
                for p in processes:
                    if p.poll() is None: p.kill()
                    p.wait()


def live_cli():
    # Uses the real CLI/gateway provided by the isolated ExUnit fixture.
    with tempfile.TemporaryDirectory() as root:
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0)); port = sock.getsockname()[1]
        env = dict(os.environ, LINEAR_WEBHOOK_PORT=str(port), LINEAR_WEBHOOK_SECRET='fixture-secret')
        proc = subprocess.Popen([str(WATCHER)], cwd=root, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        try:
            wait_for_listener(port, proc)
            def deliver(p):
                raw = json.dumps(p).encode()
                req = urllib.request.Request(f'http://127.0.0.1:{port}/linear', data=raw,
                    headers={'Linear-Signature': hmac.new(b'fixture-secret', raw, hashlib.sha256).hexdigest()})
                with urllib.request.urlopen(req, timeout=30) as response: assert response.status == 200
            deliver(issue()); deliver(issue())
            p = issue('update', stateId='done', state={'name':'Done', 'type':'completed'})
            p['updatedFrom'] = {'stateId':'review'}
            deliver(p)
            url = 'https://linear.app/acme/profiles/Alex'
            deliver(dict(type='Comment', action='create', organizationId='workspace', createdAt='now',
                         data=dict(id='comment-live', issueId='issue-uuid', userId='author',
                                   body=f'Ask {url}. {url}/extra\n> ~~~\n> {url}Hidden\n> ~~~\n\n`` {url} `')))
            for comment_id, body in [
                ('list-code', f'- ~~~\n  {url}\n  ~~~'),
                ('paragraphs', f'`\n\n{url}\n\n`'),
                ('escaped', f'\\`{url}\\`'),
                ('multiline-code', f'`\n{url}\n`'),
            ]:
                deliver(dict(type='Comment', action='create', organizationId='workspace', createdAt='now',
                             data=dict(id=comment_id, issueId='issue-uuid', userId='author', body=body)))
            for _ in range(200):
                with sqlite3.connect(Path(root)/'linear.sqlite3') as db:
                    if db.execute('SELECT count(*) FROM occurrences WHERE terminal=0').fetchone()[0] == 0: break
                time.sleep(.025)
            else: raise AssertionError('real CLI queue did not drain')
            # Force a replay across the actual immutable-fact boundary.
            proc.kill(); proc.wait()
            with sqlite3.connect(Path(root)/'linear.sqlite3') as db:
                db.execute("UPDATE occurrences SET terminal=0 WHERE event=?", (linear.PREFIX+'issue.created',))
            proc = subprocess.Popen([str(WATCHER)], cwd=root, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
            wait_for_listener(port, proc)  # the replay worker starts once the listener is bound
            for _ in range(200):
                with sqlite3.connect(Path(root)/'linear.sqlite3') as db:
                    if db.execute('SELECT count(*) FROM occurrences WHERE terminal=0').fetchone()[0] == 0: break
                time.sleep(.025)
            else: raise AssertionError('real CLI replay did not drain')
        finally:
            proc.kill(); proc.wait()
            errors = proc.stderr.read().decode()
            if 'failed' in errors: raise AssertionError(errors)


if __name__ == '__main__':
    if '--live-cli' in sys.argv: live_cli()
    else: unittest.main()
