"""Targeted RC recovery contract; stdlib only, including real Actions log syntax."""

import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('recovery', ROOT / 'scripts/recover_candidate_tests.py')
recovery = importlib.util.module_from_spec(spec)
spec.loader.exec_module(recovery)
# Excerpt of the gate step from run 47456648962, job 145471760587,
# downloaded through the attempt-logs REST endpoint. Paths, ExUnit summary,
# annotation and exit status are the observed output, not a made-up format.
LOG = (ROOT / 'test/fixtures/release_candidate_recovery/completed-failure.log').read_text()
SHA = 'a' * 40
REPO = 'clickety-clacks/tightbeam'
TEST = 'test/db_error_diagnostics_test.exs:53'
CARGO_TEST = 'harness_process::identity_tests::freeze_wait_accepts_a_slow_normally_exiting_multi_process_tree'
# Failure-line/list/summary/rerun-hint excerpt from run 47485625807,
# job 145566579362. Unrelated test output and panic paths are omitted.
# The final target aggregate is added in the real --no-fail-fast format
# captured in cargo-no-fail-fast.log; the historical run used fail-fast.
CARGO_LOG = f'''2026-12-05T07:25:17.0000000Z test {CARGO_TEST} ... FAILED
2026-12-05T07:25:31.8963614Z failures:
2026-12-05T07:25:31.8964068Z     {CARGO_TEST}

2026-12-05T07:25:31.8964830Z test result: FAILED. 672 passed; 1 failed; 1 ignored; 0 measured; 0 filtered out; finished in 18.55s

2026-12-05T07:25:31.8995258Z \x1b[1m\x1b[91merror\x1b[0m: test failed, to rerun pass `--bin tightbeam`
error: 1 target failed:
    `--bin tightbeam`

2026-12-05T07:25:31.9340323Z ##[error]Process completed with exit code 101.
'''
CARGO_PASS = f'''running 1 test
test {CARGO_TEST} ... ok

test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 673 filtered out; finished in 0.01s
'''
# Captured with stderr merged into stdout from a dependency-free Cargo package:
# failing binary target, failing integration target, then passing integration
# target. Only the temporary compilation path was removed from the output.
MULTI_CARGO_LOG = (ROOT / 'test/fixtures/release_candidate_recovery/cargo-no-fail-fast.log').read_text()


WORKFLOW_TEXT = (ROOT / recovery.WORKFLOW).read_text()
GATE_HEADER = ('##[group]Run if [ "$TEST_MODE" = targeted ]; then\n'
               '\x1b[36;1mif [ "$TEST_MODE" = targeted ]; then\x1b[0m\n'
               '\x1b[36;1m  (cd cli && cargo test --no-fail-fast)\x1b[0m\n'
               'shell: /bin/bash -e {0}\n##[endgroup]\n')
NEXT_HEADER = '##[group]Run python3 scripts/collect_darwin_diagnostic.py collect "$DD36_DARWIN_DIAGNOSTIC_DIR" "$CANDIDATE_SHA"\n'


def stamped(text):
    # A job log timestamps every line; excerpts that already carry one keep it.
    return ''.join(line if re.match(r'\d{4}-\d\d-\d\dT\S+Z ', line) else f'2026-12-19T07:52:16.0765150Z {line}'
                   for line in text.splitlines(keepends=True))


def job_log(gate, before='', after=''):
    """A failed test job's log (GET actions/jobs/{id}/logs): every step's
    section in order. Step boundaries have the shapes the runner wrote in job
    155669345001 of run 50451125882; `gate` is the gate step's output."""
    return '\ufeff' + stamped(''.join([
        "Current runner version: '2.338.2'\n",
        '##[group]Run mix compile\n\x1b[36;1mmix compile\x1b[0m\nshell: /bin/bash -e {0}\n##[endgroup]\n',
        'Generated tightbeam app\n', before,
        GATE_HEADER, gate,
        NEXT_HEADER, 'shell: /bin/bash -e {0}\n##[endgroup]\n', 'Collected bounded Darwin failure evidence\n', after,
        '##[group]Run actions/upload-artifact@v4\n##[endgroup]\nArtifact upload finished\n',
        'Post job cleanup.\n', 'Cleaning up orphan processes\n']))


def passing_call(argv, **kwargs):
    if argv[0] == 'cargo' and '--exact' in argv:
        kwargs['stdout'].write(CARGO_PASS)
    return 0


def fixtures():
    run = {'id': 123, 'path': recovery.WORKFLOW, 'repository': {'full_name': REPO},
           'status': 'completed', 'conclusion': 'failure', 'head_sha': SHA,
           'head_branch': 'main', 'run_attempt': 1}
    jobs = [
        {'name': 'metadata', 'status': 'completed', 'conclusion': 'success'},
        {'name': 'test linux-x86_64', 'id': 10, 'head_sha': SHA, 'status': 'completed', 'conclusion': 'success'},
        {'name': 'test darwin-aarch64', 'id': 11, 'head_sha': SHA, 'status': 'completed',
         'conclusion': 'failure', 'labels': ['macos-latest'],
         'steps': [{'name': 'Compile', 'conclusion': 'success'},
                   {'name': recovery.GATE, 'number': 17, 'conclusion': 'failure'}]},
        {'name': 'package ${{ matrix.platform }}', 'status': 'completed', 'conclusion': 'skipped'},
        {'name': 'package ${{ matrix.platform }}', 'status': 'completed', 'conclusion': 'skipped'},
        {'name': 'proof', 'status': 'completed', 'conclusion': 'skipped'}]
    return run, jobs, {'darwin-aarch64': LOG}, {'darwin-aarch64': [TEST]}


class TargetedModeTest(unittest.TestCase):
    def request(self, tests):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'targeted-tests.json'
            args = type('Args', (), {'tests': json.dumps(tests), 'output': output})
            with patch.dict(os.environ, {}, clear=False):
                os.environ.pop('GITHUB_OUTPUT', None)
                recovery.targeted_request(args)
            return output.read_text()

    def test_linux_selectors_need_no_prior_failure_and_are_written_canonically(self):
        written = self.request({'linux-x86_64': [CARGO_TEST, TEST]})
        self.assertEqual(written, json.dumps({'linux-x86_64': sorted([CARGO_TEST, TEST])},
                                             separators=(',', ':')) + '\n')

    def test_darwin_empty_invalid_and_duplicate_selectors_are_refused(self):
        for tests in ({'darwin-aarch64': [TEST]}, {'linux-x86_64': [TEST], 'darwin-aarch64': [TEST]},
                      {'linux-x86_64': []}, {'linux-x86_64': ['--all']}, {'linux-x86_64': ['test/../x.exs:1']},
                      {'linux-x86_64': [TEST, TEST]}, [TEST]):
            with self.assertRaises(ValueError, msg=tests):
                self.request(tests)


class TargetedExecuteTest(unittest.TestCase):
    def execute(self, tests, outputs):
        """Run targeted_execute with each call printing its canned output and status."""
        with tempfile.TemporaryDirectory() as directory:
            request = Path(directory) / 'targeted-tests.json'
            request.write_text(recovery.canonical({'linux-x86_64': sorted(tests)}))
            args = type('Args', (), {'request': str(request), 'platform': 'linux-x86_64',
                                     'output': str(Path(directory) / 'result')})()
            calls = iter(outputs)

            def call(argv, stdout=None, **kwargs):
                text, status = next(calls)
                stdout.write(text)
                return status

            with patch.object(recovery.subprocess, 'check_output', return_value=SHA + '\n'), \
                 patch.object(recovery.subprocess, 'call', side_effect=call) as mocked, \
                 patch.dict(os.environ, {}, clear=False):
                os.environ.pop('GITHUB_STEP_SUMMARY', None)
                status = recovery.targeted_execute(args)
            result = json.loads((Path(args.output) / 'result.json').read_text())
            return status, result, [c.args[0] for c in mocked.call_args_list]

    def test_each_exunit_selector_runs_alone_and_must_run_a_test(self):
        other = 'test/db_observation_test.exs:45'
        status, result, argv = self.execute(
            [TEST, other],
            [('Finished in 0.1 seconds\n1 test, 0 failures\n', 0),
             ('Finished in 0.1 seconds\n1 test, 0 failures (3 excluded)\n', 0)])
        self.assertEqual(status, 0)
        self.assertEqual(result['result'], 'passed')
        self.assertEqual(argv, [['scripts/verify_mix.sh', TEST], ['scripts/verify_mix.sh', other]])

    def test_an_exunit_selector_that_matches_no_test_fails(self):
        status, result, _ = self.execute(
            [TEST], [('Finished in 0.1 seconds\n0 tests, 0 failures (12 excluded)\n', 0)])
        self.assertEqual(status, 1)
        self.assertEqual(result['result'], 'failed')
        self.assertEqual(result['mix_test_evidence'], {TEST: False})

    def test_a_cargo_name_that_matches_no_test_fails(self):
        status, result, argv = self.execute(
            [CARGO_TEST], [('test result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; '
                            '673 filtered out; finished in 0.00s\n', 0)])
        self.assertEqual(argv, [['cargo', 'test', CARGO_TEST, '--', '--exact']])
        self.assertEqual(status, 1)
        self.assertEqual(result['cargo_test_evidence'], {CARGO_TEST: False})

    def test_a_cargo_name_observed_to_run_and_pass_passes(self):
        status, result, _ = self.execute(
            [CARGO_TEST], [(f'test {CARGO_TEST} ... ok\n\ntest result: ok. 1 passed; 0 failed; 0 ignored; '
                            '0 measured; 672 filtered out; finished in 0.01s\n', 0)])
        self.assertEqual(status, 0)
        self.assertEqual(result['result'], 'passed')


class RecoveryTest(unittest.TestCase):
    def validate(self, data=None):
        return recovery.validate(*(data or fixtures()), REPO, 'main', SHA, workflow=(ROOT / recovery.WORKFLOW).read_text())

    def test_completed_test_failure_reuses_the_passed_leg_at_exact_commit(self):
        plan = self.validate()
        self.assertEqual(plan['failed']['darwin-aarch64']['tests'], [TEST])
        self.assertEqual(plan['failed']['darwin-aarch64']['runner'], ['macos-latest'])
        self.assertEqual(plan['source_sha'], SHA)
        self.assertEqual(plan['reused'], [{'platform': 'linux-x86_64', 'job_id': 10}])
        self.assertEqual(plan['target_attempt'], 2)

    def test_cargo_failure_is_accepted_with_its_exact_target(self):
        data = fixtures()
        data[2]['darwin-aarch64'] = CARGO_LOG
        data[3]['darwin-aarch64'] = [CARGO_TEST]
        plan = self.validate(data)
        self.assertEqual(plan['failed']['darwin-aarch64']['tests'], [CARGO_TEST])
        self.assertEqual(plan['failed']['darwin-aarch64']['cargo_targets'],
                         {CARGO_TEST: ['--bin', 'tightbeam']})
        # The ordinary gate reaches cargo after a passed ExUnit suite.
        passed_mix = LOG[LOG.index('Finished in'):].replace('1 failure,', '0 failures,')
        passed_mix = passed_mix.split('##[error]Process')[0]
        self.assertEqual(recovery.failed_tests(passed_mix + CARGO_LOG), [CARGO_TEST])

    def test_cargo_selector_not_reported_as_failed_is_rejected(self):
        for requested in ('harness_process::identity_tests', 'another_test', CARGO_TEST + '_other'):
            with self.subTest(requested=requested), self.assertRaisesRegex(ValueError, 'actual failures'):
                data = fixtures()
                data[2]['darwin-aarch64'] = CARGO_LOG
                data[3]['darwin-aarch64'] = [requested]
                self.validate(data)

    def test_cargo_compile_crash_and_incomplete_failure_lists_are_rejected(self):
        for log in (CARGO_LOG.replace('error\x1b[0m: test failed', 'error\x1b[0m: could not compile'),
                    CARGO_LOG.replace('failures:', 'error[E0308]: mismatched types\nfailures:'),
                    CARGO_LOG.replace('failures:', 'error: linking failed\nfailures:'),
                    CARGO_LOG.replace('1 failed;', '2 failed;'),
                    CARGO_LOG.replace(' ... FAILED', ' ... ok'),
                    CARGO_LOG.replace('    ' + CARGO_TEST, '    another_test'),
                    CARGO_LOG.replace('exit code 101.', 'exit code 139.'),
                    CARGO_LOG.replace('test result: FAILED.', 'test result: incomplete.'),
                    CARGO_LOG.replace('`--bin tightbeam`', '`--doc`')):
            with self.subTest(log=log), self.assertRaises(ValueError):
                recovery.failed_tests(log)

    def test_mixed_exunit_and_cargo_selectors_keep_their_platforms(self):
        data = fixtures()
        data[1][1].update(conclusion='failure', labels=['self-hosted', 'tb-linux'], steps=data[1][2]['steps'])
        data[2]['linux-x86_64'] = CARGO_LOG
        data[3]['linux-x86_64'] = [CARGO_TEST]
        plan = self.validate(data)
        self.assertEqual(plan['failed']['darwin-aarch64']['tests'], [TEST])
        self.assertEqual(plan['failed']['linux-x86_64']['tests'], [CARGO_TEST])
        # The same map can also name both kinds on one platform if both ran.
        data = fixtures()
        data[2]['darwin-aarch64'] = LOG.split('##[error]Process')[0] + CARGO_LOG
        data[3]['darwin-aarch64'] = [TEST, CARGO_TEST]
        self.assertEqual(self.validate(data)['failed']['darwin-aarch64']['tests'], sorted([TEST, CARGO_TEST]))

    def test_cargo_integration_test_uses_the_reported_target(self):
        log = CARGO_LOG.replace('`--bin tightbeam`', '`--test harness_group_authority`')
        self.assertEqual(recovery.gate_failures(log)['cargo_targets'][CARGO_TEST],
                         ['--test', 'harness_group_authority'])

    def test_real_no_fail_fast_output_maps_all_failures_to_their_targets(self):
        failures = recovery.gate_failures(MULTI_CARGO_LOG)
        self.assertEqual(failures['tests'], ['integration_failed', 'tests::unit_failed'])
        self.assertEqual(failures['cargo_targets'],
                         {'tests::unit_failed': ['--bin', 'tightbeam'],
                          'integration_failed': ['--test', 'failing']})
        self.assertIn('test integration_passed ... ok', MULTI_CARGO_LOG)

    def test_no_fail_fast_aggregate_must_cover_every_completed_failed_target(self):
        for log in (MULTI_CARGO_LOG.replace('2 targets failed:', '1 target failed:'),
                    MULTI_CARGO_LOG.replace('    `--test failing`\n', ''),
                    MULTI_CARGO_LOG.replace('    `--test failing`', '    `--test passing`'),
                    MULTI_CARGO_LOG.split('error: 2 targets failed:')[0] +
                    '##[error]Process completed with exit code 101.\n'):
            with self.subTest(log=log), self.assertRaises(ValueError):
                recovery.gate_failures(log)

    def test_incomplete_or_unaccounted_failure_after_the_last_hint_is_rejected(self):
        for trailing in ('test extra::failure ... FAILED\n',
                         'test result: FAILED. 0 passed; 1 failed;\n',
                         'failures:\n\n---- extra::failure stdout ----\n',
                         'error: test process crashed\n',
                         'error[E0308]: mismatched types\n'):
            with self.subTest(trailing=trailing), self.assertRaises(ValueError):
                recovery.gate_failures(CARGO_LOG.replace('error: 1 target failed:',
                                                        trailing + 'error: 1 target failed:'))
            with self.subTest(after_aggregate=trailing), self.assertRaises(ValueError):
                recovery.gate_failures(CARGO_LOG.replace('##[error]Process completed',
                                                        trailing + '##[error]Process completed'))

    def test_exunit_failure_quoting_cargo_output_keeps_its_exunit_classification(self):
        for quote in ('test result: FAILED. 1 passed; 1 failed;',
                      'test quoted::cargo ... FAILED\nerror: test failed, to rerun pass `--bin tightbeam`',
                      'error: could not compile quoted example'):
            with self.subTest(quote=quote):
                self.assertEqual(recovery.failed_tests(LOG.replace('Finished in', quote + '\nFinished in')), [TEST])

    def test_cargo_recovery_requires_the_original_workflows_complete_target_command(self):
        data = fixtures()
        data[2]['darwin-aarch64'] = CARGO_LOG
        data[3]['darwin-aarch64'] = [CARGO_TEST]
        workflow = (ROOT / recovery.WORKFLOW).read_text()
        for old_workflow in (None, workflow.replace('cargo test --no-fail-fast', 'cargo test')):
            with self.subTest(workflow=old_workflow), self.assertRaisesRegex(ValueError, 'original candidate workflow'):
                recovery.validate(*data, REPO, 'main', SHA, workflow=old_workflow)
        # ExUnit recovery remains compatible with prior fail-fast candidates.
        self.assertEqual(recovery.validate(*fixtures(), REPO, 'main', SHA, workflow=None)
                         ['failed']['darwin-aarch64']['tests'], [TEST])

    def test_both_failed_platforms_require_and_receive_their_own_selectors(self):
        data = fixtures()
        linux = data[1][1]
        linux.update(conclusion='failure', labels=['self-hosted', 'tb-linux'], steps=data[1][2]['steps'])
        data[2]['linux-x86_64'] = LOG
        data[3]['linux-x86_64'] = [TEST]
        plan = self.validate(data)
        self.assertEqual(set(plan['failed']), set(recovery.PLATFORMS))
        self.assertEqual(plan['reused'], [])
        self.assertEqual(plan['failed']['linux-x86_64']['runner'], ['self-hosted', 'tb-linux'])

    def prepare(self, directory, log, requested=None, workflow=WORKFLOW_TEXT):
        """Run the whole prepare command against GitHub responses: the run,
        its attempt's jobs, the failed job's own log and the original workflow."""
        run, jobs, logs, default = fixtures()
        args = type('Args', (), {'prior_run_id': '123', 'candidate_sha': SHA, 'candidate_branch': 'main',
                                 'tests': json.dumps(requested or default), 'output': f'{directory}/request.json'})()
        env = {'GITHUB_REPOSITORY': REPO, 'GITHUB_RUN_ID': '456', 'GITHUB_WORKFLOW_SHA': 'b' * 40,
               'GITHUB_OUTPUT': f'{directory}/outputs'}
        responses = {f'repos/{REPO}/actions/jobs/11/logs': log.encode()}
        with patch.dict(os.environ, env), patch.object(recovery, 'api_json', return_value=run), \
             patch.object(recovery, 'pages', return_value=jobs) as pages, \
             patch.object(recovery, 'api', side_effect=lambda path: responses[path]) as api, \
             patch.object(recovery.subprocess, 'check_output', return_value=workflow) as git:
            try:
                recovery.prepare(args)
            finally:
                self.assertEqual(pages.call_args.args[0], f'repos/{REPO}/actions/runs/123/attempts/1/jobs')
                # Only the failed job's own log is downloaded, never the attempt's whole log archive.
                self.assertEqual([call.args[0] for call in api.call_args_list], list(responses))
                git.assert_called_once_with(['git', 'show', f'{SHA}:{recovery.WORKFLOW}'], text=True)
        return json.loads(Path(args.output).read_text()), Path(env['GITHUB_OUTPUT']).read_text()

    def test_prepare_reads_the_failed_jobs_own_log_and_records_the_request(self):
        with tempfile.TemporaryDirectory() as directory:
            plan, outputs = self.prepare(directory, job_log(LOG))
            self.assertEqual(plan['request_workflow_sha'], 'b' * 40)
            self.assertEqual(plan['source_sha'], SHA)
            self.assertEqual(plan['failed']['darwin-aarch64']['tests'], [TEST])
            # The recorded gate text is exactly the gate step's section of the job log.
            self.assertEqual(plan['failed']['darwin-aarch64']['gate_log_sha256'],
                             hashlib.sha256(stamped(GATE_HEADER + LOG).encode()).hexdigest())
            self.assertIn('candidate-test-recovery-123-2', outputs)

    def test_prepare_binds_cargo_coverage_to_git_show_at_the_candidate_sha(self):
        for complete in (False, True):
            with self.subTest(complete=complete), tempfile.TemporaryDirectory() as directory:
                workflow = WORKFLOW_TEXT
                if not complete:
                    workflow = workflow.replace('cargo test --no-fail-fast', 'cargo test')
                requested = {'darwin-aarch64': [CARGO_TEST]}
                if complete:
                    plan, _ = self.prepare(directory, job_log(CARGO_LOG), requested, workflow)
                    self.assertEqual(plan['failed']['darwin-aarch64']['cargo_targets'],
                                     {CARGO_TEST: ['--bin', 'tightbeam']})
                else:
                    with self.assertRaisesRegex(ValueError, 'original candidate workflow'):
                        self.prepare(directory, job_log(CARGO_LOG), requested, workflow)
                    self.assertFalse(Path(directory, 'request.json').exists())

    def test_prepare_cuts_the_gate_step_despite_look_alike_step_lines_in_test_output(self):
        # Test output can print what the runner prints at step boundaries,
        # including the gate's own header. Such lines inside the gate, or the
        # gate's header printed by an earlier step, leave the decision unchanged.
        look_alikes = (GATE_HEADER.split('\n')[0] + '\n' + NEXT_HEADER +
                       '##[group]Run actions/upload-artifact@v4\nPost job cleanup.\n##[endgroup]\n')
        for test, log in ((CARGO_TEST, CARGO_LOG), (TEST, LOG)):
            for case, text in (('gate output', job_log(look_alikes + log)),
                               ('earlier step', job_log(log, before=GATE_HEADER.split('\n')[0] + '\n'))):
                with self.subTest(test=test, case=case), tempfile.TemporaryDirectory() as directory:
                    plan, _ = self.prepare(directory, text, {'darwin-aarch64': [test]})
                    self.assertEqual(plan['failed']['darwin-aarch64']['tests'], [test])
                    if case == 'gate output':
                        self.assertEqual(plan['failed']['darwin-aarch64']['gate_log_sha256'],
                                         hashlib.sha256(stamped(GATE_HEADER + look_alikes + log).encode()).hexdigest())

    def test_prepare_refuses_exit_lines_beyond_the_gates_own_exit(self):
        # A second exit line, inside the gate or printed by a later step, is
        # refused just as a second exit line in the step itself always was.
        exit_line = '##[error]Process completed with exit code 101.\n'
        for case, text in (('gate output', job_log(exit_line + CARGO_LOG)),
                           ('later step', job_log(CARGO_LOG, after=exit_line))):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as directory:
                with self.assertRaisesRegex(ValueError, 'did not end with an ordinary'):
                    self.prepare(directory, text, {'darwin-aarch64': [CARGO_TEST]})
                self.assertFalse(Path(directory, 'request.json').exists())

    def test_prepare_refuses_a_job_log_without_the_gate_step(self):
        with tempfile.TemporaryDirectory() as directory:
            text = job_log(CARGO_LOG).replace('##[group]Run if [', '##[group]Run iff [', 1)
            with self.assertRaisesRegex(ValueError, 'did not reach authoritative gates'):
                self.prepare(directory, text, {'darwin-aarch64': [CARGO_TEST]})

    def test_same_self_hosted_placement_is_preserved(self):
        data = fixtures()
        data[1][2]['labels'] = ['self-hosted', 'macOS', 'ARM64', 'tb-macos']
        self.assertEqual(self.validate(data)['failed']['darwin-aarch64']['runner'], ['self-hosted', 'tb-macos'])

    def test_every_failure_must_be_a_named_test_on_its_platform(self):
        for requested in ({'darwin-aarch64': [TEST, 'test/other_test.exs:3']},
                          {'darwin-aarch64': ['test/other_test.exs:3']},
                          {'linux-x86_64': [TEST]}, {}, {'darwin-aarch64': [TEST, TEST]}):
            with self.subTest(requested=requested), self.assertRaises(ValueError):
                data = list(fixtures())
                data[3] = requested
                self.validate(data)

    def test_failure_beyond_the_list_blocks(self):
        data = fixtures()
        data[2]['darwin-aarch64'] = LOG.replace('1 failure,', '2 failures,')
        with self.assertRaisesRegex(ValueError, 'incomplete'):
            self.validate(data)

    def test_compile_crash_partial_and_setup_all_failures_block(self):
        for log in (LOG.replace('exit code 2.', 'exit code 1.'),
                    LOG.replace('exit code 2.', 'exit code 139.'),
                    LOG.split('Finished in')[0],
                    LOG.replace('1 failure,', '0 failures,'),
                    LOG.replace('  1) test a database owner', '  1) failure on setup_all callback')):
            with self.subTest(log=log), self.assertRaises(ValueError):
                recovery.failed_tests(log)

    def test_invalid_summary_counts_block_even_with_a_complete_named_failure(self):
        for suffix in (', 12 invalid, 11 skipped (4 excluded)', ', 1 invalid', ', 0 invalid', ', 2 unknown'):
            with self.subTest(suffix=suffix), self.assertRaises(ValueError):
                data = fixtures()
                data[2]['darwin-aarch64'] = LOG.replace(', 11 skipped (4 excluded)', suffix)
                self.validate(data)

    def test_only_skipped_and_excluded_summary_suffixes_are_recoverable(self):
        for suffix in ('', ', 11 skipped', ' (4 excluded)', ', 11 skipped (4 excluded)'):
            with self.subTest(suffix=suffix):
                log = LOG.replace(', 11 skipped (4 excluded)', suffix)
                self.assertEqual(recovery.failed_tests(log), [TEST])

    def test_module_failure_entries_block_without_relying_on_summary_counts(self):
        for entry in ('  2) OtherModuleTest: failure on setup_all callback, all tests have been invalidated',
                      '  1) OtherModuleTest: failure on setup_all callback, all tests have been invalidated',
                      '  2) OtherModuleTest: failure on module callback'):
            with self.subTest(entry=entry), self.assertRaises(ValueError):
                log = LOG.replace('Finished in', entry + '\nFinished in')
                recovery.failed_tests(log)

    def test_flaky_test_plus_invalid_module_cannot_generate_a_recovery_request(self):
        data = fixtures()
        log = LOG.replace('Finished in',
                          '  2) OtherModuleTest: failure on setup_all callback, all tests have been invalidated\n'
                          '     ** (RuntimeError) setup failed\nFinished in')
        data[2]['darwin-aarch64'] = log.replace('1 failure,', '1 failure, 12 invalid,')
        with self.assertRaises(ValueError):
            self.validate(data)

    def test_any_other_failed_job_or_step_and_incomplete_platform_block(self):
        changes = [('job', 'failure'), ('job', 'cancelled'), ('step', 'failure'), ('step', 'cancelled'),
                   ('platform', 'cancelled'), ('platform', 'skipped')]
        for kind, status in changes:
            with self.subTest(kind=kind, status=status), self.assertRaises(ValueError):
                data = fixtures()
                if kind == 'job':
                    data[1][-1]['conclusion'] = status
                elif kind == 'step':
                    data[1][2]['steps'][0]['conclusion'] = status
                else:
                    data[1][1]['conclusion'] = status
                self.validate(data)

    def test_wrong_commit_branch_workflow_and_repository_block(self):
        for field, value in [('head_sha', 'b' * 40), ('head_branch', 'other'),
                             ('path', '.github/workflows/ci.yml'),
                             ('repository', {'full_name': 'other/repo'}), ('status', 'in_progress')]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                data = fixtures()
                data[0][field] = value
                self.validate(data)
        data = fixtures()
        data[1][1]['head_sha'] = 'b' * 40
        with self.assertRaises(ValueError):
            self.validate(data)

    def test_input_is_specific_test_argv(self):
        for value in ([], ['--failed'], ['test/a.exs'], ['test/a.exs:0'], ['test/../a.exs:1'],
                      ['test/a.exs:1;echo hi']):
            with self.subTest(value=value), self.assertRaises(ValueError):
                recovery.selectors(value)

    def test_execute_calls_only_selected_mix_tests_and_finishes_the_unrun_rust_gate(self):
        for mix_status, cargo_status in ((0, 0), (2, 0), (0, 1)):
            with self.subTest(mix=mix_status, cargo=cargo_status), tempfile.TemporaryDirectory() as directory:
                plan = self.validate()
                plan.update(request_run_id='456', request_workflow_sha='b' * 40)
                request = Path(directory) / 'request.json'
                recovery.write_json(request, plan)
                args = type('Args', (), {'request': str(request), 'platform': 'darwin-aarch64',
                                         'output': str(Path(directory) / 'result')})()
                with patch.object(recovery.subprocess, 'check_output', return_value=SHA + '\n'), \
                     patch.object(recovery.subprocess, 'call', side_effect=[mix_status, cargo_status]) as call:
                    status = recovery.execute(args)
                self.assertEqual(call.call_args_list[0].args[0], ['scripts/verify_mix.sh', TEST])
                self.assertEqual(call.call_count, 2 if mix_status == 0 else 1)
                if mix_status == 0:
                    self.assertEqual(call.call_args_list[1].args[0], ['cargo', 'test', '--no-fail-fast'])
                    self.assertEqual(call.call_args_list[1].kwargs['cwd'], 'cli')
                result = json.loads((Path(args.output) / 'result.json').read_text())
                passed = mix_status == 0 and cargo_status == 0
                self.assertEqual(status, 0 if passed else 1)
                self.assertEqual(result['result'], 'passed' if passed else 'failed')
                self.assertEqual(result['tests'], [TEST])

    def test_execute_reruns_exact_cargo_targets_without_repeating_passed_mix(self):
        for target in (['--bin', 'tightbeam'], ['--test', 'harness_group_authority']):
            for cargo_status in (0, 101):
                with self.subTest(target=target, status=cargo_status), tempfile.TemporaryDirectory() as directory:
                    data = fixtures()
                    data[2]['darwin-aarch64'] = CARGO_LOG.replace('`--bin tightbeam`', '`' + ' '.join(target) + '`')
                    data[3]['darwin-aarch64'] = [CARGO_TEST]
                    plan = self.validate(data)
                    plan.update(request_run_id='456')
                    request = Path(directory) / 'request.json'
                    recovery.write_json(request, plan)
                    args = type('Args', (), {'request': str(request), 'platform': 'darwin-aarch64',
                                             'output': str(Path(directory) / 'result')})()
                    def cargo_call(argv, **kwargs):
                        passing_call(argv, **kwargs)
                        return cargo_status
                    with patch.object(recovery.subprocess, 'check_output', return_value=SHA + '\n'), \
                         patch.object(recovery.subprocess, 'call', side_effect=cargo_call) as call:
                        status = recovery.execute(args)
                    self.assertEqual(call.call_count, 1)
                    self.assertEqual(call.call_args.args[0], ['cargo', 'test', *target, CARGO_TEST, '--', '--exact'])
                    self.assertEqual(call.call_args.kwargs['cwd'], 'cli')
                    result = json.loads((Path(args.output) / 'result.json').read_text())
                    self.assertIsNone(result['mix_exit'])
                    self.assertEqual(result['cargo_tests'], {CARGO_TEST: cargo_status})
                    self.assertEqual(status, 0 if cargo_status == 0 else 1)

    def test_execute_mixed_selectors_runs_each_in_its_own_gate(self):
        with tempfile.TemporaryDirectory() as directory:
            data = fixtures()
            data[2]['darwin-aarch64'] = LOG.split('##[error]Process')[0] + CARGO_LOG
            data[3]['darwin-aarch64'] = [TEST, CARGO_TEST]
            plan = self.validate(data)
            plan.update(request_run_id='456')
            request = Path(directory) / 'request.json'
            recovery.write_json(request, plan)
            args = type('Args', (), {'request': str(request), 'platform': 'darwin-aarch64',
                                     'output': str(Path(directory) / 'result')})()
            with patch.object(recovery.subprocess, 'check_output', return_value=SHA + '\n'), \
                 patch.object(recovery.subprocess, 'call', side_effect=passing_call) as call:
                self.assertEqual(recovery.execute(args), 0)
            self.assertEqual([entry.args[0] for entry in call.call_args_list],
                             [['scripts/verify_mix.sh', TEST],
                              ['cargo', 'test', '--bin', 'tightbeam', CARGO_TEST, '--', '--exact']])

    def test_execute_multitarget_plan_reruns_only_the_reported_failed_tests(self):
        with tempfile.TemporaryDirectory() as directory:
            data = fixtures()
            data[2]['darwin-aarch64'] = MULTI_CARGO_LOG
            data[3]['darwin-aarch64'] = ['tests::unit_failed', 'integration_failed']
            plan = self.validate(data)
            plan.update(request_run_id='456')
            request = Path(directory) / 'request.json'
            recovery.write_json(request, plan)
            args = type('Args', (), {'request': str(request), 'platform': 'darwin-aarch64',
                                     'output': str(Path(directory) / 'result')})()
            def cargo_call(argv, **kwargs):
                kwargs['stdout'].write(CARGO_PASS.replace(CARGO_TEST, argv[-3]))
                return 0
            with patch.object(recovery.subprocess, 'check_output', return_value=SHA + '\n'), \
                 patch.object(recovery.subprocess, 'call', side_effect=cargo_call) as call:
                self.assertEqual(recovery.execute(args), 0)
            self.assertEqual([entry.args[0] for entry in call.call_args_list],
                             [['cargo', 'test', '--test', 'failing', 'integration_failed', '--', '--exact'],
                              ['cargo', 'test', '--bin', 'tightbeam', 'tests::unit_failed', '--', '--exact']])
            self.assertEqual(json.loads((Path(args.output) / 'result.json').read_text())['cargo_test_evidence'],
                             {'integration_failed': True, 'tests::unit_failed': True})

    def test_cargo_exit_zero_without_the_exact_test_running_and_passing_fails_recovery(self):
        for output in ('',
                       CARGO_PASS.replace('1 passed', '0 passed'),
                       CARGO_PASS.replace(CARGO_TEST, CARGO_TEST + '_other'),
                       CARGO_PASS.replace(' ... ok', ' ... ignored'),
                       f'test {CARGO_TEST} ... ok\n'):
            with self.subTest(output=output), tempfile.TemporaryDirectory() as directory:
                data = fixtures()
                data[2]['darwin-aarch64'] = CARGO_LOG
                data[3]['darwin-aarch64'] = [CARGO_TEST]
                plan = self.validate(data)
                plan.update(request_run_id='456')
                request = Path(directory) / 'request.json'
                recovery.write_json(request, plan)
                args = type('Args', (), {'request': str(request), 'platform': 'darwin-aarch64',
                                         'output': str(Path(directory) / 'result')})()
                def cargo_call(argv, **kwargs):
                    kwargs['stdout'].write(output)
                    return 0
                with patch.object(recovery.subprocess, 'check_output', return_value=SHA + '\n'), \
                     patch.object(recovery.subprocess, 'call', side_effect=cargo_call):
                    self.assertEqual(recovery.execute(args), 1)
                result = json.loads((Path(args.output) / 'result.json').read_text())
                self.assertEqual(result['cargo_exit'], 0)
                self.assertEqual(result['result'], 'failed')
                self.assertEqual(result['cargo_test_evidence'], {CARGO_TEST: False})

    def test_original_run_and_attempt_choose_the_request_after_main_moves(self):
        plan = self.validate()
        plan.update(request_run_id='456', request_workflow_sha='b' * 40)
        buf = io.BytesIO()
        with ZipFile(buf, 'w') as archive:
            archive.writestr('request.json', json.dumps(plan))
        artifact = {'id': 9, 'workflow_run': {'id': 456}}
        with tempfile.TemporaryDirectory() as directory:
            args = type('Args', (), {'platform': 'darwin-aarch64', 'output': f'{directory}/request.json'})()
            environment = {'GITHUB_REPOSITORY': REPO, 'GITHUB_RUN_ID': '123', 'GITHUB_RUN_ATTEMPT': '2',
                           'CANDIDATE_SHA': SHA, 'GITHUB_SHA': SHA, 'GITHUB_OUTPUT': f'{directory}/outputs',
                           'RUNNER_OS': 'macOS', 'RUNNER_ARCH': 'ARM64', 'RUNNER_ENVIRONMENT': 'github-hosted'}
            with patch.dict(os.environ, environment), patch.object(recovery, 'pages', return_value=[artifact]) as pages, \
                 patch.object(recovery, 'api', return_value=buf.getvalue()):
                recovery.resolve(args)
                self.assertIn('name=candidate-test-recovery-123-2', pages.call_args.args[0])
                self.assertEqual(json.loads(Path(args.output).read_text())['source_sha'], SHA)
                self.assertIn('targeted=true', Path(environment['GITHUB_OUTPUT']).read_text())
                os.environ['RUNNER_ENVIRONMENT'] = 'self-hosted'
                with self.assertRaisesRegex(ValueError, 'same platform'):
                    recovery.resolve(args)
                os.environ['RUNNER_ENVIRONMENT'] = 'github-hosted'
                os.environ['CANDIDATE_SHA'] = 'c' * 40
                with self.assertRaisesRegex(ValueError, 'exact candidate'):
                    recovery.resolve(args)

    def test_actual_workflow_shell_keeps_the_full_gate_only_in_normal_runs(self):
        workflow = (ROOT / recovery.WORKFLOW).read_text()
        body = workflow.split('      - name: Run authoritative gates\n', 1)[1]
        body = body.split('        run: |\n', 1)[1].split('\n      - uses:', 1)[0]
        body = '\n'.join(line[10:] for line in body.splitlines())
        for runner_os in ('Linux', 'macOS'):
            for targeted in ('false', 'true'):
                with self.subTest(os=runner_os, targeted=targeted), tempfile.TemporaryDirectory() as directory:
                    root = Path(directory)
                    (root / 'scripts').mkdir()
                    (root / 'cli').mkdir()
                    (root / 'bin').mkdir()
                    wrapper = root / 'scripts/verify_mix.sh'
                    wrapper.write_text('#!/bin/sh\nprintf "full-suite:%s\\n" "$*" >> "$CALLS"\n')
                    wrapper.chmod(0o755)
                    cargo = root / 'bin/cargo'
                    cargo.write_text('#!/bin/sh\nprintf "cargo:%s\\n" "$*" >> "$CALLS"\n')
                    cargo.chmod(0o755)
                    # A command seam tests which branch the actual workflow takes.
                    # execute's real argv and failure propagation are tested separately.
                    helper = root / 'scripts/recover_candidate_tests.py'
                    helper.write_text('import os,sys\nopen(os.environ["CALLS"],"a").write("targeted:"+" ".join(sys.argv[1:])+"\\n")\n')
                    script = body.replace('${{ steps.recovery.outputs.targeted }}', targeted)
                    script = script.replace('${{ matrix.platform }}', 'darwin-aarch64' if runner_os == 'macOS' else 'linux-x86_64')
                    calls = root / 'calls'
                    result = subprocess.run(['bash', '-e', '-c', script], cwd=root, capture_output=True, text=True,
                                            env={**os.environ, 'RUNNER_OS': runner_os, 'CALLS': str(calls),
                                                 'PATH': str(root / 'bin') + os.pathsep + os.environ['PATH'],
                                                 'RUNNER_TEMP': directory, 'DD36_DARWIN_DIAGNOSTIC_DIR': directory})
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    actual = calls.read_text()
                    if targeted == 'true':
                        self.assertTrue(actual.startswith('targeted:execute --request '), actual)
                        self.assertNotIn('full-suite:', actual)
                        self.assertNotIn('cargo:', actual)
                    else:
                        self.assertEqual(actual, 'full-suite:\ncargo:test --no-fail-fast\n')

    def test_no_request_retains_ordinary_rerun_behavior(self):
        with tempfile.TemporaryDirectory() as directory:
            args = type('Args', (), {'output': f'{directory}/request.json'})()
            with patch.dict(os.environ, {'GITHUB_REPOSITORY': REPO, 'GITHUB_RUN_ID': '123', 'GITHUB_RUN_ATTEMPT': '2'}), \
                 patch.object(recovery, 'pages', return_value=[]):
                recovery.resolve(args)
            self.assertFalse(Path(args.output).exists())


if __name__ == '__main__':
    unittest.main()
