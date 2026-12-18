import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import fs from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const fullGatewayBinary = '/opt/tightbeam/current/tightbeam/bin/tightbeam-gateway';
const fullGatewayPlist = '/Library/LaunchDaemons/com.tightbeam.gateway.plist';

if (process.env.SETUP_LAUNCHD_CASE) {
  const scenario = process.env.SETUP_LAUNCHD_CASE;
  const logFile = process.env.SETUP_LAUNCHD_LOG;
  const base = process.env.TIGHTBEAM_BASE_DIR;
  const origin = 'http://127.0.0.1:11373';
  const cli = process.argv[1];
  const fullMode = scenario.startsWith('full-');
  const reloadMode = !scenario.endsWith('-fresh');
  const readFile = fs.readFileSync;
  const exists = fs.existsSync;

  Object.defineProperty(process, 'platform', { value: 'darwin' });
  os.userInfo = () => ({ uid: 1001, username: 'fixture' });

  fs.readFileSync = (file, ...args) => {
    if (file === path.join(path.dirname(path.dirname(cli)), 'setup-build.json')) {
      return JSON.stringify({ commit: 'a'.repeat(40), tag: 'v0.1.0+1' });
    }
    if (file === path.join(base, 'homes', 'fixture', 'fixture', '.tightbeam', 'credential.json')) {
      return JSON.stringify({ onboarded: true });
    }
    return readFile(file, ...args);
  };

  if (fullMode) {
    fs.existsSync = (file) => {
      if (file === fullGatewayBinary) return true;
      if (file === fullGatewayPlist) return reloadMode;
      return exists(file);
    };
  }

  const loaded = new Map([
    [fullMode ? 'system/com.tightbeam.gateway' : 'gui/1001/com.tightbeam.gateway', reloadMode],
    ['gui/1001/com.tightbeam.chat', reloadMode],
  ]);
  const bootoutPollsRemaining = new Map();
  const record = (entry) => fs.appendFileSync(logFile, `${JSON.stringify(entry)}\n`);

  childProcess.spawnSync = (file, args) => {
    if (args[0] === '--version') return { status: 0, stdout: 'fixture-version' };
    if (args.includes('--check')) return { status: 1, stderr: '' };

    if (file === 'sudo' && args[0] === 'install') {
      record([file, ...args]);
      return { status: 0 };
    }

    const usingSudo = file === 'sudo' && args[0] === 'launchctl';
    if (file === 'launchctl' || usingSudo) {
      const launchctlArgs = usingSudo ? args.slice(1) : args;
      const [subcommand, targetOrDomain, plist] = launchctlArgs;
      if (subcommand === 'print') {
        if (targetOrDomain === 'gui/1001') return { status: 0 };
        if (scenario === 'bootout-wait-fails' && bootoutPollsRemaining.has(targetOrDomain)) {
          return { status: 1, stderr: 'Unreadable state' };
        }
        const remaining = bootoutPollsRemaining.get(targetOrDomain) ?? 0;
        if (remaining > 0) {
          bootoutPollsRemaining.set(targetOrDomain, remaining - 1);
          return { status: 0 };
        }
        if (loaded.get(targetOrDomain)) return { status: 0 };
        return { status: 113, stderr: 'Could not find service' };
      }

      record([file, ...args]);

      if (subcommand === 'bootout') {
        loaded.set(targetOrDomain, false);
        bootoutPollsRemaining.set(targetOrDomain, scenario === 'quick-reload' ? 1 : 0);
        return { status: 0 };
      }
      if (subcommand === 'bootstrap') {
        const isGateway = plist.endsWith('com.tightbeam.gateway.plist');
        const isChat = plist.endsWith('com.tightbeam.chat.plist');
        if (scenario === 'gateway-bootstrap-fails' && isGateway) {
          return { status: 1, stderr: 'Bootstrap failed: 1' };
        }
        if (scenario === 'chat-bootstrap-fails' && isChat) {
          return { status: 1, stderr: 'Bootstrap failed: 1' };
        }
        const target = `${targetOrDomain}/${path.basename(plist, '.plist')}`;
        loaded.set(target, true);
        return { status: 0 };
      }
      if (subcommand === 'kickstart') {
        if ((scenario === 'kickstart-fails' || scenario === 'full-kickstart-fails') &&
            targetOrDomain.endsWith('/com.tightbeam.gateway')) {
          return { status: 3, stderr: 'Kickstart failed: 3' };
        }
        return { status: 0 };
      }
    }

    assert.fail(`Unexpected subprocess: ${file} ${JSON.stringify(args)}`);
  };

  globalThis.fetch = async (url) => {
    if (url.endsWith('/version')) {
      return Response.json({ server: 'tightbeam', version: 'fixture-version' });
    }
    if (url.endsWith('/chat-config.json')) {
      return Response.json({ sessionKey: 'fixture', gateway: origin });
    }
    assert.ok(url.endsWith('/api/setup-readiness'));
    return Response.json({ ready: true, lines: [] });
  };

  syncBuiltinESMExports();
} else {
  const source = fs.readFileSync(new URL('../src/setup.mjs', import.meta.url), 'utf8');

  function runScenario(scenario) {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), 'setup-launchd-kickstart-'));
    try {
      const base = path.join(home, 'state');
      const quick = path.join(home, '.local/share/tightbeam');
      const build = path.join(quick, 'builds', 'a'.repeat(40));
      const logFile = path.join(home, 'launchd.log');
      const fullMode = scenario.startsWith('full-');
      const reloadMode = !scenario.endsWith('-fresh');
      const mode = fullMode ? 'full' : 'quick';
      const origin = 'http://127.0.0.1:11373';
      const gatewayPlist = path.join(home, 'Library/LaunchAgents/com.tightbeam.gateway.plist');
      const chatPlist = path.join(home, 'Library/LaunchAgents/com.tightbeam.chat.plist');

      const write = (file, text = '', fileMode = 0o600) => {
        fs.mkdirSync(path.dirname(file), { recursive: true });
        fs.writeFileSync(file, text, { mode: fileMode });
      };

      if (reloadMode) {
        if (!fullMode) write(gatewayPlist);
        write(chatPlist);
      }
      write(path.join(home, '.local/share/tightbeam-chat/current/server/chat-server.mjs'));
      write(path.join(build, 'bin/tightbeam-gateway'));
      fs.symlinkSync(build, path.join(quick, 'current'));
      fs.mkdirSync(path.join(home, '.local/bin'));
      const cli = path.join(quick, 'current/bin/tightbeam');
      const commandLink = path.join(home, '.local/bin/tightbeam');
      fs.symlinkSync(
        fullMode ? '/opt/tightbeam/current/tightbeam/bin/tightbeam' : cli,
        commandLink,
      );
      for (const program of ['fixture', 'git', 'npm', 'curl', 'tar', 'sudo']) {
        write(path.join(home, 'bin', program), '', 0o700);
      }
      write(path.join(base, 'gateway.json'), JSON.stringify({ port: 11373 }));
      write(path.join(base, 'setup-device-token'), 'fixture-device-token');
      write(path.join(base, 'setup.json'), JSON.stringify({
        mode,
        host: 'fixture',
        advertised: reloadMode ? 'http://127.0.0.1:19999' : origin,
        chatOrigin: reloadMode ? 'http://127.0.0.1:19999' : origin,
        main: 'fixture',
        codexDisabled: false,
        ready: false,
      }));
      const registry = [{
        setup_order: 0,
        wire_name: 'fixture',
        cli_binary: 'fixture',
        providers: [{ command: 'fixture', setup: { subscription: true, key_env: 'FIXTURE_KEY' } }],
      }];
      const result = childProcess.spawnSync(process.execPath, [
        '--import', fileURLToPath(import.meta.url), '--input-type=module', '-e', source, '--',
        cli, JSON.stringify(registry), '[]', '', '--mode', mode, '--yes',
      ], {
        env: {
          HOME: home,
          TMPDIR: home,
          PATH: path.join(home, 'bin'),
          TIGHTBEAM_BASE_DIR: base,
          TIGHTBEAM_ADVERTISED_URL: origin,
          SETUP_LAUNCHD_CASE: scenario,
          SETUP_LAUNCHD_LOG: logFile,
        },
        encoding: 'utf8',
      });
      const commands = fs.existsSync(logFile)
        ? fs.readFileSync(logFile, 'utf8').trim().split('\n').filter(Boolean).map((line) => JSON.parse(line))
        : [];
      return { result, commands, gatewayPlist, chatPlist };
    } finally {
      fs.rmSync(home, { recursive: true, force: true });
    }
  }

  // Quick reload: bootout -> bootstrap -> kickstart for both gateway and chat.
  {
    const { result, commands, gatewayPlist, chatPlist } = runScenario('quick-reload');
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(commands, [
      ['launchctl', 'bootout', 'gui/1001/com.tightbeam.gateway'],
      ['launchctl', 'bootstrap', 'gui/1001', gatewayPlist],
      ['launchctl', 'kickstart', 'gui/1001/com.tightbeam.gateway'],
      ['launchctl', 'bootout', 'gui/1001/com.tightbeam.chat'],
      ['launchctl', 'bootstrap', 'gui/1001', chatPlist],
      ['launchctl', 'kickstart', 'gui/1001/com.tightbeam.chat'],
    ]);
  }

  // Quick fresh install: bootstrap -> kickstart (no bootout) for both gateway and chat.
  {
    const { result, commands, gatewayPlist, chatPlist } = runScenario('quick-fresh');
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(commands, [
      ['launchctl', 'bootstrap', 'gui/1001', gatewayPlist],
      ['launchctl', 'kickstart', 'gui/1001/com.tightbeam.gateway'],
      ['launchctl', 'bootstrap', 'gui/1001', chatPlist],
      ['launchctl', 'kickstart', 'gui/1001/com.tightbeam.chat'],
    ]);
  }

  // Full reload: sudo launchctl bootout/bootstrap/kickstart for LaunchDaemon,
  // user launchctl bootout/bootstrap/kickstart for Chat LaunchAgent.
  {
    const { result, commands, chatPlist } = runScenario('full-reload');
    assert.equal(result.status, 0, result.stderr);
    const launchctlCalls = commands.filter((cmd) => cmd[0] === 'launchctl' || cmd[1] === 'launchctl');
    assert.deepEqual(launchctlCalls, [
      ['sudo', 'launchctl', 'bootout', 'system/com.tightbeam.gateway'],
      ['sudo', 'launchctl', 'bootstrap', 'system', fullGatewayPlist],
      ['sudo', 'launchctl', 'kickstart', 'system/com.tightbeam.gateway'],
      ['launchctl', 'bootout', 'gui/1001/com.tightbeam.chat'],
      ['launchctl', 'bootstrap', 'gui/1001', chatPlist],
      ['launchctl', 'kickstart', 'gui/1001/com.tightbeam.chat'],
    ]);
  }

  // Full fresh install: sudo launchctl bootstrap/kickstart for LaunchDaemon,
  // user launchctl bootstrap/kickstart for Chat LaunchAgent (no bootout).
  {
    const { result, commands, chatPlist } = runScenario('full-fresh');
    assert.equal(result.status, 0, result.stderr);
    const launchctlCalls = commands.filter((cmd) => cmd[0] === 'launchctl' || cmd[1] === 'launchctl');
    assert.deepEqual(launchctlCalls, [
      ['sudo', 'launchctl', 'bootstrap', 'system', fullGatewayPlist],
      ['sudo', 'launchctl', 'kickstart', 'system/com.tightbeam.gateway'],
      ['launchctl', 'bootstrap', 'gui/1001', chatPlist],
      ['launchctl', 'kickstart', 'gui/1001/com.tightbeam.chat'],
    ]);
  }

  // Gateway bootstrap failure: kickstart is never called.
  {
    const { result, commands, gatewayPlist } = runScenario('gateway-bootstrap-fails');
    assert.equal(result.status, 1);
    assert.match(result.stderr, /launchctl bootstrap of gui\/1001\/com\.tightbeam\.gateway failed with status 1/);
    assert.deepEqual(commands, [
      ['launchctl', 'bootout', 'gui/1001/com.tightbeam.gateway'],
      ['launchctl', 'bootstrap', 'gui/1001', gatewayPlist],
    ]);
  }

  // Chat bootstrap failure: chat kickstart is never called.
  {
    const { result, commands, gatewayPlist, chatPlist } = runScenario('chat-bootstrap-fails');
    assert.equal(result.status, 1);
    assert.match(result.stderr, /launchctl bootstrap of gui\/1001\/com\.tightbeam\.chat failed with status 1/);
    assert.deepEqual(commands, [
      ['launchctl', 'bootout', 'gui/1001/com.tightbeam.gateway'],
      ['launchctl', 'bootstrap', 'gui/1001', gatewayPlist],
      ['launchctl', 'kickstart', 'gui/1001/com.tightbeam.gateway'],
      ['launchctl', 'bootout', 'gui/1001/com.tightbeam.chat'],
      ['launchctl', 'bootstrap', 'gui/1001', chatPlist],
    ]);
  }

  // Bootout wait failure (unreadable state): neither bootstrap nor kickstart is called.
  {
    const { result, commands } = runScenario('bootout-wait-fails');
    assert.equal(result.status, 1);
    assert.match(result.stderr, /Could not read launchctl state for gui\/1001\/com\.tightbeam\.gateway \(status 1\)/);
    assert.deepEqual(commands, [
      ['launchctl', 'bootout', 'gui/1001/com.tightbeam.gateway'],
    ]);
  }

  // Quick kickstart failure: setup fails cleanly.
  {
    const { result, commands, gatewayPlist } = runScenario('kickstart-fails');
    assert.equal(result.status, 1);
    assert.match(result.stderr, /launchctl failed: exit status 3/);
    assert.deepEqual(commands, [
      ['launchctl', 'bootout', 'gui/1001/com.tightbeam.gateway'],
      ['launchctl', 'bootstrap', 'gui/1001', gatewayPlist],
      ['launchctl', 'kickstart', 'gui/1001/com.tightbeam.gateway'],
    ]);
  }

  // Full kickstart failure: setup fails cleanly via sudo error handling.
  {
    const { result, commands } = runScenario('full-kickstart-fails');
    assert.equal(result.status, 1);
    assert.match(result.stderr, /sudo failed: exit status 3/);
    const launchctlCalls = commands.filter((cmd) => cmd[0] === 'launchctl' || cmd[1] === 'launchctl');
    assert.deepEqual(launchctlCalls, [
      ['sudo', 'launchctl', 'bootout', 'system/com.tightbeam.gateway'],
      ['sudo', 'launchctl', 'bootstrap', 'system', fullGatewayPlist],
      ['sudo', 'launchctl', 'kickstart', 'system/com.tightbeam.gateway'],
    ]);
  }
}
