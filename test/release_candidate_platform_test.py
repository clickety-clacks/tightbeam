"""Platform-scoped candidate proof, staging and install payload contracts."""

import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / 'scripts/verify_release_candidate_manifest.py'
STAGE = ROOT / 'scripts/verify_release_candidate_stage.py'
LINUX = 'linux-x86_64'
DARWIN = 'darwin-aarch64'


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def canonical(value):
    return (json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n').encode()


class PlatformProofTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / 'repo'
        self.repo.mkdir()
        self.git('init', '-q', '-b', 'main')
        self.git('config', 'user.name', 'Release Test')
        self.git('config', 'user.email', 'release@example.invalid')
        (self.repo / 'content').write_text('base\n')
        self.git('add', '.')
        self.git('commit', '-qm', 'base')
        self.base = self.git('rev-parse', 'HEAD')
        (self.repo / 'cli').mkdir()
        (self.repo / 'cli/Cargo.toml').write_text('version = "1.0.0"\n')
        self.git('add', '.')
        self.git('commit', '-qm', 'candidate')
        self.sha = self.git('rev-parse', 'HEAD')
        self.evidence = self.root / 'evidence'
        self.evidence.mkdir()
        self.input = self.evidence / 'candidate-input.json'
        self.input.write_bytes(canonical({'schema': 'tightbeam-release-candidate-input/v1',
                                         'repository': 'clickety-clacks/tightbeam',
                                         'candidate_ref': 'refs/heads/main', 'source_sha': self.sha,
                                         'protected_base_sha': self.base, 'reviewed_feature_shas': [self.sha]}))
        self.proof = self.evidence / 'release-candidate-manifest.json'
        self.stage = self.root / 'stage'
        self.package(LINUX)

    def git(self, *args):
        return subprocess.check_output(['git', *args], cwd=self.repo, text=True).strip()

    def package(self, platform):
        package = self.evidence / f'packages/{platform}/tightbeam-1.0.0-{platform}.tgz'
        package.parent.mkdir(parents=True, exist_ok=True)
        record = {'format': 'tightbeam-release-provenance/v1', 'repository': 'clickety-clacks/tightbeam',
                  'tag': 'v1.0.0+2', 'commit': self.sha}
        with tarfile.open(package, 'w:gz') as archive:
            value = canonical(record)
            member = tarfile.TarInfo('tightbeam/release-provenance.json')
            member.size = len(value)
            archive.addfile(member, io.BytesIO(value))
            binary = b'#!/bin/sh\necho fixture\n'
            member = tarfile.TarInfo('tightbeam/bin/tightbeam')
            member.size = len(binary)
            member.mode = 0o755
            archive.addfile(member, io.BytesIO(binary))
        toolchain = self.evidence / f'toolchains/{platform}.txt'
        toolchain.parent.mkdir(exist_ok=True)
        toolchain.write_text('Erlang/OTP 28\nElixir 1.19.5\nrustc 1.90\npackage smoke: OK\n')
        return package

    def command(self, *args, success=True):
        process = subprocess.run([str(a) for a in args], text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if success:
            self.assertEqual(process.returncode, 0, process.stdout)
        else:
            self.assertNotEqual(process.returncode, 0, process.stdout)
        return process.stdout

    def create(self, platform=LINUX, success=True):
        return self.command(sys.executable, MANIFEST, 'create', '--candidate-input', self.input,
                            '--evidence-root', self.evidence, '--workflow-sha', self.sha,
                            '--run-id', '12345', '--output', self.proof, '--platform', platform, success=success)

    def verify(self, platform=LINUX, success=True, sha=None):
        return self.command(sys.executable, MANIFEST, 'verify', '--manifest', self.proof,
                            '--evidence-root', self.evidence, '--repository-root', self.repo,
                            '--expected-repository', 'clickety-clacks/tightbeam', '--expected-ref', 'refs/heads/main',
                            '--expected-source-sha', sha or self.sha, '--expected-workflow-sha', self.sha,
                            '--platform', platform, success=success)

    def staging(self, operation='create', platform=LINUX, success=True):
        return self.command(sys.executable, STAGE, operation, '--proof-manifest', self.proof,
                            '--evidence-root', self.evidence, '--stage-root', self.stage,
                            '--repository-root', self.repo, '--repository', 'clickety-clacks/tightbeam',
                            '--server-url', 'https://github.com', '--run-id', '12345', '--source-sha', self.sha,
                            '--workflow-sha', self.sha, '--release-tag', 'v1.0.0+2', '--version', '1.0.0',
                            '--platform', platform, '--require-embedded-provenance', success=success)

    def test_linux_proof_and_stage_are_complete_without_any_darwin_file(self):
        self.create()
        self.verify()
        proof = json.loads(self.proof.read_bytes())
        self.assertEqual(proof['schema'], 'tightbeam-release-candidate-proof/v2')
        self.assertEqual(proof['platforms'], [LINUX])
        self.assertEqual([row['platform'] for row in proof['packages']], [LINUX])
        self.assertEqual([row['platform'] for row in proof['toolchains']], [LINUX])
        self.staging()
        self.staging('verify')
        archives = list(self.stage.glob('*.tgz'))
        self.assertEqual(len(archives), 1)
        self.assertIn(LINUX, archives[0].name)
        original = self.evidence / f'packages/{LINUX}/tightbeam-1.0.0-{LINUX}.tgz'
        self.assertEqual(archives[0].read_bytes(), original.read_bytes())
        provenance = json.loads((self.stage / 'release-provenance.json').read_bytes())
        self.assertEqual(provenance['assets'], [archives[0].name, 'release-candidate-manifest.json'])

    def test_platform_proofs_cannot_claim_other_platform_or_complete_coverage(self):
        self.create()
        self.verify('all', success=False)
        self.verify(DARWIN, success=False)
        self.staging(platform='all', success=False)
        self.staging(platform=DARWIN, success=False)
        proof = json.loads(self.proof.read_bytes())
        proof['platforms'] = [DARWIN]
        self.proof.write_bytes(canonical(proof))
        self.verify(success=False)
        self.staging(success=False)

    def test_linux_missing_toolchain_wrong_source_and_changed_hashes_still_block(self):
        self.create()
        self.verify(success=False, sha='b' * 40)
        package = self.evidence / f'packages/{LINUX}/tightbeam-1.0.0-{LINUX}.tgz'
        package.write_bytes(b'changed')
        self.verify(success=False)
        self.staging(success=False)
        self.package(LINUX)
        (self.evidence / f'toolchains/{LINUX}.txt').unlink()
        self.create(success=False)

    def test_linux_embedded_provenance_and_staged_bytes_still_block_mismatch(self):
        self.create()
        original = self.evidence / f'packages/{LINUX}/tightbeam-1.0.0-{LINUX}.tgz'
        with tarfile.open(original, 'w:gz'):
            pass
        self.create()
        self.staging(success=False)
        self.package(LINUX)
        self.create()
        self.staging()
        next(self.stage.glob('*.tgz')).write_bytes(b'changed')
        self.staging('verify', success=False)

    def test_darwin_proof_and_stage_follow_without_claiming_linux(self):
        self.package(DARWIN)
        self.create(DARWIN)
        self.verify(DARWIN)
        self.staging(platform=DARWIN)
        archives = list(self.stage.glob('*.tgz'))
        self.assertEqual(len(archives), 1)
        self.assertIn(DARWIN, archives[0].name)
        self.verify(LINUX, success=False)

    def test_complete_proof_retains_original_schema_and_requires_both_platforms(self):
        self.create('all', success=False)
        self.package(DARWIN)
        self.create('all')
        self.verify('all')
        proof = json.loads(self.proof.read_bytes())
        self.assertEqual(proof['schema'], 'tightbeam-release-candidate-proof/v1')
        self.assertNotIn('platforms', proof)
        self.staging(platform='all')
        self.staging('verify', platform='all')
        self.assertEqual(len(list(self.stage.glob('*.tgz'))), 2)

    def render_install(self, purpose='candidate-soak', success=True):
        package = next(self.stage.glob('*linux-x86_64*.tgz'))
        data = json.loads((ROOT / 'packaging/release-install/example-release.json').read_text())
        data['purpose'] = purpose
        data['release'].update(version='1.0.0', build=2, tag='v1.0.0+2', source_commit=self.sha,
                               package=package.name, package_sha256=digest(package),
                               build_id='sha256-' + digest(package),
                               checksums_sha256=digest(self.stage / 'SHA256SUMS'),
                               provenance_sha256=digest(self.stage / 'release-provenance.json'))
        input_path = self.root / 'install.json'
        input_path.write_text(json.dumps(data))
        output = self.root / purpose
        result = self.command(sys.executable, ROOT / 'packaging/release-install/render_release.py',
                              input_path, self.stage, output, success=success)
        return output, result

    def launcher_proof_check(self, output, success=True):
        # Execute the rendered launcher's actual read-only jq check, without
        # entering any live installation, root, filesystem or service operations.
        launcher = (output / 'install.sh').read_text()
        check = re.search(r"^  /usr/bin/jq -e --arg source .*?candidate proof manifest identity mismatch'",
                          launcher, re.M | re.S)
        self.assertIsNotNone(check)
        manifest = json.loads((output / 'manifest.json').read_text())
        env = dict(os.environ, DIR=str(output), PURPOSE=manifest['purpose'],
                   NEW_SOURCE=manifest['release']['source_commit'],
                   CANDIDATE_RUN=manifest['candidate']['run_id'],
                   CANDIDATE_WORKFLOW_SHA=manifest['candidate']['workflow_sha'],
                   NEW_PACKAGE_SHA=manifest['release']['package_sha256'],
                   NEW_VERSION=manifest['release']['version'])
        script = 'set -eu\nfail() { echo "$*" >&2; exit 1; }\n' + check[0].replace('/usr/bin/jq', 'jq', 1)
        result = subprocess.run(['bash', '-c', script], env=env, text=True, capture_output=True)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('candidate proof manifest identity mismatch', result.stderr)

    def test_linux_selector_payload_renders_without_darwin(self):
        self.create()
        self.staging()
        output, _ = self.render_install()
        package = next(self.stage.glob('*.tgz'))
        self.assertEqual((output / package.name).read_bytes(), package.read_bytes())
        self.assertIn('Candidate workflow run 12345', (output / 'install-sheet.md').read_text())
        self.launcher_proof_check(output)

    def test_launcher_rejects_wrong_linux_proof_scope_and_identity(self):
        self.create()
        self.staging()
        output, _ = self.render_install()
        path = output / 'release-candidate-manifest.json'
        original = json.loads(path.read_bytes())
        for key, value in (('platforms', [DARWIN]), ('platforms', [LINUX, DARWIN]),
                           ('platforms', []), ('platforms', None),
                           ('run_id', '54321'), ('source_sha', 'b' * 40),
                           ('workflow_sha', 'b' * 40), ('packages', [])):
            with self.subTest(key=key, value=value):
                path.write_bytes(canonical(dict(original, **{key: value})))
                self.launcher_proof_check(output, success=False)
        path.write_bytes(canonical(original))
        manifest_path = output / 'manifest.json'
        manifest = json.loads(manifest_path.read_text())
        manifest['purpose'] = 'release-install'
        manifest_path.write_bytes(canonical(manifest))
        self.launcher_proof_check(output, success=False)

    def test_release_install_rejects_linux_only_proof(self):
        self.create()
        self.staging()
        _, result = self.render_install('release-install', success=False)
        self.assertIn('candidate proof does not bind', result)

    def test_complete_proof_still_renders_and_passes_launcher_for_release_install(self):
        self.package(DARWIN)
        self.create('all')
        self.staging(platform='all')
        output, _ = self.render_install('release-install')
        self.launcher_proof_check(output)

    def test_linux_install_channels_keep_linux_hash_checks_without_darwin(self):
        self.create()
        self.staging()
        output = self.root / 'channels'
        self.command('node', ROOT / 'packaging/prepare-install-channels.mjs', 'v1.0.0+2',
                     self.stage / 'SHA256SUMS', output, LINUX)
        formula = (output / 'tightbeam.rb').read_text()
        self.assertIn('on_linux do', formula)
        self.assertNotIn('on_macos do', formula)
        code = '''import { archives } from './packaging/npm/release.mjs';
import { readFileSync } from 'node:fs';
const sums = readFileSync(process.argv[1], 'utf8');
const row = archives('v1.0.0+2', sums, ['linux-x64'])['linux-x64'];
if (!row.name.includes('linux-x86_64')) process.exit(1);
let failed = false;
try { archives('v1.0.0+2', sums); } catch { failed = true; }
if (!failed) process.exit(2);
try { archives('v1.0.0+2', '', ['linux-x64']); process.exit(3); } catch {}
'''
        result = subprocess.run(['node', '--input-type=module', '-e', code, str(self.stage / 'SHA256SUMS')], cwd=ROOT)
        self.assertEqual(result.returncode, 0)

    def test_npm_installs_linux_only_bytes_and_still_checks_the_archive_digest(self):
        self.create()
        self.staging()
        code = """import { install } from './packaging/npm/install.mjs';
import { readFile, access } from 'node:fs/promises';
import { join } from 'node:path';
const [stage, home] = process.argv.slice(1);
const request = async url => new Response(await readFile(join(stage, decodeURIComponent(String(url).split('/').pop()))));
const executable = await install({tag:'v1.0.0+2', platform:'linux-x64', home, request});
await access(executable);
let rejected = false;
try {
  await install({tag:'v1.0.0+2', platform:'linux-x64', home,
    request: async url => String(url).endsWith('.tgz') ? new Response('changed bytes') : request(url)});
} catch (error) { rejected = /SHA-256 mismatch/.test(error.message); }
if (!rejected) throw new Error('Linux archive digest was not checked');
"""
        result = subprocess.run(['node', '--input-type=module', '-e', code, str(self.stage), str(self.root / 'home')], cwd=ROOT,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_complete_channel_generation_still_contains_both_platforms(self):
        self.package(DARWIN)
        self.create('all')
        self.staging(platform='all')
        output = self.root / 'full-channels'
        self.command('node', ROOT / 'packaging/prepare-install-channels.mjs', 'v1.0.0+2',
                     self.stage / 'SHA256SUMS', output)
        formula = (output / 'tightbeam.rb').read_text()
        self.assertIn('on_linux do', formula)
        self.assertIn('on_macos do', formula)

    def test_workflow_linux_ancestry_contains_no_darwin_dependency(self):
        workflow = (ROOT / '.github/workflows/release-candidate.yml').read_text()
        sections = re.split(r'(?m)^  ([a-z][a-z0-9-]*):\n', workflow.split('jobs:\n', 1)[1])
        jobs = dict(zip(sections[1::2], sections[2::2]))
        deps = {}
        for job, body in jobs.items():
            value = re.search(r'(?m)^    needs: (.+)$', body)
            deps[job] = [] if not value else value[1].strip('[]').replace(' ', '').split(',')
        def ancestors(job):
            return {parent for direct in deps[job] for parent in {direct, *ancestors(direct)}}
        for job in ('test', 'package', 'proof-linux', 'installer-setup'):
            self.assertFalse(ancestors(job) & {'test-darwin', 'package-darwin', 'proof-darwin', 'proof'}, job)
        self.assertEqual(deps['package'], ['metadata', 'test'])
        self.assertEqual(deps['package-darwin'], ['metadata', 'test-darwin'])
        self.assertEqual(deps['proof-linux'], ['metadata', 'package'])
        self.assertEqual(deps['proof-darwin'], ['metadata', 'package-darwin'])
        self.assertEqual(deps['installer-setup'], ['metadata', 'proof-linux'])
        self.assertEqual(set(deps['proof']), {'metadata', 'proof-linux', 'proof-darwin'})
        self.assertIn('platform: linux-x86_64', jobs['test'])
        self.assertNotIn('platform: darwin-aarch64', jobs['test'])
        self.assertIn('platform: darwin-aarch64', jobs['test-darwin'])
        self.assertIn('steps: *candidate-test-steps', jobs['test-darwin'])
        self.assertIn('steps: *candidate-package-steps', jobs['package-darwin'])
        self.assertIn('verify_staged_setup_entrypoints "$PWD/candidate-stage" linux-x86_64', jobs['installer-setup'])
        # The final complete artifact names must stay unsuffixed.
        from exact_head_ci_test import evaluate
        suffix = "env.PROOF_PLATFORM != 'all' && format('-{0}', env.PROOF_PLATFORM) || ''"
        self.assertEqual(evaluate(suffix, {'env.PROOF_PLATFORM': 'all'}), '')
        self.assertEqual(evaluate(suffix, {'env.PROOF_PLATFORM': LINUX}), '-' + LINUX)


if __name__ == '__main__':
    unittest.main()
