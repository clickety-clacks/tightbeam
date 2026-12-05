import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import fs from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import timers from 'node:timers/promises';

const secret = 'sk-test-setup-private';
const credential = 'https://setup-user:setup-password@example.invalid';
const argv = `onboard fixture --endpoint ${credential}`;
const privateText = `${secret} ${credential} ${argv}`;

if (process.env.SETUP_FAILURE_CASE) {
  const scenario = process.env.SETUP_FAILURE_CASE;
  const home = process.env.HOME;
  const base = process.env.TIGHTBEAM_BASE_DIR;
  const origin = 'http://127.0.0.1:11373';
  const cli = process.argv[1];
  const readFile = fs.readFileSync;
  const readlink = fs.readlinkSync;
  const remove = fs.rmSync;
  const failure = (code) => Object.assign(new Error(privateText), { code });
  // Stage an existing quick installation. Substitute only external service,
  // provider, and HTTP results. Setup still plans, saves and cleans up itself.
  os.userInfo = () => ({ uid: 1001, username: 'fixture' });
  Object.defineProperty(process.stdin, 'isTTY', { value: true });
  Object.defineProperty(process.stdout, 'isTTY', { value: true });
  timers.setTimeout = async () => {};
  fs.readFileSync = (file, ...args) => {
    if (file === path.join(path.dirname(path.dirname(cli)), 'setup-build.json')) {
      return JSON.stringify({ commit: 'a'.repeat(40), tag: 'v0.1.0+1' });
    }
    if (file === path.join(base, 'homes', 'fixture', 'fixture', '.tightbeam', 'credential.json')) {
      return JSON.stringify({ onboarded: scenario !== 'sign-in' });
    }
    return readFile(file, ...args);
  };
  fs.readlinkSync = (file, ...args) => {
    if (scenario === 'link' && file === path.join(home, '.local/bin/tightbeam')) throw failure('EIO');
    return readlink(file, ...args);
  };
  const access = fs.accessSync;
  fs.accessSync = (file, ...args) => {
    if (scenario === 'path' && file === path.join(home, 'bin', 'bwrap')) throw failure('ELOOP');
    return access(file, ...args);
  };
  fs.rmSync = (file, ...args) => {
    if (path.basename(file).startsWith('tightbeam-setup-') &&
        ['cleanup', 'cleanup-only'].includes(scenario)) throw failure('EBUSY');
    return remove(file, ...args);
  };
  let welcomeChecks = 0;
  childProcess.spawnSync = (file, args) => {
    if (args[0] === '--version') {
      if (scenario === 'spawn') return { status: null, error: failure('ENOENT') };
      if (scenario === 'signal') return { status: null, signal: 'SIGTERM' };
      if (scenario === 'stderr') return { status: 7, stderr: privateText };
      return { status: 0, stdout: 'fixture-version' };
    }
    if (args.includes('--check')) {
      if (scenario === 'welcome-check') return { status: null, error: failure('EACCES') };
      welcomeChecks++;
      return { status: scenario === 'welcome' && welcomeChecks === 2 ? 0 : 1 };
    }
    if (args.includes('--first-run')) return { status: 9, stderr: privateText };
    if (args[0] === 'onboard') return { status: 8, stderr: privateText };
    if (file === 'loginctl') return { status: 0, stdout: 'yes' };
    if (['systemctl', 'launchctl'].includes(file)) {
      assert.ok(args.some((arg) => ['print', 'is-active', 'is-enabled', 'show-environment'].includes(arg)));
      return { status: 0 };
    }
    assert.fail('Unexpected subprocess');
  };
  globalThis.fetch = async (url) => {
    if (url.endsWith('/version')) {
      if (['http', 'cleanup'].includes(scenario)) return new Response(privateText, { status: 503 });
      if (scenario === 'connection') throw new TypeError(privateText, { cause: failure('ECONNREFUSED') });
      if (scenario === 'timeout') throw new DOMException(privateText, 'TimeoutError');
      if (scenario === 'decode') return new Response(privateText);
      return Response.json({ server: 'tightbeam', version: 'fixture-version' });
    }
    if (url.endsWith('/chat-config.json')) return Response.json({ sessionKey: 'fixture', gateway: origin });
    assert.ok(url.endsWith('/api/setup-readiness'));
    return Response.json({ ready: true, lines: [] });
  };
  syncBuiltinESMExports();
} else {
  const source = fs.readFileSync(new URL('../src/setup.mjs', import.meta.url), 'utf8');
  const cases = [
    ['spawn', 'tightbeam failed: Error (ENOENT)'],
    ['signal', 'tightbeam failed: signal SIGTERM'],
    ['stderr', 'tightbeam failed: exit status 7'],
    ['path', 'Error (ELOOP)'],
    ['link', 'An unmanaged file already exists. Error (EIO).'],
    ['http', '(120 attempts, HTTP 503)'],
    ['connection', '(120 attempts, TypeError (ECONNREFUSED))'],
    ['timeout', '(120 attempts, TimeoutError)'],
    ['decode', '(120 attempts, SyntaxError)'],
    ['sign-in', 'Sign in or configure another harness, then rerun setup. tightbeam failed: exit status 8'],
    ['welcome-check', 'Error (EACCES)'],
    ['welcome', 'exit status 9'],
    ['cleanup', 'Error (EBUSY)\nThe gateway did not become ready. Check the service log and run setup again. (120 attempts, HTTP 503)'],
    ['cleanup-only', 'Error (EBUSY)'],
    ['not-eligible', ''],
  ];
  for (const [scenario, expected] of cases) {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), 'setup-diagnostics-'));
    try {
      const base = path.join(home, 'state');
      const quick = path.join(home, '.local/share/tightbeam');
      const build = path.join(quick, 'builds', 'a'.repeat(40));
      const origin = 'http://127.0.0.1:11373';
      const serviceFiles = process.platform === 'darwin'
        ? ['Library/LaunchAgents/com.tightbeam.gateway.plist', 'Library/LaunchAgents/com.tightbeam.chat.plist']
        : ['.config/systemd/user/tightbeam.service', '.config/systemd/user/tightbeam-chat.service'];
      const write = (file, text = '', mode = 0o600) => {
        fs.mkdirSync(path.dirname(file), { recursive: true });
        fs.writeFileSync(file, text, { mode });
      };
      for (const file of serviceFiles) write(path.join(home, file));
      write(path.join(home, '.local/share/tightbeam-chat/current/server/chat-server.mjs'));
      write(path.join(build, 'bin/tightbeam-gateway'));
      fs.symlinkSync(build, path.join(quick, 'current'));
      fs.mkdirSync(path.join(home, '.local/bin'));
      const cli = path.join(quick, 'current/bin/tightbeam');
      fs.symlinkSync(cli, path.join(home, '.local/bin/tightbeam'));
      for (const program of ['fixture', 'git', 'npm', 'curl', 'tar']) write(path.join(home, 'bin', program), '', 0o700);
      write(path.join(base, 'gateway.json'), JSON.stringify({ port: 11373 }));
      write(path.join(base, 'setup-device-token'), secret);
      write(path.join(base, 'setup.json'), JSON.stringify({
        mode: 'quick', host: 'fixture', advertised: origin, chatOrigin: origin,
        main: 'fixture', codexDisabled: false, ready: false,
      }));
      const registry = [{
        setup_order: 0, wire_name: 'fixture', cli_binary: 'fixture',
        providers: [{ command: 'fixture', setup: { subscription: true, key_env: 'FIXTURE_KEY' } }],
      }];
      const result = childProcess.spawnSync(process.execPath, [
        '--import', fileURLToPath(import.meta.url), '--input-type=module', '-e', source, '--',
        cli, JSON.stringify(registry), '[]', '', '--mode', 'quick', '--yes',
      ], {
        env: { HOME: home, TMPDIR: home, PATH: path.join(home, 'bin'), TIGHTBEAM_BASE_DIR: base, SETUP_FAILURE_CASE: scenario },
        encoding: 'utf8',
      });
      const succeeds = ['path', 'welcome-check', 'welcome', 'not-eligible'].includes(scenario);
      assert.equal(result.status, succeeds ? 0 : 1, `${scenario}: ${result.stderr}`);
      if (expected) assert.ok(result.stderr.includes(expected), `${scenario}: ${result.stderr}`);
      else assert.equal(result.stderr, '');
      for (const privateValue of [secret, credential, argv, home]) {
        assert.ok(!result.stderr.includes(privateValue), `${scenario}: private input in diagnostic`);
      }
      if (scenario.startsWith('welcome')) assert.match(result.stdout, /Open Main in Chat/);
    } finally {
      fs.rmSync(home, { recursive: true, force: true });
    }
  }
}
