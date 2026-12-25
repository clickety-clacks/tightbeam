"""Platform-scoped candidate proof, staging and install payload contracts."""

import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / 'scripts/verify_release_candidate_manifest.py'
STAGE = ROOT / 'scripts/verify_release_candidate_stage.py'
LINUX = 'linux-x86_64'
DARWIN = 'darwin-aarch64'
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / 'scripts'))
import verify_candidate_ci as candidate_ci


def workflow_script(filename, name):
    text = (ROOT / '.github/workflows' / filename).read_text()
    step = re.search(r'^      - (?:&[\w-]+\n        )?(?:id: [^\n]+\n        )?name: ' + re.escape(name) +
                     r'\n(.*?)(?=^      - |\Z)', text, re.M | re.S)[1]
    script = step.split('        run: |\n', 1)[1]
    lines = []
    for line in script.rstrip().splitlines():
        if line.strip() and not line.startswith('          '):
            break
        lines.append(line[10:])
    return '\n'.join(lines) + '\n'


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

    def test_fixture_proposal_retains_pinned_upgrades_and_prunes_unreferenced_history(self):
        workflow = (ROOT / '.github/workflows/publish-release.yml').read_text()
        job = workflow.split('  propose-fixture:\n', 1)[1].split('  installer-smoke:\n', 1)[0]
        self.assertIn('    needs: generate-fixture\n', job)
        self.assertIn("if: ${{ !cancelled() && needs.generate-fixture.result == 'success' }}", job)

        folder = self.repo / 'test/fixtures/releases'
        folder.mkdir(parents=True)
        for version in range(1, 7):
            (folder / f'1.0.0+{version}.sql').write_text(f'SELECT {version};\n')
        (self.repo / 'test/upgrade_test.exs').write_text('restore("1.0.0+1.sql")\n')
        self.git('add', 'test')
        self.git('commit', '-qm', 'Existing upgrade fixtures')
        origin = self.root / 'origin.git'
        self.git('init', '--bare', '-q', str(origin))
        self.git('remote', 'add', 'origin', str(origin))

        download = self.repo / 'fixture'
        download.mkdir()
        (download / '1.0.0+7.sql').write_text('SELECT 7;\n')
        env = dict(os.environ, RELEASE_TAG='v1.0.0+7', GITHUB_STEP_SUMMARY=str(self.root / 'summary'))
        env.pop('GH_TOKEN', None)
        # Git operates against the local bare remote. The GitHub PR call is synthetic.
        gh = 'gh() { case "$*" in "pr list "*) ;; "pr create "*) echo https://example.invalid/pull/1 ;; *) return 1 ;; esac; }\n'
        script = workflow_script('publish-release.yml', 'Open a fixture pull request')
        result = subprocess.run(['bash', '-euo', 'pipefail', '-c', gh + script], cwd=self.repo,
                                env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(sorted(path.name for path in folder.glob('*.sql')),
                         [f'1.0.0+{version}.sql' for version in (1, 4, 5, 6, 7)])
        self.assertEqual(self.git('show', 'HEAD:test/fixtures/releases/1.0.0+1.sql'), 'SELECT 1;')
        self.assertEqual(self.git('show', 'HEAD:test/fixtures/releases/1.0.0+7.sql'), 'SELECT 7;')
        self.assertEqual(self.git('ls-remote', 'origin', 'refs/heads/release-fixture/1.0.0+7'),
                         f"{self.git('rev-parse', 'HEAD')}\trefs/heads/release-fixture/1.0.0+7")

    def package(self, platform, agent=None):
        package = self.evidence / f'packages/{platform}/tightbeam-1.0.0-{platform}.tgz'
        package.parent.mkdir(parents=True, exist_ok=True)
        record = {'format': 'tightbeam-release-provenance/v1', 'repository': 'clickety-clacks/tightbeam',
                  'tag': 'v1.0.0+2', 'commit': self.sha, **getattr(self, 'embedded_branch', {})}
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
            if agent:
                value = canonical({'version': agent})
                member = tarfile.TarInfo('tightbeam/libexec/harklight-agent.json')
                member.size = len(value)
                archive.addfile(member, io.BytesIO(value))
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
        extra = ['--ci-run-id', self.ci_run_id] if getattr(self, 'ci_run_id', '') else []
        return self.command(sys.executable, getattr(self, 'tools', ROOT) / MANIFEST.relative_to(ROOT),
                            'create', '--candidate-input', self.input,
                            '--evidence-root', self.evidence, '--workflow-sha', getattr(self, 'workflow_sha', self.sha),
                            '--run-id', '12345', '--output', self.proof, '--platform', platform, *extra, success=success)

    def verify(self, platform=LINUX, success=True, sha=None):
        return self.command(sys.executable, getattr(self, 'tools', ROOT) / MANIFEST.relative_to(ROOT), 'verify', '--manifest', self.proof,
                            '--evidence-root', self.evidence, '--repository-root', self.repo,
                            '--expected-repository', 'clickety-clacks/tightbeam', '--expected-ref', 'refs/heads/main',
                            '--expected-source-sha', sha or self.sha, '--expected-workflow-sha', getattr(self, 'workflow_sha', self.sha),
                            '--platform', platform, success=success)

    def staging(self, operation='create', platform=LINUX, success=True):
        extra = ['--ci-run-id', self.ci_run_id] if getattr(self, 'ci_run_id', '') else []
        return self.command(sys.executable, getattr(self, 'tools', ROOT) / STAGE.relative_to(ROOT), operation, '--proof-manifest', self.proof,
                            '--evidence-root', self.evidence, '--stage-root', self.stage,
                            '--repository-root', self.repo, '--repository', 'clickety-clacks/tightbeam',
                            '--server-url', 'https://github.com', '--run-id', '12345', '--source-sha', self.sha,
                            '--workflow-sha', getattr(self, 'workflow_sha', self.sha), '--release-tag', 'v1.0.0+2', '--version', '1.0.0',
                            '--platform', platform, '--require-embedded-provenance', *extra, success=success)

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

    def test_stage_provenance_names_each_platforms_bundled_harklight_agent(self):
        self.package(LINUX, agent='0.2.17')
        self.package(DARWIN, agent='0.2.18')
        self.create('all')
        self.staging(platform='all')
        self.staging('verify', platform='all')
        provenance = json.loads((self.stage / 'release-provenance.json').read_bytes())
        self.assertEqual(provenance['harklight_agent'], {DARWIN: '0.2.18', LINUX: '0.2.17'})
        output, _ = self.render_install('release-install')
        self.launcher_proof_check(output, verify_hash=True)

    def test_release_branch_candidate_is_verified_staged_and_published_like_main(self):
        # A release-candidate/* branch candidate goes through the real candidate
        # staging steps, then the publish workflow's real verification and
        # release-provenance steps, then the installer renderer and launcher.
        branch = 'release-candidate/1.0.0-example'
        ref = 'refs/heads/' + branch
        origin = self.root / 'origin.git'
        self.command('git', 'init', '-q', '--bare', origin)
        self.git('remote', 'add', 'origin', str(origin))
        self.git('push', '-q', 'origin', 'main', f'{self.sha}:{ref}')
        shutil.rmtree(self.evidence)
        self.evidence = self.repo / 'evidence'
        self.evidence.mkdir()
        self.input = self.evidence / 'candidate-input.json'
        self.input.write_bytes(canonical({'schema': 'tightbeam-release-candidate-input/v1',
                                          'repository': 'clickety-clacks/tightbeam',
                                          'candidate_ref': ref, 'source_sha': self.sha,
                                          'protected_base_sha': self.base, 'reviewed_feature_shas': [self.sha]}))
        self.embedded_branch = {'candidate_ref': ref, 'protected_base_sha': self.base}
        self.package(LINUX)
        self.package(DARWIN)
        tooling = self.root / 'release-tooling'
        for directory in ('scripts', 'packaging/release-install'):
            shutil.copytree(ROOT / directory, tooling / directory, ignore=shutil.ignore_patterns('__pycache__'))
        api_path = self.root / 'api.json'
        run = {'id': 12345, 'event': 'workflow_dispatch', 'head_branch': branch, 'head_sha': self.sha,
               'status': 'completed', 'conclusion': 'success', 'workflow_id': 77}
        api_path.write_text(json.dumps(run))
        tools = self.root / 'bin'
        tools.mkdir()
        gh = tools / 'gh'
        gh.write_text(f'#!{sys.executable}\n' + '''import os,sys
from pathlib import Path
path=sys.argv[2]
if path.endswith('/actions/workflows/77'): print('.github/workflows/release-candidate.yml')
elif path.endswith('/actions/runs/12345'): print(Path(os.environ['CI_TEST_API']).read_text())
else: raise SystemExit('unexpected API request: '+path)
''')
        gh.chmod(0o755)
        env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ['PATH'], CI_TEST_API=str(api_path),
                   RUNNER_TEMP=str(self.root), GITHUB_REPOSITORY='clickety-clacks/tightbeam',
                   GITHUB_RUN_ID='12345', GITHUB_SERVER_URL='https://github.com', GITHUB_WORKSPACE=str(self.repo),
                   GITHUB_ENV=str(self.root / 'env'), GITHUB_OUTPUT=str(self.root / 'outputs'),
                   GITHUB_STEP_SUMMARY=str(self.root / 'summary'), PROOF_PLATFORM='all',
                   CANDIDATE_REF=ref, CANDIDATE_SHA=self.sha, WORKFLOW_SHA=self.sha, CI_RUN_ID='',
                   MANUAL_BRANCH='true')
        def shell(filename, step, success=True):
            Path(env['GITHUB_ENV']).write_text('')
            result = subprocess.run(['bash', '-eo', 'pipefail', '-c', workflow_script(filename, step)],
                                    cwd=self.repo, env=env, capture_output=True, text=True)
            if success:
                self.assertEqual(result.returncode, 0, step + '\n' + result.stdout + result.stderr)
            else:
                self.assertNotEqual(result.returncode, 0, step)
            env.update(line.split('=', 1) for line in Path(env['GITHUB_ENV']).read_text().splitlines())
            return result

        shell('release-candidate.yml', 'Create and verify the complete proof manifest')
        shell('release-candidate.yml', 'Create the selector-ready staging payload')
        self.evidence.rename(self.repo / 'candidate-evidence')
        self.evidence = self.repo / 'candidate-evidence'
        self.proof = self.evidence / 'release-candidate-manifest.json'
        self.stage = self.repo / 'candidate-stage'
        self.assertEqual(json.loads(self.proof.read_bytes())['candidate_ref'], ref)

        # The soak install of the unpublished branch candidate.
        output, _ = self.render_install('candidate-soak')
        self.launcher_proof_check(output, verify_hash=True)
        self.assertIn(f'unpublished candidate built from {branch} at', (output / 'install-sheet.md').read_text())

        # Publication derives the ref from the candidate run; nothing supplies it.
        del env['CANDIDATE_REF']
        env.update(CANDIDATE_RUN_ID='12345', RELEASE_TAG='v1.0.0+2')
        shell('publish-release.yml', 'Verify successful candidate workflow run')
        self.assertEqual(env['CANDIDATE_REF'], ref)
        shell('publish-release.yml', 'Verify candidate commit and unused release tag')
        shell('publish-release.yml', 'Verify candidate proof and package checksums')
        shell('publish-release.yml', 'Verify selector-ready candidate staging artifact')

        release_dir = self.root / 'release'
        release_dir.mkdir()
        for path in self.stage.glob('*.tgz'):
            shutil.copyfile(path, release_dir / path.name)
        shutil.copyfile(self.proof, release_dir / self.proof.name)
        # The step before the one under test copies the bundled known-model list here.
        (release_dir / 'known-models-v1.json').write_text('{"version": 1}\n')
        env.update(release_dir=str(release_dir), INSTALL_APPROVED_SHA=self.sha, SOAK_OUTCOME='healthy',
                   SOAKED_SHA=self.sha, darwin=next(release_dir.glob('*darwin*')).name,
                   linux=next(release_dir.glob('*linux*')).name)
        script = workflow_script('publish-release.yml', 'Prepare release from the verified candidate bytes')
        script = script[script.index('(\n  cd "$release_dir"'):]
        result = subprocess.run(['bash', '-euo', 'pipefail', '-c', script], cwd=self.repo,
                                env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for name in (env['darwin'], env['linux']):
            self.assertEqual((release_dir / name).read_bytes(), (self.stage / name).read_bytes())
        stage = self.stage
        self.stage = release_dir
        output, _ = self.render_install('release-install')
        self.launcher_proof_check(output)
        self.stage = stage

        # The launcher admits only main or a release-candidate/* branch.
        path = output / 'release-candidate-manifest.json'
        saved = path.read_bytes()
        for wrong in ('refs/heads/feature/example', 'refs/heads/release-candidates/x'):
            path.write_bytes(canonical(dict(json.loads(saved), candidate_ref=wrong)))
            self.launcher_proof_check(output, success=False)
        path.write_bytes(saved)

        # A run from another branch, a proof from a different ref and a moved
        # branch head each refuse publication.
        run['head_branch'] = 'feature/example'
        api_path.write_text(json.dumps(run))
        shell('publish-release.yml', 'Verify successful candidate workflow run', success=False)
        run['head_branch'] = 'release-candidate/1.0.0-other'
        api_path.write_text(json.dumps(run))
        shell('publish-release.yml', 'Verify successful candidate workflow run')
        shell('publish-release.yml', 'Verify candidate proof and package checksums', success=False)
        run['head_branch'] = branch
        api_path.write_text(json.dumps(run))
        shell('publish-release.yml', 'Verify successful candidate workflow run')
        self.git('push', '-q', '--force', 'origin', f'{self.base}:{ref}')
        shell('publish-release.yml', 'Verify candidate commit and unused release tag', success=False)
        self.git('push', '-q', '--force', 'origin', f'{self.sha}:{ref}')
        shell('publish-release.yml', 'Verify candidate commit and unused release tag')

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
        result = self.command(sys.executable, getattr(self, 'tools', ROOT) / 'packaging/release-install/render_release.py',
                              input_path, self.stage, output, success=success)
        return output, result

    def launcher_proof_check(self, output, success=True, verify_hash=False):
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
                   CANDIDATE_CI_RUN_ID=manifest['candidate'].get('ci_run_id', ''),
                   CANDIDATE_PROOF_SHA=manifest['candidate']['proof_manifest_sha256'],
                   NEW_PACKAGE_SHA=manifest['release']['package_sha256'],
                   NEW_VERSION=manifest['release']['version'])
        script = 'set -eu\nfail() { echo "$*" >&2; exit 1; }\n' + check[0].replace('/usr/bin/jq', 'jq', 1)
        if verify_hash:
            line = next(line for line in launcher.splitlines() if "fail 'candidate proof manifest hash mismatch'" in line)
            line = line.replace('/usr/bin/sha256sum', shutil.which('sha256sum'))
            script = 'set -eu\nfail() { echo "$*" >&2; exit 1; }\n' + line + '\n' + check[0].replace('/usr/bin/jq', 'jq', 1)
        result = subprocess.run(['bash', '-c', script], env=env, text=True, capture_output=True)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('candidate proof manifest ' + ('hash mismatch' if verify_hash else 'identity mismatch'), result.stderr)

    def test_linux_selector_payload_renders_without_darwin(self):
        self.create()
        self.staging()
        output, _ = self.render_install()
        package = next(self.stage.glob('*.tgz'))
        self.assertEqual((output / package.name).read_bytes(), package.read_bytes())
        self.assertIn('Candidate workflow run 12345', (output / 'install-sheet.md').read_text())
        self.assertIn('unpublished candidate built from main at', (output / 'install-sheet.md').read_text())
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
        for job in ('test', 'linux-package-bookworm', 'package', 'proof-linux', 'installer-setup'):
            self.assertFalse(ancestors(job) & {'test-darwin', 'package-darwin', 'proof-darwin', 'proof'}, job)
        self.assertEqual(deps['linux-package-bookworm'], ['metadata'])
        self.assertEqual(deps['package'], ['metadata', 'test', 'linux-package-bookworm'])
        self.assertIn('linux-package-bookworm', ancestors('installer-setup'))
        self.assertNotIn('linux-package-bookworm', ancestors('proof-darwin'))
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
        self.assertIn('SETUP_PLATFORM: linux-x86_64', jobs['installer-setup'])
        self.assertIn('verify_staged_setup_entrypoints "$PWD/candidate-stage" "$SETUP_PLATFORM"', jobs['installer-setup'])
        # The final complete artifact names must stay unsuffixed.
        from exact_head_ci_test import evaluate
        suffix = "env.PROOF_PLATFORM != 'all' && format('-{0}', env.PROOF_PLATFORM) || ''"
        self.assertEqual(evaluate(suffix, {'env.PROOF_PLATFORM': 'all'}), '')
        self.assertEqual(evaluate(suffix, {'env.PROOF_PLATFORM': LINUX}), '-' + LINUX)

    def test_main_ci_rejects_wrong_run_platform_source_and_result(self):
        run = {'id': 4321, 'repository': {'full_name': 'clickety-clacks/tightbeam'},
               'path': '.github/workflows/ci.yml', 'event': 'push', 'head_branch': 'main',
               'head_sha': self.sha, 'status': 'completed', 'conclusion': 'success', 'run_attempt': 1}
        jobs = [{'name': name, 'id': index, 'head_sha': self.sha, 'status': 'completed', 'run_attempt': 1,
                 'conclusion': 'success', 'labels': [label]}
                for index, (name, label) in enumerate((('linux', 'ubuntu-24.04'), ('macos', 'macos-latest')))]
        self.assertEqual(candidate_ci.validate(run, jobs, run['repository']['full_name'], self.sha)['ci_run_id'], '4321')
        for field, value in (('event', 'pull_request'), ('head_sha', self.base),
                             ('head_branch', 'other'), ('conclusion', 'failure'), ('status', 'in_progress')):
            with self.subTest(field=field), self.assertRaises(ValueError):
                candidate_ci.validate(dict(run, **{field: value}), jobs, run['repository']['full_name'], self.sha)
        for changed in (jobs[:1], jobs + jobs[:1],
                        [jobs[0], dict(jobs[1], conclusion='skipped')],
                        [jobs[0], dict(jobs[1], head_sha=self.base)],
                        [jobs[0], dict(jobs[1], labels=['self-hosted'])]):
            with self.subTest(jobs=changed), self.assertRaises(ValueError):
                candidate_ci.validate(run, changed, run['repository']['full_name'], self.sha)

    def test_selects_newest_green_main_commit_or_verifies_an_exact_pinned_ancestor(self):
        self.git('update-ref', 'refs/remotes/origin/main', self.sha)
        runs = [{'id': 1, 'head_sha': self.sha, 'run_attempt': 1}, {'id': 2, 'head_sha': self.base, 'run_attempt': 1}]
        def capture(repository, run_id, attempt, sha):
            if run_id == 1:
                raise ValueError('macOS was skipped')
            return {'source_sha': sha, 'ci_run_id': str(run_id)}
        with patch.object(candidate_ci, 'pages', return_value=iter(runs)), \
             patch.object(candidate_ci, 'capture', side_effect=capture):
            self.assertEqual(candidate_ci.select('repo', '', self.repo)['source_sha'], self.base)
        with patch.object(candidate_ci, 'pages', return_value=iter(runs)), \
             patch.object(candidate_ci, 'capture', side_effect=capture):
            self.assertEqual(candidate_ci.select('repo', self.base, self.repo)['ci_run_id'], '2')
        with self.assertRaises(ValueError):
            candidate_ci.select('repo', 'a' * 40, self.repo)
        self.git('commit', '--allow-empty', '-qm', 'new main after dispatch')
        later = self.git('rev-parse', 'HEAD')
        self.git('update-ref', 'refs/remotes/origin/main', later)
        self.git('checkout', '-q', '--detach', self.sha)
        with patch.object(candidate_ci, 'pages', return_value=iter([
                {'id': 3, 'head_sha': later, 'run_attempt': 1}, {'id': 2, 'head_sha': self.sha, 'run_attempt': 1}])), \
             patch.object(candidate_ci, 'capture', side_effect=lambda repository, run_id, attempt, sha: {'source_sha': sha}):
            self.assertEqual(candidate_ci.select('repo', '', self.repo)['source_sha'], self.sha)

    def test_ci_attempt_and_job_receipt_survives_later_reruns_and_rejects_substitution(self):
        repository = 'clickety-clacks/tightbeam'
        run = {'id': 4321, 'repository': {'full_name': repository}, 'run_attempt': 2,
               'path': '.github/workflows/ci.yml', 'event': 'push', 'head_branch': 'main',
               'head_sha': self.sha, 'status': 'completed', 'conclusion': 'success'}
        jobs = [{'name': 'linux', 'id': 202, 'run_attempt': 2, 'head_sha': self.sha,
                 'status': 'completed', 'conclusion': 'success', 'labels': ['ubuntu-24.04']},
                {'name': 'macos', 'id': 101, 'run_attempt': 1, 'head_sha': self.sha,
                 'status': 'completed', 'conclusion': 'success', 'labels': ['macos-latest']}]
        def api(path):
            if path.endswith('/attempts/2'):
                return run
            if path.endswith('/attempts/3'):
                return dict(run, run_attempt=3, conclusion='failure')
            raise AssertionError('must not query mutable current run: ' + path)
        def pages(path, field):
            if path.endswith('/attempts/3/jobs'):
                return iter([])
            if path.endswith('/attempts/2/jobs'):
                return iter(jobs[:1])
            if path.endswith('/attempts/1/jobs'):
                return iter(jobs[1:])
            raise AssertionError('must not query latest jobs: ' + path)
        with patch.object(candidate_ci, 'api', side_effect=api), \
             patch.object(candidate_ci, 'pages', side_effect=pages):
            receipt = candidate_ci.capture(repository, 4321, 2, self.sha)
            self.assertEqual(receipt['ci_run_attempt'], '2')
            self.assertEqual(receipt['jobs'], [{'name': 'linux', 'job_id': 202, 'attempt': '2'},
                                                {'name': 'macos', 'job_id': 101, 'attempt': '1'}])
            self.assertEqual(candidate_ci.verify(repository, receipt, self.sha), receipt)
            for changed in (dict(receipt, ci_run_attempt='3'),
                            dict(receipt, jobs=[dict(receipt['jobs'][0], job_id=999), receipt['jobs'][1]])):
                with self.assertRaises(ValueError):
                    candidate_ci.verify(repository, changed, self.sha)
            jobs[0]['id'] = 999
            with self.assertRaises(ValueError):
                candidate_ci.verify(repository, receipt, self.sha)

    def test_retry_and_publication_reject_real_jobs_outside_the_effective_attempt(self):
        repository = 'clickety-clacks/tightbeam'
        run = {'id': 4321, 'repository': {'full_name': repository}, 'run_attempt': 2,
               'path': '.github/workflows/ci.yml', 'event': 'push', 'head_branch': 'main',
               'head_sha': self.sha, 'status': 'completed', 'conclusion': 'success'}
        def job(name, job_id, attempt):
            return {'name': name, 'id': job_id, 'run_attempt': attempt, 'head_sha': self.sha,
                    'status': 'completed', 'conclusion': 'success', 'labels': ['hosted']}
        # Attempt 2 reruns Linux only. Its effective macOS job carries forward
        # from attempt 1; the earlier Linux job and both later jobs are real,
        # successful records but are not evidence for the pinned attempt.
        records = {1: [job('linux', 102, 1), job('macos', 101, 1)],
                   2: [job('linux', 202, 2)],
                   3: [job('linux', 302, 3), job('macos', 301, 3)]}
        def api(path):
            self.assertTrue(path.endswith('/attempts/2'), path)
            return run
        def pages(path, field):
            if path.endswith('/12345/artifacts'):
                return iter([{'name': 'candidate-ci-selection', 'id': 55, 'expired': False}])
            number = int(re.search(r'/attempts/(\d+)/jobs$', path)[1])
            return iter(records[number])
        output = self.root / 'verified-selection.json'
        archived = self.root / 'archived-selection.json'
        with patch.object(candidate_ci, 'api', side_effect=api), \
             patch.object(candidate_ci, 'pages', side_effect=pages):
            receipt = candidate_ci.capture(repository, 4321, 2, self.sha)
            self.assertEqual(receipt['jobs'], [{'name': 'linux', 'job_id': 202, 'attempt': '2'},
                                               {'name': 'macos', 'job_id': 101, 'attempt': '1'}])
            cases = [(receipt, True)]
            for index, replacement in ((0, {'name': 'linux', 'job_id': 102, 'attempt': '1'}),
                                       (0, {'name': 'linux', 'job_id': 302, 'attempt': '3'}),
                                       (1, {'name': 'macos', 'job_id': 301, 'attempt': '3'})):
                changed = json.loads(json.dumps(receipt))
                changed['jobs'][index] = replacement
                cases.append((changed, False))
            for selected, accepted in cases:
                raw = canonical(selected)
                archived.write_bytes(raw)
                archive = io.BytesIO()
                with ZipFile(archive, 'w') as contents:
                    contents.writestr('ci-run.json', raw)
                for command in ('select', 'verify'):
                    with self.subTest(command=command, jobs=selected['jobs']):
                        argv = ['verify_candidate_ci.py', command, '--repository', repository,
                                '--sha', self.sha, '--receipt', str(archived), '--output', str(output)]
                        with patch.dict(os.environ, {'GITHUB_RUN_ATTEMPT': '2', 'GITHUB_RUN_ID': '12345'}, clear=True), \
                             patch.object(sys, 'argv', argv), \
                             patch.object(candidate_ci.subprocess, 'check_output', return_value=archive.getvalue()):
                            if accepted:
                                candidate_ci.main()
                                self.assertEqual(output.read_bytes(), raw)
                                output.unlink()
                            else:
                                with self.assertRaisesRegex(ValueError, 'effective jobs'):
                                    candidate_ci.main()
                                self.assertFalse(output.exists())

    def test_retries_reuse_complete_selection_verbatim_even_with_explicit_source_or_fail(self):
        receipt = {'schema': 'tightbeam-candidate-ci/v1', 'repository': 'repo',
                   'source_sha': self.sha, 'ci_run_id': '4321', 'ci_run_attempt': '2',
                   'jobs': [{'name': 'linux', 'job_id': 202, 'attempt': '2'},
                            {'name': 'macos', 'job_id': 101, 'attempt': '1'}]}
        raw = canonical(receipt)
        archive = io.BytesIO()
        with ZipFile(archive, 'w') as contents:
            contents.writestr('ci-run.json', raw)
        output = self.root / 'restored.json'
        for source in ('', self.sha):
            argv = ['verify_candidate_ci.py', 'select', '--repository', 'repo', '--sha', source,
                    '--output', str(output)]
            with patch.dict(os.environ, {'GITHUB_RUN_ATTEMPT': '2', 'GITHUB_RUN_ID': '12345'}, clear=True), \
                 patch.object(sys, 'argv', argv), \
                 patch.object(candidate_ci, 'select', side_effect=AssertionError('must not reselect')), \
                 patch.object(candidate_ci, 'verify', return_value=receipt) as verify, \
                 patch.object(candidate_ci.subprocess, 'check_output', return_value=archive.getvalue()), \
                 patch.object(candidate_ci, 'pages', return_value=iter([
                     {'name': 'candidate-ci-selection', 'id': 55, 'expired': False}])):
                candidate_ci.main()
                self.assertEqual(output.read_bytes(), raw)
                verify.assert_called_once_with('repo', receipt, self.sha)
            output.unlink()
            for artifacts in ([], [{'name': 'candidate-ci-selection', 'id': 55, 'expired': True}]):
                with patch.dict(os.environ, {'GITHUB_RUN_ATTEMPT': '2', 'GITHUB_RUN_ID': '12345'}, clear=True), \
                     patch.object(sys, 'argv', argv), \
                     patch.object(candidate_ci, 'select', side_effect=AssertionError('must not reselect')), \
                     patch.object(candidate_ci, 'pages', return_value=iter(artifacts)), \
                     self.assertRaisesRegex(ValueError, 'selection is unavailable'):
                    candidate_ci.main()
                self.assertFalse(output.exists())
            with patch.dict(os.environ, {'GITHUB_RUN_ATTEMPT': '2', 'GITHUB_RUN_ID': '12345'}, clear=True), \
                 patch.object(sys, 'argv', argv), \
                 patch.object(candidate_ci, 'select', side_effect=AssertionError('must not reselect')), \
                 patch.object(candidate_ci, 'pages', return_value=iter([
                     {'name': 'candidate-ci-selection', 'id': 55, 'expired': False}])), \
                 patch.object(candidate_ci.subprocess, 'check_output', side_effect=subprocess.CalledProcessError(1, ['gh'])), \
                 self.assertRaisesRegex(ValueError, 'selection is unavailable'):
                candidate_ci.main()
            self.assertFalse(output.exists())

    def test_ci_reuse_and_full_fallback_package_dependencies(self):
        from exact_head_ci_test import evaluate
        workflow = (ROOT / '.github/workflows/release-candidate.yml').read_text()
        metadata = workflow.split('\n  metadata:\n', 1)[1]
        source = re.search(r'^      CANDIDATE_SHA: \$\{\{ (.*) \}\}$', metadata, re.M)[1]
        for event, requested, expected in (('workflow_dispatch', '', ''),
                                          ('workflow_dispatch', self.base, self.base),
                                          ('push', '', self.sha)):
            self.assertEqual(evaluate(source, {'github.event_name': event, 'github.sha': self.sha,
                                               'inputs.candidate_sha': requested}), expected)
        for job, dependency in (('package', 'test'), ('package-darwin', 'test-darwin')):
            body = re.split(r'^  [a-z][\w-]*:\n', workflow.split('\n  ' + job + ':\n', 1)[1],
                            maxsplit=1, flags=re.M)[0]
            expression = re.search(r'if: \$\{\{ (.*) \}\}', body)[1].replace('!cancelled()', 'true')
            results = ('success', 'failure', 'skipped')
            builder_results = results if job == 'package' else (None,)
            for mode in ('ci', 'full'):
                for result in results:
                    for builder_result in builder_results:
                        with self.subTest(job=job, mode=mode, test=result, builder=builder_result):
                            context = {
                                'true': True, 'needs.metadata.result': 'success',
                                'needs.metadata.outputs.candidate_branch': 'main',
                                'needs.metadata.outputs.test_mode': mode,
                                f'needs.{dependency}.result': result,
                            }
                            if builder_result is not None:
                                context['needs.linux-package-bookworm.result'] = builder_result
                            expected = (mode == 'ci' or result == 'success') and builder_result in (None, 'success')
                            self.assertEqual(evaluate(expression, context), expected)

    def test_distinct_workflow_and_source_checkouts_through_soak_and_publication_staging(self):
        # Source S has actual, unmodified tools from before CI reuse. W adds
        # the new interfaces. No updated schema reader is copied into S.
        legacy = '1ab0ab082690fac7571b42055033241f818589f2'
        archive = subprocess.check_output(['git', 'archive', legacy, 'scripts', 'packaging/release-install'], cwd=ROOT)
        subprocess.run(['tar', '-x', '-C', str(self.repo)], input=archive, check=True)
        self.git('add', '.')
        self.git('commit', '--amend', '--no-edit', '-q')
        self.sha = self.git('rev-parse', 'HEAD')
        for directory in ('scripts', 'packaging/release-install'):
            target = self.repo / directory
            shutil.copytree(ROOT / directory, target, dirs_exist_ok=True, ignore=shutil.ignore_patterns('__pycache__'))
        self.git('add', '.')
        self.git('commit', '-qam', 'later workflow')
        self.workflow_sha = self.git('rev-parse', 'HEAD')
        workflow_checkout = self.root / 'workflow'
        source_checkout = self.root / 'candidate-source'
        self.command('git', 'clone', '-q', str(self.repo), str(workflow_checkout))
        self.command('git', 'clone', '-q', str(self.repo), str(source_checkout))
        self.repo = source_checkout
        self.git('checkout', '-q', '--detach', self.sha)
        self.tools = self.repo
        self.assertNotEqual((workflow_checkout / MANIFEST.relative_to(ROOT)).read_bytes(),
                            (self.tools / MANIFEST.relative_to(ROOT)).read_bytes())
        self.assertFalse((self.repo / 'scripts/verify_candidate_ci.py').exists())
        self.assertEqual((self.repo / MANIFEST.relative_to(ROOT)).read_bytes(),
                         subprocess.check_output(['git', 'show', legacy + ':' + MANIFEST.relative_to(ROOT).as_posix()], cwd=ROOT))
        candidate = json.loads(self.input.read_bytes())
        candidate.update(source_sha=self.sha, reviewed_feature_shas=[self.sha])
        self.input.write_bytes(canonical(candidate))
        self.package(LINUX)
        self.package(DARWIN)
        self.ci_run_id = '4321'
        self.assertIn('unrecognized arguments: --ci-run-id', self.create(success=False))
        old_metadata = subprocess.run(['sh', 'scripts/release_candidate.sh', '--check', 'main', self.base, self.sha],
                                      cwd=self.repo, capture_output=True, text=True)
        self.assertNotEqual(old_metadata.returncode, 0)
        self.assertIn('not the fetched main tip', old_metadata.stderr)
        run = {'id': 4321, 'repository': {'full_name': 'clickety-clacks/tightbeam'},
               'path': '.github/workflows/ci.yml', 'event': 'push', 'head_branch': 'main',
               'head_sha': self.sha, 'status': 'completed', 'conclusion': 'success', 'run_attempt': 1}
        jobs = [{'name': name, 'id': index, 'head_sha': self.sha, 'status': 'completed', 'run_attempt': 1,
                 'conclusion': 'success', 'labels': [label]}
                for index, (name, label) in enumerate((('linux', 'ubuntu-24.04'), ('macos', 'macos-latest')))]
        api = {'runs': {'workflow_runs': [run]}, 'ci': run, 'latest': dict(run), 'jobs': {'jobs': jobs},
               'rc': {'id': 12345, 'event': 'workflow_dispatch', 'head_branch': 'main',
                      'head_sha': self.workflow_sha, 'status': 'completed', 'conclusion': 'success', 'workflow_id': 77}}
        api_path = self.root / 'api.json'
        api_path.write_text(json.dumps(api))
        tools = self.root / 'bin'
        tools.mkdir()
        gh = tools / 'gh'
        gh.write_text(f'#!{sys.executable}\n' + '''import json,os,sys
from pathlib import Path
data=json.loads(Path(os.environ['CI_TEST_API']).read_text())
path=sys.argv[2].split('?',1)[0]
with Path(os.environ['CI_TEST_API']+'.requests').open('a') as log: print(sys.argv[2], file=log)
if '/workflows/77' in path:
 print('.github/workflows/release-candidate.yml')
else:
 key=('runs' if '/workflows/ci.yml/runs' in path else 'jobs' if path.endswith('/attempts/1/jobs')
      else 'rc' if path.endswith('/12345') else 'ci' if path.endswith('/attempts/1')
      else 'latest' if path.endswith('/runs/4321') else None)
 if key is None: raise SystemExit('unexpected API request: '+path)
 print(json.dumps(data[key]))
''')
        gh.chmod(0o755)
        env = dict(os.environ, PATH=str(tools) + os.pathsep + os.environ['PATH'],
                   CI_TEST_API=str(api_path), RUNNER_TEMP=str(self.root),
                   GITHUB_REPOSITORY='clickety-clacks/tightbeam', GITHUB_RUN_ID='12345',
                   GITHUB_RUN_ATTEMPT='1', GITHUB_WORKSPACE=str(self.repo),
                   GITHUB_SHA=self.workflow_sha, GITHUB_WORKFLOW_SHA=self.workflow_sha,
                   GITHUB_REF='refs/heads/main', GITHUB_REF_NAME='main', GITHUB_REF_TYPE='branch',
                   GITHUB_EVENT_NAME='workflow_dispatch', GITHUB_SERVER_URL='https://github.com',
                   GITHUB_WORKFLOW_REF='clickety-clacks/tightbeam/.github/workflows/release-candidate.yml@refs/heads/main',
                   GITHUB_OUTPUT=str(self.root / 'outputs'), GITHUB_ENV=str(self.root / 'env'),
                   GITHUB_STEP_SUMMARY=str(self.root / 'summary'), CANDIDATE_BRANCH='main',
                   CANDIDATE_REF='refs/heads/main', CANDIDATE_SHA='', TEST_MODE='ci',
                   DARWIN_TEST_RUNNER='hosted', CI_RUN_ID=self.ci_run_id, MANUAL_BRANCH='false',
                   WORKFLOW_SHA=self.workflow_sha)
        def shell(filename, step, success=True, cwd=None):
            result = subprocess.run(['bash', '-eo', 'pipefail', '-c', workflow_script(filename, step)],
                                    cwd=cwd or self.repo, env=env, capture_output=True, text=True)
            if success:
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            else:
                self.assertNotEqual(result.returncode, 0, step)
            if Path(env['GITHUB_ENV']).exists():
                env.update(line.split('=', 1) for line in Path(env['GITHUB_ENV']).read_text().splitlines())
            return result
        shell('release-candidate.yml', 'Extract executed workflow release tooling', cwd=workflow_checkout)
        self.tools = self.root / 'release-tooling'
        shell('release-candidate.yml', 'Select and verify the exact main CI evidence', cwd=workflow_checkout)
        env['CANDIDATE_SHA'] = self.sha
        shell('release-candidate.yml', 'Verify the exact candidate branch and emit canonical input')
        shutil.copytree(self.evidence, self.repo / 'evidence')
        self.evidence = self.repo / 'evidence'
        self.input = self.evidence / 'candidate-input.json'
        self.proof = self.evidence / 'release-candidate-manifest.json'
        self.stage = self.repo / 'candidate-stage'
        shutil.copyfile(self.root / 'ci-run.json', self.evidence / 'ci-run.json')
        for platform in (LINUX, 'all'):
            env['PROOF_PLATFORM'] = platform
            shell('release-candidate.yml', 'Create and verify the complete proof manifest')
            self.verify(platform)
            # The old source reader genuinely lacks this schema. W's tooling
            # handles it while every Git/package identity remains bound to S.
            self.tools = self.repo
            self.verify(platform, success=False)
            self.tools = self.root / 'release-tooling'
            shell('release-candidate.yml', 'Create the selector-ready staging payload')
            self.staging('verify', platform)
            output, _ = self.render_install('candidate-soak' if platform == LINUX else 'release-install')
            self.launcher_proof_check(output, verify_hash=True)
            proof = json.loads(self.proof.read_bytes())
            self.assertEqual((proof['source_sha'], proof['workflow_sha'], proof['ci_run_id'], proof['run_id']),
                             (self.sha, self.workflow_sha, '4321', '12345'))
            self.assertEqual(proof['ci_run_attempt'], '1')
            self.assertEqual(proof['ci_jobs'], [{'name': 'linux', 'job_id': 0, 'attempt': '1'},
                                               {'name': 'macos', 'job_id': 1, 'attempt': '1'}])
            original_proof = self.proof.read_bytes()
            for key, value in (('ci_run_attempt', '2'),
                               ('ci_jobs', [dict(proof['ci_jobs'][0], job_id=999), proof['ci_jobs'][1]])):
                self.proof.write_bytes(canonical(dict(proof, **{key: value})))
                self.verify(platform, success=False)
                self.staging('verify', platform, success=False)
                (output / 'release-candidate-manifest.json').write_bytes(self.proof.read_bytes())
                self.launcher_proof_check(output, success=False, verify_hash=True)
            self.proof.write_bytes(original_proof)
            (output / 'release-candidate-manifest.json').write_bytes(original_proof)
            # A receipt or expected identity from another commit/run must fail.
            receipt = self.evidence / 'ci-run.json'
            original = receipt.read_bytes()
            receipt.write_bytes(canonical(dict(json.loads(original), source_sha=self.base)))
            self.verify(platform, success=False)
            receipt.write_bytes(original)
            staged_proof = output / 'release-candidate-manifest.json'
            saved = staged_proof.read_bytes()
            for key, value in (('source_sha', self.base), ('workflow_sha', self.base),
                               ('ci_run_id', '54321'), ('run_id', '54321')):
                staged_proof.write_bytes(canonical(dict(proof, **{key: value})))
                self.launcher_proof_check(output, success=False)
            staged_proof.write_bytes(saved)
            if platform == LINUX:
                self.render_install('release-install', success=False)
                shutil.rmtree(self.stage)
        self.evidence.rename(self.repo / 'candidate-evidence')
        self.evidence = self.repo / 'candidate-evidence'
        self.proof = self.evidence / 'release-candidate-manifest.json'
        self.input = self.evidence / 'candidate-input.json'
        env.update(CANDIDATE_RUN_ID='12345', RELEASE_TAG='v1.0.0+2')
        # A later failed CI rerun and a new green run must neither replace nor
        # invalidate the successful attempt and job IDs already in the proof.
        api['latest'] = dict(run, run_attempt=2, conclusion='failure')
        api['runs'] = {'workflow_runs': [dict(run, id=9876)]}
        api_path.write_text(json.dumps(api))
        shell('publish-release.yml', 'Extract executed workflow release tooling')
        shell('publish-release.yml', 'Verify successful candidate workflow run')
        shell('publish-release.yml', 'Verify candidate proof and package checksums')
        shell('publish-release.yml', 'Verify selector-ready candidate staging artifact')
        requested = Path(str(api_path) + '.requests').read_text()
        self.assertNotIn('filter=latest', requested)
        self.assertNotIn('/runs/4321\n', requested)
        # Execute the publisher's actual release-provenance construction with
        # the same package/proof bytes that were staged and soaked.
        release_dir = self.root / 'release'
        release_dir.mkdir()
        for path in self.stage.glob('*.tgz'):
            shutil.copyfile(path, release_dir / path.name)
        shutil.copyfile(self.proof, release_dir / self.proof.name)
        (release_dir / 'known-models-v1.json').write_text('{"version": 1}\n')
        env.update(release_dir=str(release_dir), INSTALL_APPROVED_SHA=self.sha,
                   SOAK_OUTCOME='healthy', SOAKED_SHA=self.sha,
                   darwin=next(release_dir.glob('*darwin*')).name,
                   linux=next(release_dir.glob('*linux*')).name)
        script = workflow_script('publish-release.yml', 'Prepare release from the verified candidate bytes')
        script = script[script.index('(\n  cd "$release_dir"'):]
        result = subprocess.run(['bash', '-euo', 'pipefail', '-c', script], cwd=self.repo,
                                env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        published = json.loads((release_dir / 'release-provenance.json').read_text())
        self.assertEqual(published['candidate']['ci_run_id'], '4321')
        self.assertEqual(published['candidate']['workflow_sha'], self.workflow_sha)
        stage = self.stage
        self.stage = release_dir
        shutil.rmtree(self.root / 'release-install')
        output, _ = self.render_install('release-install')
        self.launcher_proof_check(output)
        self.assertEqual((release_dir / env['linux']).read_bytes(), (stage / env['linux']).read_bytes())
        self.stage = stage
        api['rc']['head_sha'] = self.base
        api_path.write_text(json.dumps(api))
        shell('publish-release.yml', 'Verify successful candidate workflow run')
        shell('publish-release.yml', 'Verify candidate proof and package checksums', success=False)
        env['CANDIDATE_WORKFLOW_SHA'] = self.workflow_sha
        api['ci']['head_sha'] = self.base
        api_path.write_text(json.dumps(api))
        shell('publish-release.yml', 'Verify candidate proof and package checksums', success=False)
        # Removing CI evidence cannot turn a distinct-SHA candidate into the
        # legacy exact-head full-test fallback.
        self.ci_run_id = ''
        self.create('all')
        self.staging('verify', 'all', success=False)


if __name__ == '__main__':
    unittest.main()
