"""Deterministic contract checks for exact-candidate CI (stdlib only)."""
import ast
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


WORKFLOW = Path(__file__).resolve().parents[1] / '.github/workflows/ci.yml'


def equal(left, right):
    # Actions ignores case when comparing strings. Keep returned operands
    # unchanged: AND/OR routing returns runner labels, not folded strings.
    if isinstance(left, str) and isinstance(right, str):
        return left.casefold() == right.casefold()
    return left == right


class ActionsComparisons(ast.NodeTransformer):
    def visit_Compare(self, node):
        self.generic_visit(node)
        if len(node.ops) != 1 or not isinstance(node.ops[0], (ast.Eq, ast.NotEq)):
            raise ValueError('unsupported comparison')
        comparison = ast.Call(func=ast.Name(id='_equal', ctx=ast.Load()),
                              args=[node.left, node.comparators[0]], keywords=[])
        if isinstance(node.ops[0], ast.NotEq):
            return ast.UnaryOp(op=ast.Not(), operand=comparison)
        return comparison


def evaluate(expression, context):
    """Evaluate the small GitHub expression subset this workflow uses."""
    token_pattern = re.compile(
        r"\s*(&&|\|\||!=|==|[(),]|'[^']*'|startsWith|[A-Za-z_][\w.-]*)")
    tokens = []
    position = 0
    for match in token_pattern.finditer(expression):
        if expression[position:match.start()].strip():
            raise ValueError('unsupported expression: ' + expression)
        tokens.append(match.group(1))
        position = match.end()
    if expression[position:].strip():
        raise ValueError('unsupported expression: ' + expression)
    words = {'&&': ' and ', '||': ' or ', '!=': ' != ', '==': ' == ',
             '(': '(', ')': ')', ',': ',', 'startsWith': '_starts',
             'format': '_format', 'fromJSON': '_json'}
    code = ''.join(
        words.get(token) or (repr(token[1:-1]) if token.startswith("'")
                             else repr(context[token]))
        for token in tokens)
    tree = ast.fix_missing_locations(ActionsComparisons().visit(ast.parse(code, mode='eval')))
    return eval(compile(tree, '<actions-expression>', 'eval'), {
                       '__builtins__': {}, '_equal': equal,
                       '_starts': lambda s, p: s.startswith(p),
                       '_format': lambda f, *a: f.format(*a), '_json': json.loads})


class ExactHeadCI(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.text = WORKFLOW.read_text()
        cls.jobs = dict(re.findall(
            r'^  (test|release|pr-mac-scope|pr-mac-smoke):\n(.*?)(?=^  [\w-]+:\n|\Z)',
            cls.text, re.M | re.S))

    def test_pull_request_checks_its_merge_and_other_events_keep_their_source(self):
        source = re.search(r'CI_SOURCE_SHA: \$\{\{ (.*?) \}\}', self.text).group(1)
        for event, expected in [('pull_request', 'b' * 40), ('push', 'b' * 40),
                                ('merge_group', 'b' * 40), ('workflow_dispatch', 'c' * 40)]:
            context = {'github.event_name': event, 'github.sha': 'b' * 40,
                       'github.event.pull_request.head.sha': 'a' * 40,
                       'inputs.candidate_sha': 'c' * 40}
            self.assertEqual(evaluate(source, context), expected, event)

    def test_sha_validation_executes_and_rejects_invalid_values(self):
        for name in ('test', 'release'):
            guard = re.search(
                r'run: \|\n          (\[\[.*?\]\] \|\| exit 1)', self.jobs[name]).group(1)
            for value, expected in [('a' * 40, 0), ('', 1), ('a' * 39, 1),
                                    ('a' * 41, 1), ('A' * 40, 1), ('main', 1),
                                    ('a' * 40 + '\n', 1), ('$(false)', 1)]:
                with tempfile.TemporaryDirectory(prefix='exact-head-ci-') as base:
                    result = subprocess.run(
                        ['bash', '-c', guard], cwd=base,
                        env={**os.environ, 'CI_SOURCE_SHA': value})
                self.assertEqual(result.returncode, expected, (name, value))

    def test_checkout_guard_rejects_mismatch(self):
        for name in ('test', 'release'):
            job = self.jobs[name]
            checkout = re.search(r'^      - uses: actions/checkout@\S+\n(?:        .*\n)*', job, re.M)
            self.assertRegex(checkout.group(), r'(?m)^          ref: \$\{\{ env\.CI_SOURCE_SHA \}\}$')
            verification = re.search(r'^        run: (test .*CI_SOURCE_SHA")$', job, re.M)
            self.assertLess(checkout.start(), verification.start(), name)
            # The fixture check reads the checkout before the first Python test.
            # Release tag verification likewise consumes the checkout before assembly.
            first_source_use = re.search(
                r'^[^#\n]*(?:\b(?:test|scripts|packaging)/|run: (?:cargo|mix) |uses: \./)', job, re.M)
            self.assertLess(verification.start(), first_source_use.start(), name)
            guard = verification.group(1)
            for actual, expected in [('a' * 40, 0), ('b' * 40, 1)]:
                with tempfile.TemporaryDirectory(prefix='exact-checkout-') as base:
                    result = subprocess.run(
                        ['bash', '-c',
                         'git() { printf "%s" "$ACTUAL_SHA"; }; ' + guard],
                        cwd=base,
                        env={**os.environ, 'CI_SOURCE_SHA': 'a' * 40, 'ACTUAL_SHA': actual})
                self.assertEqual(result.returncode, expected)

    def test_manual_tag_verification_cannot_publish_or_get_write_permission(self):
        release = self.jobs['release']
        publish = (WORKFLOW.parent / 'publish-release.yml').read_text()
        self.assertIn(
            "if: github.event_name != 'workflow_dispatch' && startsWith(github.ref, 'refs/tags/v')",
            release)
        self.assertIn(
            'run: sh scripts/validate_release_tag.sh "$GITHUB_REF_NAME" "$GITHUB_SHA"',
            release)
        self.assertNotIn('publish-release:', self.text)
        self.assertNotIn('Create the GitHub Release', self.text)
        self.assertIn('workflow_dispatch:', publish)
        self.assertIn('contents: write', publish)
        self.assertIn('actions: read', publish)
        self.assertIn('run-id: ${{ inputs.candidate_run_id }}', publish)
        self.assertIn('install_approved_sha:', publish)
        self.assertIn('soak_outcome:', publish)
        self.assertIn('sha256sum --check SHA256SUMS', publish)
        self.assertIn('release-candidate-proof-${{ inputs.candidate_sha }}', publish)
        self.assertIn('contents: read', self.text)
        self.assertNotIn('contents: write', self.jobs['test'])
        self.assertNotIn('contents: write', release)


    def test_merge_group_tests_group_head_under_required_names(self):
        self.assertRegex(self.text, r'(?m)^  merge_group:$')
        source = re.search(r'CI_SOURCE_SHA: \$\{\{ (.*?) \}\}', self.text).group(1)
        context = {'github.event_name': 'merge_group', 'github.sha': 'c' * 40,
                   'github.event.pull_request.head.sha': '',
                   'github.ref': 'refs/heads/gh-readonly-queue/0.1.9/pr-12-' + 'a' * 40,
                   'inputs.candidate_sha': ''}
        self.assertEqual(evaluate(source, context), 'c' * 40)
        test_job = self.jobs['test']
        self.assertIn('    name: ${{ matrix.name }}', test_job)
        selection = re.search(r'(?m)^        name: \$\{\{ (.*) \}\}$', test_job).group(1)
        self.assertEqual(evaluate(selection, context), ['linux', 'macos'])
        self.assertEqual(evaluate(selection, {'github.event_name': 'pull_request'}), ['linux'])
        condition = re.search(r'(?m)^    if: (.*)$', test_job).group(1)
        for event in ('merge_group', 'pull_request', 'push'):
            for mode in ('', 'off', 'on'):
                self.assertTrue(evaluate(condition, {
                    'github.event_name': event, 'inputs.docs_validation': mode}))

    def test_docs_dispatch_is_hosted_read_only_and_subject_bound(self):
        job = self.text.split('\n  docs-validation:\n', 1)[1]
        condition = re.search(r'(?m)^    if: (.*)$', job).group(1)
        full_matrix = re.search(r'(?m)^    if: (.*)$', self.jobs['test']).group(1)
        for event in ('push', 'pull_request', 'merge_group', 'workflow_dispatch'):
            for mode in ('', 'off', 'on'):
                context = {'github.event_name': event, 'inputs.docs_validation': mode}
                docs_only = event == 'workflow_dispatch' and mode == 'on'
                self.assertEqual(evaluate(condition, context), docs_only)
                self.assertEqual(evaluate(full_matrix, context), not docs_only)
        self.assertIn('runs-on: ${{ matrix.os }}', job)
        self.assertIn('os: [ubuntu-latest, macos-latest]', job)
        self.assertNotIn('self-hosted', job)
        self.assertIn('permissions:\n      contents: read', job)
        self.assertNotIn('contents: write', job)
        self.assertIn('persist-credentials: false', job)
        self.assertIn('test "$DISPATCH_SHA" = "$CI_SOURCE_SHA"', job)
        self.assertIn('test "$(git rev-parse HEAD^{tree})" = "$EXPECTED_TREE"', job)
        self.assertIn('EXPECTED_BASE: ${{ inputs.candidate_base_sha }}', job)
        self.assertIn('[[ "$EXPECTED_BASE" =~ ^[0-9a-f]{40}$ ]] || exit 1', job)
        self.assertIn('git cat-file -e "$EXPECTED_BASE^{commit}"', job)
        self.assertIn('test "$(git merge-base HEAD "$EXPECTED_BASE")" = "$EXPECTED_BASE"', job)
        self.assertIn('git diff --exit-code "$EXPECTED_BASE" HEAD -- priv', job)
        self.assertNotIn('git rev-parse HEAD^)', job)
        self.assertIn('python3 scripts/verify_shipped_privacy.py', job)
        self.assertIn('sh packaging/assemble.sh', job)
        self.assertIn('mix run --no-start scripts/docs_composition_52.exs', job)
        self.assertIn('if: always() && steps.evidence.outputs.path', job)

    def test_merge_group_never_packages_or_publishes(self):
        queue_ref = 'refs/heads/gh-readonly-queue/0.1.9/pr-12-' + 'a' * 40
        push = re.search(r'^  push:\n(?:    .*\n)+', self.text, re.M).group()
        for key, pattern in (('branches', 'main'), ('branches', '0.1.*'), ('tags', 'v*.*.*')):
            entries = re.search(rf'^    {key}: \[([^\]]*)\]$', push, re.M).group(1)
            self.assertIn(pattern, [entry.strip().strip("'\"") for entry in entries.split(',')])
        release = self.jobs['release']
        self.assertRegex(release, r'(?m)^    needs: test$')
        condition = re.search(r'(?m)^    if: (.*)$', release).group(1)
        # Packaging refuses the event itself, whatever ref it carries.
        for ref in (queue_ref, 'refs/heads/0.1.9', 'refs/tags/v0.1.9'):
            self.assertFalse(evaluate(condition, {
                'github.event_name': 'merge_group', 'github.ref': ref}), ref)
        for ref in ('refs/heads/0.1.9', 'refs/tags/v0.1.9'):
            self.assertTrue(evaluate(condition, {'github.event_name': 'push', 'github.ref': ref}), ref)
        publish = (WORKFLOW.parent / 'publish-release.yml').read_text()
        self.assertIn('workflow_dispatch:', publish)
        self.assertNotIn('merge_group:', publish)
        self.assertNotIn('on:\n  push:', publish)

    def test_release_stamps_archive_and_updates_journey_package_name(self):
        step = self.jobs['release'].split('      - name: Stamp provenance\n', 1)[1]
        script = step.split('        run: |\n', 1)[1].split('\n      - ', 1)[0]
        source_sha = '0123456789abcdef' * 2 + '01234567'
        archive_name = 'tightbeam-0.1.18-linux-x86_64.tgz'
        stamped_name = 'tightbeam-0.1.18-linux-x86_64-0123456.tgz'
        with tempfile.TemporaryDirectory() as directory:
            package_dir = Path(directory) / '_build/npm'
            marker = package_dir / 'e2e/package-name'
            marker.parent.mkdir(parents=True)
            archive = package_dir / archive_name
            archive.write_bytes(b'package contents')
            marker.write_text(archive_name + '\n')

            subprocess.run(['bash', '-e', '-c', script], check=True, cwd=directory,
                           env={**os.environ, 'CI_SOURCE_SHA': source_sha})

            self.assertFalse(archive.exists())
            self.assertEqual((package_dir / stamped_name).read_bytes(), b'package contents')
            self.assertEqual(marker.read_text(), stamped_name + '\n')

    def test_release_stamps_archive_without_journey_package_name(self):
        step = self.jobs['release'].split('      - name: Stamp provenance\n', 1)[1]
        script = step.split('        run: |\n', 1)[1].split('\n      - ', 1)[0]
        source_sha = 'fedcba9876543210' * 2 + 'fedcba98'
        archive_name = 'tightbeam-0.1.18-darwin-aarch64.tgz'
        stamped_name = 'tightbeam-0.1.18-darwin-aarch64-fedcba9.tgz'
        with tempfile.TemporaryDirectory() as directory:
            package_dir = Path(directory) / '_build/npm'
            package_dir.mkdir(parents=True)
            archive = package_dir / archive_name
            archive.write_bytes(b'other package contents')

            subprocess.run(['bash', '-e', '-c', script], check=True, cwd=directory,
                           env={**os.environ, 'CI_SOURCE_SHA': source_sha})

            self.assertFalse(archive.exists())
            self.assertEqual((package_dir / stamped_name).read_bytes(), b'other package contents')
            self.assertEqual(sorted(p.name for p in package_dir.iterdir()), [stamped_name])


    def test_full_linux_and_non_pr_mac_suites_cannot_be_skipped_by_path(self):
        # Path classification only controls PR macOS smoke.
        self.assertNotIn('FULL_SUITE', self.text)
        job = self.jobs['test']
        steps = job.split('\n      - ')
        for command in ('run: cargo build --release', 'run: scripts/verify_mix.sh',
                        'run: cargo test'):
            matching = [step for step in steps if command in step]
            self.assertEqual(len(matching), 1, command)
            self.assertNotRegex(matching[0], r'(?m)^        if:', command)
        condition = re.search(r'(?m)^    if: (.*)$', job).group(1)
        for event in ('pull_request', 'merge_group', 'push', 'workflow_dispatch'):
            self.assertTrue(evaluate(condition, {
                'github.event_name': event, 'inputs.docs_validation': 'off'}), event)

    def test_runner_routing_by_event_ref_and_platform(self):
        # Evaluate the actual workflow expression: only macOS pushes and
        # manual main suites use the existing self-hosted pool. The main-ref
        # comparison follows Actions' case-insensitive string equality.
        job = self.jobs['test']
        routing = re.search(r'(?m)^    runs-on: \$\{\{ (.*) \}\}$', job).group(1)
        self.assertIn('runs-on: macos-latest', self.jobs['pr-mac-smoke'])
        self.assertIn('runs-on: ubuntu-24.04', self.jobs['pr-mac-scope'])
        refs = ('refs/heads/main', 'refs/heads/Main', 'refs/heads/MAIN',
                'refs/heads/main-fix', 'refs/heads/0.1.16',
                'refs/tags/v0.1.16', 'refs/pull/12/merge',
                'refs/heads/gh-readonly-queue/main/pr-12-' + 'a' * 40)
        for platform, hosted in (('linux', 'ubuntu-24.04'), ('macos', 'macos-latest')):
            for event in ('push', 'workflow_dispatch', 'pull_request', 'merge_group'):
                for ref in refs:
                    # Fork and same-repository PRs must both stay hosted.
                    for fork in (False, True) if event == 'pull_request' else (False,):
                        with self.subTest(platform=platform, event=event, ref=ref, fork=fork):
                            expected = hosted
                            if platform == 'macos' and (
                                    (event == 'push' and ref.casefold() != 'refs/heads/main') or
                                    (event == 'workflow_dispatch' and
                                     ref.casefold() == 'refs/heads/main')):
                                expected = ['self-hosted', 'tb-macos']
                            self.assertEqual(evaluate(routing, {
                                'matrix.name': platform, 'matrix.os': hosted,
                                'github.event_name': event, 'github.ref': ref,
                                'github.event.pull_request.head.repo.fork': fork,
                            }), expected)

    def test_pr_mac_smoke_keeps_exact_identity_and_unknown_scope_runs(self):
        smoke = self.jobs['pr-mac-smoke']
        name = re.search(r'(?m)^    name: \$\{\{ (.*) \}\}$', smoke).group(1)
        self.assertEqual(evaluate(name, {'github.event_name': 'pull_request'}), 'macos')
        self.assertNotEqual(evaluate(name, {'github.event_name': 'merge_group'}), 'macos')
        condition = re.search(r'(?m)^    if: \$\{\{ !cancelled\(\) && (.*) \}\}$',
                              smoke).group(1)
        for event in ('pull_request', 'merge_group', 'push', 'workflow_dispatch'):
            for result in ('success', 'failure', 'skipped'):
                for scope in ('', 'smoke', 'inert'):
                    expected = event == 'pull_request' and (result != 'success' or scope != 'inert')
                    self.assertEqual(evaluate(condition, {
                        'github.event_name': event, 'needs.pr-mac-scope.result': result,
                        'needs.pr-mac-scope.outputs.scope': scope}), expected)
        self.assertIn('ref: ${{ env.CI_SOURCE_SHA }}', smoke)
        self.assertIn('"$tested_sha" != "$CI_SOURCE_SHA"', smoke)
        self.assertIn('"$tested_head" != "$PR_HEAD_SHA"', smoke)
        self.assertNotIn('github.event.pull_request.base.sha', smoke)
        self.assertIn('PR head SHA: %s', smoke)
        self.assertIn('Tested merge SHA: %s', smoke)
        self.assertIn('Tested base SHA: %s', smoke)
        self.assertIn('- *verify-pr-merge', self.jobs['test'])
        self.assertIn('- *report-pr-checkout-failure', self.jobs['test'])
        self.assertIn('Darwin arm64', smoke)
        self.assertIn('scripts/verify_mix.sh test/application_test.exs test/containment_test.exs', smoke)
        self.assertRegex(smoke, r'(?m)^          cargo test --locked --manifest-path cli/Cargo.toml$')

    def test_merge_guard_reports_actual_base_when_event_base_is_stale(self):
        smoke = self.jobs['pr-mac-smoke']
        step = smoke.split('name: Verify and record PR merge commit', 1)[1]
        script = step.split('run: |\n', 1)[1].split('\n\n      -', 1)[0]
        merge, base, head = ('a' * 40, 'b' * 40, 'c' * 40)
        fake_git = 'git() { case "$1" in rev-parse) echo "$CI_SOURCE_SHA";; show) echo "$PARENTS";; esac; }\n'
        for parents, expected in ((f'{base} {head}', 0), (base, 1),
                                  (f'{base} {"e" * 40}', 1), (f'{base} {head} {head}', 1)):
            with self.subTest(parents=parents), tempfile.TemporaryDirectory() as directory:
                summary = Path(directory) / 'summary'
                result = subprocess.run(
                    ['bash', '-c', fake_git + script], capture_output=True, text=True,
                    env={**os.environ, 'GITHUB_REF': 'refs/pull/1/merge',
                         'GITHUB_STEP_SUMMARY': str(summary), 'CI_SOURCE_SHA': merge,
                         'PR_HEAD_SHA': head, 'PR_BASE_SHA': 'd' * 40, 'PARENTS': parents})
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                if expected == 0:
                    self.assertIn(f'Tested base SHA: {base}', result.stdout)
                    self.assertEqual(summary.read_text(), result.stdout)

    def test_scope_uses_base_classifier_and_requires_matching_bytes(self):
        scope_job = self.jobs['pr-mac-scope']
        self.assertIn("if: steps.scope-checkout.outcome == 'success'", scope_job)
        self.assertIn('tested_base=$(git rev-parse --verify HEAD^1)', scope_job)
        trusted = 'git show "$tested_base:scripts/ci_pr_mac_scope.py" > "$classifier"'
        compare = 'cmp -s "$classifier" scripts/ci_pr_mac_scope.py'
        execute = 'python3 -I "$classifier" "$tested_base" "$CI_SOURCE_SHA"'
        self.assertLess(scope_job.index(trusted), scope_job.index(compare))
        self.assertLess(scope_job.index(compare), scope_job.index(execute))
        self.assertNotIn('python3 scripts/ci_pr_mac_scope.py', scope_job)

    def test_pr_mac_scope_requires_known_complete_diff(self):
        classifier = WORKFLOW.parents[2] / 'scripts' / 'ci_pr_mac_scope.py'
        with tempfile.TemporaryDirectory() as directory:
            def git(*args):
                return subprocess.check_output(['git', *args], cwd=directory,
                                               stderr=subprocess.DEVNULL).decode().strip()

            git('init', '-q')
            git('config', 'user.name', 'Test')
            git('config', 'user.email', 'test@example.invalid')
            root = Path(directory)
            docs = root / 'docs'
            docs.mkdir()
            inert = docs / 'PATTERNS.md'
            inert.write_text('base')
            git('add', '.')
            git('commit', '-qm', 'base')
            base = git('rev-parse', 'HEAD')

            def scope(base_sha=base, head_sha=None):
                return subprocess.check_output(
                    ['python3', str(classifier), base_sha, head_sha or git('rev-parse', 'HEAD')],
                    cwd=directory, stderr=subprocess.DEVNULL).decode().strip()

            self.assertEqual(scope(), 'smoke')
            inert.write_text('notes only')
            git('commit', '-qam', 'inert edit')
            self.assertEqual(scope(), 'inert')
            self.assertEqual(scope('0' * 40), 'smoke')
            self.assertEqual(scope(head_sha=base), 'smoke')

            tests = root / 'test'
            tests.mkdir()
            for path, expected in (('test/other_test.exs', 'inert'),
                                   ('test/application_test.exs', 'smoke'),
                                   ('test/support/helper.ex', 'smoke'),
                                   ('test/fixtures/data.sql', 'smoke')):
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text('changed')
                git('add', path)
                git('commit', '-qm', path)
                self.assertEqual(scope(), expected, path)
                git('reset', '--hard', 'HEAD^')

            for path in ('cli/Cargo.lock', '.github/workflows/ci.yml', 'priv/guidance/manual.md'):
                file = root / path
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text('changed')
                git('add', path)
                git('commit', '-qm', path)
                self.assertEqual(scope(), 'smoke')
                git('reset', '--hard', 'HEAD^')

            git('mv', 'docs/PATTERNS.md', 'docs/new-runtime-input.md')
            git('commit', '-qm', 'rename out of inert scope')
            self.assertEqual(scope(), 'smoke')


if __name__ == '__main__':
    unittest.main()
