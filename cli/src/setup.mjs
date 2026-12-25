import { spawnSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createInterface } from 'node:readline';
import { setTimeout as delay } from 'node:timers/promises';

const [cli, encodedRegistry, antigravityReleases, antigravityRuntime, ...args] = process.argv.slice(1);
const registry = JSON.parse(encodedRegistry);
const home = os.homedir();
const base = process.env.TIGHTBEAM_BASE_DIR ?? process.env.TIGHTBEAM_HOME ?? path.join(home, '.tightbeam');
const receiptPath = path.join(base, 'setup.json');
const mac = process.platform === 'darwin';
const account = os.userInfo();
const interactiveWelcome = Boolean(process.stdin.isTTY && process.stdout.isTTY);
const chatRoot = path.join(home, '.local/share/tightbeam-chat');
const chatCurrent = path.join(chatRoot, 'current');
const root = '/opt/tightbeam';
const quickRoot = path.join(home, '.local/share/tightbeam');
const chatUrl = 'http://127.0.0.1:4178';
const env = { ...process.env, TIGHTBEAM_BASE_DIR: base };
for (const key of ['TIGHTBEAM_TOKEN', 'TIGHTBEAM_GATEWAY_URL', 'TIGHTBEAM_URL', 'TIGHTBEAM_SESSION', 'TIGHTBEAM_SESSION_FILE']) delete env[key];

function command(file, args, options = {}) {
  return spawnSync(file, args, { env, encoding: 'utf8', ...options });
}

// Node errors and subprocess output can contain paths, arguments, and secrets.
function errorReason(error) {
  const kind = {
    Error: 'Error', TypeError: 'TypeError', SyntaxError: 'SyntaxError',
    TimeoutError: 'TimeoutError', AbortError: 'AbortError',
  };
  const name = Object.hasOwn(kind, error?.name) ? kind[error.name] : 'Error';
  const code = error?.cause?.code ?? error?.code;
  return typeof code === 'string' && /^(?:E[A-Z0-9]+|(?:ERR|UND_ERR)_[A-Z0-9_]+)$/.test(code)
    ? `${name} (${code})`
    : name;
}

function commandFailure(result) {
  if (result.error) return errorReason(result.error);
  if (result.signal) return `signal ${result.signal}`;
  return `exit status ${result.status}`;
}

class CommandError extends Error {}

function run(file, args, options = {}) {
  const result = command(file, args, { stdio: 'inherit', ...options });
  if (result.status !== 0) {
    throw new CommandError(`${path.basename(file)} failed: ${commandFailure(result)}`);
  }
  return result.stdout;
}

function available(file) {
  for (const directory of (env.PATH ?? '').split(path.delimiter)) {
    if (!path.isAbsolute(directory)) continue;
    try {
      const candidate = path.join(directory, file);
      fs.accessSync(candidate, fs.constants.X_OK);
      if (fs.statSync(candidate).isFile()) return candidate;
    } catch (error) {
      if (!['ENOENT', 'ENOTDIR', 'EACCES', 'EPERM'].includes(error.code)) {
        console.error(`Could not probe PATH: ${errorReason(error)}`);
      }
    }
  }
}

function welcomePending(file, onboardingEnv) {
  const result = command(file, ['onboard', '--first-run', '--check'], { cwd: home, env: onboardingEnv });
  // The first-run probe uses exit 1 both for ineligibility and for read failures.
  // Keep only known error kinds from its diagnostics, never the attached text.
  const stderr = result.stderr?.trim();
  const safeKinds = new Set([
    'NotUnicode', 'NotFound', 'PermissionDenied', 'NotADirectory', 'FilesystemLoop',
    'ReadOnlyFilesystem', 'DatabaseBusy', 'DatabaseLocked', 'SystemIoFailure',
    'DatabaseCorrupt', 'CannotOpen', 'NotADatabase', 'Unknown',
    'InvalidColumnType', 'FromSqlConversionFailure', 'InvalidColumnIndex', 'InvalidColumnName',
  ]);
  const readFailure = stderr?.match(/^first-run probe: could not (?:read [A-Z_]+|check completion marker|read bootstrap receipt|check database) \(([A-Za-z]+)\):/m);
  const decodeFailure = stderr?.match(/^first-run probe: could not decode bootstrap receipt: ([A-Za-z]+)\b/m);
  const kind = readFailure?.[1] ?? decodeFailure?.[1];
  const cause = safeKinds.has(kind) ? kind : undefined;
  if (cause || (result.status !== 0 && (result.status !== 1 || stderr))) {
    console.error(`Could not check Tour Guide welcome: ${cause ?? commandFailure(result)}`);
  }
  return result.status === 0;
}

function jsonFile(filename) {
  try {
    return JSON.parse(fs.readFileSync(filename, 'utf8'));
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
  }
}

function options() {
  let mode;
  let yes = false;
  let dryRun = false;
  for (let index = 0; index < args.length; index++) {
    switch (args[index]) {
      case '--mode':
        if (mode !== undefined) throw new Error('Specify --mode once.');
        mode = args[++index];
        if (!['quick', 'full'].includes(mode)) throw new Error('Choose --mode quick or --mode full.');
        break;
      case '--yes': yes = true; break;
      case '--dry-run': dryRun = true; break;
      default: throw new Error('Usage: tightbeam setup [--mode quick|full] [--yes] [--dry-run]');
    }
  }
  return { mode, yes, dryRun };
}

// Use one reader for both questions, including when answers are piped.
async function ask(iterator, prompt) {
  console.log(prompt);
  return (await iterator.next()).value?.trim().toLowerCase();
}

// BEGIN launchd-reload
// launchctl bootout can return before the old job has left the domain, for
// example while a browser still holds a Chat connection open. Bootstrapping the
// same label too early fails with status 5 (Input/output error). Wait a bounded
// time for the label to disappear, then bootstrap; after a reload, retry a
// status-5 bootstrap once. loaded() throws when launchctl's state is unreadable.
// Kickstart after bootstrap because macOS 15 can leave RunAtLoad jobs pending
// in a speculative state instead of spawning them.
function bootstrapLaunchd({ target, reload, bootout, loaded, bootstrap, kickstart, sleep, now, waitMs = 30000, pollMs = 250 }) {
  if (reload) {
    bootout();
    const deadline = now() + waitMs;
    while (loaded()) {
      if (now() >= deadline) {
        throw new Error(`launchctl still had ${target} loaded ${Math.round(waitMs / 1000)} s after bootout; stop it and run setup again.`);
      }
      sleep(pollMs);
    }
  }
  let result = bootstrap();
  if (reload && result.status === 5) {
    sleep(pollMs);
    result = bootstrap();
  }
  if (result.status !== 0) {
    const detail = result.stderr?.trim() ? `: ${result.stderr.trim()}` : '';
    throw new Error(`launchctl bootstrap of ${target} failed with status ${result.status}${detail}`);
  }
  kickstart();
}
// END launchd-reload

function sleepSync(milliseconds) {
  Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, milliseconds);
}

function service(kind, mode) {
  const system = mode === 'full' && kind === 'gateway';
  const linuxName = kind === 'gateway' ? 'tightbeam' : 'tightbeam-chat';
  const label = `com.tightbeam.${kind}`;
  const domain = system ? 'system' : `gui/${account.uid}`;
  const file = mac
    ? path.join(system ? '/Library/LaunchDaemons' : path.join(home, 'Library/LaunchAgents'), `${label}.plist`)
    : path.join(system ? '/etc/systemd/system' : path.join(home, '.config/systemd/user'), `${linuxName}.service`);
  const execute = (program, args, options) => system
    ? run('sudo', [program, ...args], options)
    : run(program, args, options);
  const systemctl = system ? [] : ['--user'];
  return {
    file,
    active: () => mac
      ? command('launchctl', ['print', `${domain}/${label}`]).status === 0
      : command('systemctl', [...systemctl, 'is-active', '--quiet', linuxName]).status === 0,
    enabled: () => mac
      ? fs.existsSync(file)
      : command('systemctl', [...systemctl, 'is-enabled', '--quiet', linuxName]).status === 0,
    install(contents, scratch, reload) {
      const target = `${domain}/${label}`;
      // launchctl print exits 113 ("Could not find service") once the label is
      // gone; any other failure means its state is unknown, so stop rather than guess.
      const loaded = () => {
        const state = command('launchctl', ['print', target]);
        if (state.status === 0) return true;
        if (state.status === 113 || /Could not find service/i.test(`${state.stdout ?? ''}${state.stderr ?? ''}`)) return false;
        throw new Error(`Could not read launchctl state for ${target} (status ${state.status ?? state.error?.code ?? 'unknown'}).`);
      };
      if (mac && reload) execute('launchctl', ['bootout', target]);
      if (system) {
        const source = path.join(scratch, path.basename(file));
        fs.writeFileSync(source, contents);
        execute('install', ['-m', '0644', source, file]);
      } else {
        fs.mkdirSync(path.dirname(file), { recursive: true });
        fs.writeFileSync(file, contents);
      }
      if (mac) {
        bootstrapLaunchd({
          target,
          // The bootout above already ran for a reload; only wait for it here.
          reload,
          bootout: () => {},
          loaded,
          bootstrap: () => system
            ? command('sudo', ['launchctl', 'bootstrap', domain, file], { stdio: ['inherit', 'inherit', 'pipe'] })
            : command('launchctl', ['bootstrap', domain, file], { stdio: ['inherit', 'inherit', 'pipe'] }),
          kickstart: () => execute('launchctl', ['kickstart', target]),
          sleep: sleepSync,
          now: Date.now,
        });
      } else {
        execute('systemctl', [...systemctl, 'daemon-reload']);
        execute('systemctl', [...systemctl, 'enable', '--now', linuxName]);
        if (reload) execute('systemctl', [...systemctl, 'restart', linuxName]);
      }
    },
    start() {
      if (mac) execute('launchctl', ['kickstart', `${domain}/${label}`]);
      else execute('systemctl', [...systemctl, 'enable', '--now', linuxName]);
    },
    remove() {
      if (mac) {
        if (this.active()) execute('launchctl', ['bootout', `${domain}/${label}`]);
        execute('rm', ['-f', file]);
      } else {
        if (this.active() || this.enabled()) execute('systemctl', [...systemctl, 'disable', '--now', linuxName]);
        execute('rm', ['-f', file]);
        execute('systemctl', [...systemctl, 'daemon-reload']);
      }
    },
  };
}

function serviceContents(kind, mode, binary, args, variables, workingDir) {
  const system = kind === 'gateway' && mode === 'full';
  if (mac) {
    const xml = (value) => String(value).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    const string = (value) => `<string>${xml(value)}</string>`;
    const logBase = path.join(base, kind);
    return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key>${string(`com.tightbeam.${kind}`)}
${system ? `<key>UserName</key>${string(account.username)}` : ''}
<key>ProgramArguments</key><array>${[binary, ...args].map(string).join('')}</array>
<key>WorkingDirectory</key>${string(workingDir)}
<key>EnvironmentVariables</key><dict>
${Object.entries(variables).map(([key, value]) => `<key>${key}</key>${string(value)}`).join('\n')}
</dict>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
<key>ExitTimeOut</key><integer>120</integer>
<key>StandardOutPath</key>${string(`${logBase}.log`)}
<key>StandardErrorPath</key>${string(`${logBase}.err.log`)}
</dict></plist>
`;
  }

  const literal = (value) => JSON.stringify(value.replaceAll('%', '%%'));
  const execArg = (value) => literal(value.replaceAll('$', '$$'));
  return `[Unit]
Description=Tightbeam ${kind}
${system ? 'Wants=network-online.target\nAfter=network-online.target' : ''}
[Service]
Type=exec
${system ? `User=${account.uid}\nGroup=${account.gid}` : ''}
WorkingDirectory=${workingDir.replaceAll('%', '%%')}
ExecStart=${[binary, ...args].map(execArg).join(' ')}
${Object.entries(variables).map(([key, value]) => `Environment=${literal(`${key}=${value}`)}`).join('\n')}
Restart=on-failure
RestartSec=5s
TimeoutStopSec=120s
OOMPolicy=continue

[Install]
WantedBy=${system ? 'multi-user.target' : 'default.target'}
`;
}

function download(url, destination) {
  try {
    run('curl', ['--fail', '--silent', '--show-error', '--location', '--max-time', '300', '--output', destination, url]);
  } catch (error) {
    throw new Error(`Could not download ${url}: ${error.message}`);
  }
}

function checksumEntries(file) {
  return fs.readFileSync(file, 'utf8').split(/\r?\n/)
    .map((line) => line.match(/^([0-9a-f]{64})\s+\*?(.+)$/))
    .filter(Boolean);
}

function fetchChatPackage(scratch) {
  const releases = 'https://github.com/clickety-clacks/tightbeam-chat/releases';
  const sums = path.join(scratch, 'chat-SHA256SUMS');
  download(`${releases}/latest/download/SHA256SUMS`, sums);
  const packages = checksumEntries(sums).filter((entry) =>
    /^tightbeam-chat-v\d+\.\d+\.\d+\.tar\.gz$/.test(entry[2]));
  if (packages.length !== 1) throw new Error('The Chat release must provide one package checksum.');
  const [, expected, name] = packages[0];
  const tag = name.slice('tightbeam-chat-'.length, -'.tar.gz'.length);
  const file = path.join(scratch, name);
  download(`${releases}/download/${tag}/${name}`, file);
  const digest = createHash('sha256').update(fs.readFileSync(file)).digest('hex');
  if (digest !== expected) throw new Error('Tightbeam Chat package checksum mismatch.');
  return { file, digest, tag };
}

// macOS keeps this layout: Chat's updater and release watcher are systemd-only.
function installChat(scratch) {
  const { file, digest } = fetchChatPackage(scratch);
  const destination = path.join(chatRoot, `sha256-${digest}`);
  if (!fs.existsSync(destination)) {
    fs.mkdirSync(chatRoot, { recursive: true });
    const staging = fs.mkdtempSync(path.join(chatRoot, '.stage-'));
    try {
      run('tar', ['-xzf', file, '-C', staging]);
      fs.renameSync(staging, destination);
    } finally {
      fs.rmSync(staging, { recursive: true, force: true });
    }
  }
  selectLink(chatCurrent, destination);
}

const chatReleases = path.join(chatRoot, 'releases');
const chatServerEnv = path.join(home, '.config/tightbeam-chat/server.env');
const chatWatchTimer = path.join(home, '.config/systemd/user/tightbeam-chat-release-watch.timer');

function envFileContents(variables) {
  const quote = (value) => `"${String(value).replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"`;
  return `${Object.entries(variables).map(([key, value]) => `${key}=${quote(value)}`).join('\n')}\n`;
}

// True when Chat already sits on the updater's layout with its release watcher.
function chatManaged() {
  try {
    const target = path.resolve(chatRoot, fs.readlinkSync(chatCurrent));
    return target.startsWith(`${chatReleases}${path.sep}`) && fs.existsSync(path.join(chatCurrent, 'server/chat-server.mjs')) &&
      fs.existsSync(chatWatchTimer) && fs.existsSync(chatServerEnv);
  } catch {
    return false;
  }
}

// Linux: install Chat the way Chat's own updater does (releases/<tag>, the
// packaged unit and the hourly release watcher) by running the verified
// bundle's updater, so a setup-made Chat updates itself. An older setup-made
// Chat (sha256-<digest> layout, setup's own unit) is moved onto that path and
// put back if the updater fails.
function installManagedChat(scratch, variables, service) {
  const { file, tag } = fetchChatPackage(scratch);
  const bundle = path.join(scratch, 'chat-bundle');
  fs.mkdirSync(bundle);
  run('tar', ['-xzf', file, '-C', bundle]);

  // The packaged units run `node` from PATH and ~/.local/bin/node.
  const nodeLink = path.join(home, '.local/bin/node');
  if (!fs.existsSync(nodeLink)) {
    fs.mkdirSync(path.dirname(nodeLink), { recursive: true });
    fs.rmSync(nodeLink, { force: true });
    fs.symlinkSync(process.execPath, nodeLink);
  }

  const contents = envFileContents({
    PATH: [path.dirname(process.execPath), '/usr/local/bin', '/usr/bin', '/bin'].join(path.delimiter),
    ...variables,
  });
  const envChanged = !fs.existsSync(chatServerEnv) || fs.readFileSync(chatServerEnv, 'utf8') !== contents;
  fs.mkdirSync(path.dirname(chatServerEnv), { recursive: true });
  fs.writeFileSync(chatServerEnv, contents, { mode: 0o600 });

  const packagedUnit = fs.readFileSync(path.join(bundle, 'packaging/tightbeam-chat.service'), 'utf8');
  const oldUnit = fs.existsSync(service.file) ? fs.readFileSync(service.file, 'utf8') : undefined;
  const oldLink = linkTarget(chatCurrent);
  const legacyLink = oldLink !== undefined &&
    !path.resolve(chatRoot, oldLink).startsWith(`${chatReleases}${path.sep}`);
  const legacyUnit = oldUnit !== undefined && oldUnit !== packagedUnit;
  const migrate = legacyLink || legacyUnit;
  const systemctl = (...args) => command('systemctl', ['--user', ...args], { stdio: 'inherit' });
  if (migrate) {
    systemctl('disable', '--now', 'tightbeam-chat');
    if (legacyUnit) fs.rmSync(service.file, { force: true });
    if (legacyLink) fs.rmSync(chatCurrent, { force: true });
    systemctl('daemon-reload');
  }
  try {
    run(process.execPath, [path.join(bundle, 'bin/update-chat-release.mjs'), 'install', tag]);
  } catch (error) {
    if (migrate) {
      if (legacyLink) {
        fs.rmSync(chatCurrent, { force: true });
        selectLink(chatCurrent, oldLink);
      }
      if (legacyUnit) fs.writeFileSync(service.file, oldUnit);
      systemctl('daemon-reload');
      systemctl('enable', '--now', 'tightbeam-chat');
    }
    throw error;
  }
  if (!migrate && envChanged) systemctl('restart', 'tightbeam-chat');
}

function linkTarget(link) {
  try {
    return fs.readlinkSync(link);
  } catch (error) {
    if (error.code === 'EINVAL') throw new Error(`An unmanaged file already exists. ${errorReason(error)}.`);
    if (error.code !== 'ENOENT') throw new Error(`Could not read setup link: ${errorReason(error)}`);
  }
}

function selectLink(link, target) {
  fs.mkdirSync(path.dirname(link), { recursive: true });
  const staging = `${link}.setup-${randomUUID()}`;
  try {
    fs.symlinkSync(target, staging);
    fs.renameSync(staging, link);
  } finally {
    fs.rmSync(staging, { force: true });
  }
}

function installQuick(payload, release) {
  const builds = path.join(quickRoot, 'builds');
  const target = path.join(builds, release.commit);
  fs.mkdirSync(builds, { recursive: true });
  if (!fs.existsSync(target)) {
    const staging = fs.mkdtempSync(path.join(builds, '.stage-'));
    try {
      fs.cpSync(payload, staging, { recursive: true, verbatimSymlinks: true });
      fs.renameSync(staging, target);
    } finally {
      fs.rmSync(staging, { recursive: true, force: true });
    }
  }
  selectLink(path.join(quickRoot, 'current'), target);
}

function appArmorProfile(bwrap) {
  return `abi <abi/4.0>,\ninclude <tunables/global>\n\nprofile bwrap ${JSON.stringify(bwrap)} flags=(unconfined) {\n  userns,\n  include if exists <local/bwrap>\n}\n`;
}

function shellQuote(value) {
  return "'" + value.replaceAll("'", "'\\''") + "'";
}

function primaryAddress() {
  return Object.values(os.networkInterfaces()).flat().find(
    (item) => item.family === 'IPv4' && !item.internal,
  )?.address ?? os.hostname();
}

async function stageGateway(scratch, release, activate) {
  const platform = mac ? 'darwin-aarch64' : 'linux-x86_64';
  const version = release.tag.match(/^v([^+]+)/)[1];
  const name = `tightbeam-${version}-${platform}-${release.commit.slice(0, 7)}.tgz`;
  const directory = env.TIGHTBEAM_SETUP_RELEASE_DIR ?? scratch;
  const provenance = path.join(directory, 'release-provenance.json');
  const checksums = path.join(directory, 'SHA256SUMS');
  const file = path.resolve(directory, name);
  if (directory === scratch) {
    const url = `https://github.com/clickety-clacks/tightbeam/releases/download/${release.tag}`;
    download(`${url}/SHA256SUMS`, checksums);
    download(`${url}/release-provenance.json`, provenance);
    download(`${url}/${name}`, file);
  }
  const identity = jsonFile(provenance);
  if (identity?.commit !== release.commit || identity.tag !== release.tag) {
    throw new Error('The verified installation package must match the running Tightbeam release.');
  }
  const digest = createHash('sha256').update(fs.readFileSync(file)).digest('hex');
  const selector = path.join(path.dirname(cli), 'tightbeam-select');
  const sudo = (args) => run('sudo', [process.execPath, selector, ...args]);
  sudo(['stage', '--root', root, '--package', file, '--checksums', path.resolve(checksums),
    '--provenance', path.resolve(provenance)]);
  activate();
  sudo(['select', '--root', root, '--build', `sha256-${digest}`, '--base-dir', base]);
}

async function getJson(url, token, timeout = 1500, reportFailure) {
  try {
    const response = await fetch(url, {
      headers: token ? { Authorization: `Bearer ${token}` } : {},
      signal: AbortSignal.timeout(timeout),
    });
    if (response.ok) return await response.json();
    reportFailure(`HTTP ${response.status}`);
  } catch (error) {
    reportFailure(errorReason(error));
  }
}

async function waitFor(read, message) {
  const attempts = 120;
  let failure;
  for (let attempt = 0; attempt < attempts; attempt++) {
    const result = await read((reason) => { failure = reason; });
    if (result) return result;
    await delay(500);
  }
  throw new Error(`${message} (${attempts} attempts${failure ? `; last observed failure: ${failure}` : ''})`);
}

function providerActions(host, variables, receipt) {
  return registry.filter((row) => row.setup_order != null)
    .sort((a, b) => a.setup_order - b.setup_order)
    .flatMap((row) => {
      const entry = row.providers?.find(({ setup }) =>
        setup && (!setup.endpoint_env || env[setup.endpoint_env]));
      if (!entry) return [];
      const harness = row.wire_name;
      const { key_env: key, subscription, daemon_credential, endpoint_env, native, enable_env,
        platforms, metadata: file = 'credential.json' } = entry.setup;
      const enabled = enable_env ? variables[enable_env] === 'true' : row.enabled !== false;
      if (native ? !enabled || !platforms.includes(`${process.platform}-${process.arch}`) :
        !available(row.cli_binary)) return [];
      const metadata = native ? undefined : jsonFile(path.join(base, 'homes', host, harness, '.tightbeam', file));
      return [{
        harness, enabled, provider: entry.command, key, subscription, daemon_credential, native,
        endpoint: endpoint_env && env[endpoint_env], endpointEnv: endpoint_env, namespaceEnv: row.setup_namespace_env,
        needed: native ? receipt?.nativeOnboarded?.[harness] !== true :
          !metadata?.onboarded || metadata.terminal === true,
      }];
    });
}

function provisionAntigravity() {
  const root = path.join(path.resolve(base), 'antigravity');
  const pins = Object.fromEntries(JSON.parse(antigravityReleases).map((pin) => [pin.sha256, pin]));
  const releases = Object.fromEntries(Object.values(pins).filter(({ url }) => url)
    .map((pin) => [pin.platform, pin]));
  run('/usr/bin/python3', ['-I', '-c', antigravityRuntime, 'provision', JSON.stringify({
    binary: path.join(root, 'agy'), home: path.join(root, 'home'), pins, releases,
  })]);
}

async function postSetup(origin, route, body, token) {
  let response;
  try {
    response = await fetch(`${origin}${route}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}) },
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(15000),
    });
  } catch (error) {
    if (error?.name === 'TimeoutError') throw new Error('Tightbeam did not answer the local Chat setup request.');
    throw new Error('Chat setup could not connect to the local gateway.');
  }
  const result = await response.json().catch(() => ({}));
  return { ok: response.ok, code: result?.error?.code, result };
}

async function pairFirstUser(localOrigin, deviceId, claimedName) {
  const { ok, code, result } = await postSetup(localOrigin, '/api/setup/device', { deviceId, claimedName });
  if (code === 'pair_pending') {
    throw new Error('An administrator already exists. Approve the local Chat device and rerun setup.');
  }
  if (!ok || !result.token || !result.userId) throw new Error('Could not pair the local Chat client.');
  return result;
}

async function setup() {
  const flags = options();
  let { mode } = flags;
  const reader = createInterface({ input: process.stdin, terminal: false, crlfDelay: Infinity });
  const answers = reader[Symbol.asyncIterator]();
  try {
    if (!mode) {
      mode = await ask(answers, 'Choose quick or full');
      if (!['quick', 'full'].includes(mode)) return;
    }

    const receipt = jsonFile(receiptPath);
    if (account.uid === 0) throw new Error('Run setup from your ordinary user account. Full setup requests sudo when needed.');
    if (!mac && process.platform !== 'linux') throw new Error('Setup supports macOS and Linux.');
    if (!path.isAbsolute(base) || /[\r\n]/.test(base)) throw new Error('Use an absolute Tightbeam base directory.');
    if (receipt && !['quick', 'full'].includes(receipt.mode)) throw new Error('The setup receipt has an unknown service mode.');
    if (!receipt && fs.existsSync(path.join(base, 'state.db'))) {
      throw new Error('This base directory already contains a Tightbeam installation managed outside setup.');
    }
    if (receipt?.mode === 'full' && mode === 'quick') throw new Error('This installation uses full mode. Run setup in full mode.');

    const host = receipt?.host ?? env.TIGHTBEAM_LOCAL_HOST_NAME ?? os.hostname();
    if (!host || host.includes('/') || ['.', '..'].includes(host)) throw new Error('Choose a valid local host name.');
    const port = Number(receipt?.port ?? env.TIGHTBEAM_PORT ?? '11373');
    if (!Number.isInteger(port) || port <= 0 || port > 65535) throw new Error('Choose a valid gateway port.');
    const localOrigin = `http://127.0.0.1:${port}`;
    const advertised = mode === 'quick' ? localOrigin
      : env.TIGHTBEAM_ADVERTISED_URL ?? (receipt?.mode === 'full' ? receipt.advertised : undefined) ?? `http://${primaryAddress()}:${port}`;
    const advertisedOrigin = new URL(advertised.replace(/^ws/, 'http')).origin;
    const chatOrigin = localOrigin;
    const chatMapFile = mode === 'full' ? path.join(base, 'setup-chat-gateways.json') : undefined;
    const aliases = advertisedOrigin === localOrigin ? [] : [advertisedOrigin];
    const chatMap = chatMapFile && { version: 1, gateways: [{ origin: localOrigin, baseDir: base, aliases }] };
    const writeChatMap = chatMapFile && JSON.stringify(jsonFile(chatMapFile)) !== JSON.stringify(chatMap);
    const version = run(cli, ['--version'], { stdio: 'pipe' }).trim();
    const upgrade = receipt?.mode === 'quick' && mode === 'full';
    const gateway = service('gateway', mode);
    const quickGateway = service('gateway', 'quick');
    const chat = service('chat', 'quick');
    const payload = path.resolve(path.dirname(cli), '..');
    const release = jsonFile(path.join(payload, 'setup-build.json'));
    const tag = release?.tag;
    const versionChanged = Boolean(receipt?.tag && receipt.tag !== tag);
    if (receipt?.mode === 'full' && versionChanged) {
      throw new Error('Back up and upgrade the existing full installation using the Tightbeam upgrade procedure at https://github.com/clickety-clacks/tightbeam/blob/main/docs/UPGRADE.md.');
    }
    if (upgrade && versionChanged) {
      throw new Error('Run tightbeam setup --mode quick with this release before converting your installation to full mode.');
    }
    const stage = mode === 'full' && (receipt?.mode !== 'full' ||
      !fs.existsSync(path.join(root, 'current/tightbeam/bin/tightbeam-gateway')));
    const credentials = path.join(base, 'setup-device-token');
    const needsPair = !fs.existsSync(credentials);
    const needsMain = !receipt?.main;
    const stableBin = mode === 'full' ? path.join(root, 'current/tightbeam/bin') : path.join(quickRoot, 'current/bin');
    const binary = path.join(stableBin, 'tightbeam-gateway');
    const quickLink = path.join(quickRoot, 'current');
    const quickPayload = release && path.join(quickRoot, 'builds', release.commit);
    const stageQuick = mode === 'quick' &&
      (!quickPayload || linkTarget(quickLink) !== quickPayload || !fs.existsSync(binary));
    const commandLink = path.join(home, '.local/bin/tightbeam');
    const targetCli = path.join(stableBin, 'tightbeam');
    const currentCommand = linkTarget(commandLink);
    if (currentCommand && ![path.join(root, 'current/tightbeam/bin/tightbeam'),
      path.join(quickRoot, 'current/bin/tightbeam')].includes(currentCommand)) {
      throw new Error(`An unmanaged Tightbeam command already exists at ${commandLink}.`);
    }
    const linkCli = currentCommand !== targetCli;

    const variables = {
      HOME: home,
      PATH: env.PATH,
      TIGHTBEAM_BASE_DIR: base,
      TIGHTBEAM_LOCAL_HOST_NAME: host,
      TIGHTBEAM_PORT: String(port),
      TIGHTBEAM_ADVERTISED_URL: advertised,
    };
    if (mode === 'quick') variables.TIGHTBEAM_LOOPBACK_ONLY = 'true';
    if (receipt?.defaultHarness) variables.TIGHTBEAM_DEFAULT_HARNESS = receipt.defaultHarness;
    for (const key of ['TIGHTBEAM_DEFAULT_HARNESS', 'TIGHTBEAM_DEFAULT_MODEL', 'TIGHTBEAM_DEFAULT_EFFORT',
      'TIGHTBEAM_DEFAULT_CONTEXT', 'TIGHTBEAM_CREDENTIALS_DIRECTORY', 'CODEX_PATH']) {
      if (env[key]) variables[key] = env[key];
    }
    // Prefer a Codex CLI already installed on this machine. Without CODEX_PATH,
    // codex-acp runs the copy bundled with the adapter.
    if (!variables.CODEX_PATH) {
      const installedCodex = available('codex');
      if (installedCodex) variables.CODEX_PATH = installedCodex;
    }
    const antigravity = Object.fromEntries([
      'TIGHTBEAM_ANTIGRAVITY_INTERACTIVE', 'TIGHTBEAM_ANTIGRAVITY_CLI', 'TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME',
    ].flatMap((key) => {
      const value = env[key] ?? receipt?.antigravity?.[key];
      return value ? [[key, value]] : [];
    }));
    if (antigravity.TIGHTBEAM_ANTIGRAVITY_INTERACTIVE === 'true' &&
      Boolean(antigravity.TIGHTBEAM_ANTIGRAVITY_CLI) !== Boolean(antigravity.TIGHTBEAM_ANTIGRAVITY_NATIVE_HOME)) {
      throw new Error('Set both Antigravity legacy paths or let Tightbeam manage both.');
    }
    const antigravityChanged = JSON.stringify(receipt?.antigravity ?? {}) !== JSON.stringify(antigravity);
    const antigravityOptIn = env.TIGHTBEAM_ANTIGRAVITY_INTERACTIVE === 'true';
    Object.assign(variables, antigravity);

    const gatewayActive = gateway.active();
    const startGateway = !gatewayActive || !gateway.enabled();
    const installChatPackage = mac
      ? !fs.existsSync(path.join(chatCurrent, 'server/chat-server.mjs'))
      : !chatManaged();
    const chatConfigChanged = !receipt?.main || receipt.advertised !== advertised;
    const chatActive = chat.active();
    const chatVariables = (main, admin) => ({
      TIGHTBEAM_BASE_DIR: base,
      CHAT_PUBLIC_ORIGIN: chatUrl, CHAT_DEFAULT_GATEWAY_ORIGIN: chatOrigin, CHAT_DEFAULT_SESSION_KEY: main,
      CHAT_DEFAULT_PRINCIPAL_KEY: admin,
      ...(chatMapFile ? { CHAT_GATEWAY_MAP_FILE: chatMapFile } : {}),
    });
    const chatFile = (main, admin) => serviceContents('chat', 'quick', process.execPath,
      ['--preserve-symlinks-main', path.join(chatCurrent, 'server/chat-server.mjs')],
      { HOME: home, PATH: env.PATH, ...chatVariables(main, admin) }, chatCurrent);
    const writeChat = chatConfigChanged || !fs.existsSync(chat.file) || receipt?.chatOrigin !== chatOrigin || writeChatMap;
    const startChat = !chatActive || !chat.enabled();
    const providers = providerActions(host, variables, antigravityChanged ? undefined : receipt);
    const enabledProviders = providers.filter(({ enabled }) => enabled);
    const withoutKeys = providers.filter(({ key, needed, subscription, daemon_credential, endpoint }) =>
      needed && !env[key] && !endpoint &&
      !(daemon_credential && env.TIGHTBEAM_CREDENTIALS_DIRECTORY) &&
      !(subscription && process.stdin.isTTY));
    const eligible = providers.filter((provider) => !withoutKeys.includes(provider));
    const pending = eligible.filter(({ needed, native }) => needed && (!native || antigravityOptIn));
    const onboardingEnv = {
      ...env,
      TIGHTBEAM_CHAT_URL: chatUrl,
      CHAT_PUBLIC_ORIGIN: chatUrl,
    };
    if (chatMapFile) onboardingEnv.CHAT_GATEWAY_MAP_FILE = chatMapFile;
    else delete onboardingEnv.CHAT_GATEWAY_MAP_FILE;
    const needsFirstRun = welcomePending(cli, onboardingEnv);
    const bwrap = available('bwrap');
    const canBubblewrap = () => command(bwrap, ['--unshare-net', '--ro-bind', '/', '/', '/bin/true']).status === 0;
    const readSysctl = (key) => command('sysctl', ['-n', key]).stdout?.trim();
    const namespaceProvider = enabledProviders.find(({ namespaceEnv }) => namespaceEnv);
    const checkNamespaces = !mac && Boolean(namespaceProvider);
    const sandboxUnavailable = checkNamespaces && (!bwrap || !canBubblewrap());
    const needsAppArmor = sandboxUnavailable && bwrap &&
      readSysctl('kernel.apparmor_restrict_unprivileged_userns') === '1';
    const usernsLimit = sandboxUnavailable && bwrap && [
      'kernel.unprivileged_userns_clone', 'user.max_user_namespaces',
    ].find((key) => readSysctl(key) === '0');
    const namespaceFix = mode === 'full' && Boolean(needsAppArmor || usernsLimit);
    const readiness = !receipt?.ready || versionChanged;
    const codexDisabled = sandboxUnavailable && !namespaceFix;
    const writeGateway = !fs.existsSync(gateway.file) || upgrade || receipt?.advertised !== advertised ||
      versionChanged || receipt?.codexDisabled !== codexDisabled || namespaceFix || antigravityChanged;
    const appArmor = namespaceFix && needsAppArmor;
    const sysctlKey = namespaceFix && usernsLimit;
    const lingering = !mac && command('loginctl', ['show-user', account.username, '--property=Linger', '--value']).stdout?.trim() === 'yes';
    const enableLinger = !mac && !lingering && !receipt?.lingerUnavailable;
    const logoutNote = enableLinger ? ' It stops when you sign out unless lingering can be enabled.'
      : mac || !lingering ? ' It stops when you sign out.' : '';
    const install = [];
    const notes = [];
    const add = (when, text) => { if (when) install.push(text); };
    const missing = ['git', 'npm', 'curl', 'tar'].filter((name) => !available(name));
    if (enabledProviders.some(({ native }) => native) && !fs.existsSync('/usr/bin/python3')) missing.push('/usr/bin/python3');
    if (!enabledProviders.length) {
      const binaries = registry.filter(({ enabled, setup_order }) => enabled !== false && setup_order != null)
        .sort((a, b) => a.setup_order - b.setup_order)
        .map(({ cli_binary }) => cli_binary);
      missing.push(`at least one enabled harness CLI (${binaries.join(', ')})`);
    }
    if (!['darwin', 'linux'].includes(process.platform)) missing.push('a supported operating system');
    if (Number(process.versions.node.split('.')[0]) < 24) missing.push('Node.js 24 or later');
    if (mode === 'full' && !available('sudo')) missing.push('sudo');
    if (!(stage || stageQuick) && !fs.existsSync(binary)) missing.push('the bundled tightbeam-gateway binary');
    if (!mac && command('systemctl', ['--user', 'show-environment']).status !== 0) missing.push('a running systemd user manager');
    if (mac && command('launchctl', ['print', `gui/${account.uid}`]).status !== 0) missing.push('a logged-in macOS desktop session');
    if (missing.length) throw new Error(`Install the missing prerequisites and run setup again: ${missing.join(', ')}.`);
    add(stageQuick, 'Copy the verified Tightbeam package to a stable location in your home directory.');
    add(stage, 'Verify and stage the Tightbeam release under /opt/tightbeam and select it for the system service.');
    add(appArmor, 'Grant bubblewrap access to user namespaces through its AppArmor profile.');
    const provisionNative = antigravityOptIn && !variables.TIGHTBEAM_ANTIGRAVITY_CLI &&
      enabledProviders.some(({ native }) => native);
    add(provisionNative, 'Download and verify the pinned Antigravity CLI from storage.googleapis.com.');
    add(namespaceFix && !appArmor && sysctlKey, `Enable Linux user namespaces through ${sysctlKey} for the Codex sandbox.`);
    if (sandboxUnavailable && !appArmor && !sysctlKey) {
      const installBubblewrap = !bwrap ? ' An administrator also needs to install bubblewrap.' : '';
      let fix;
      if (needsAppArmor) {
        const load = 'sudo apparmor_parser -r /etc/apparmor.d/bwrap';
        const profile = shellQuote(appArmorProfile(bwrap).replaceAll('\n', '\\n'));
        fix = fs.existsSync('/etc/apparmor.d/bwrap') ? load
          : `printf '%b' ${profile} | sudo tee /etc/apparmor.d/bwrap >/dev/null && ${load}`;
      } else if (usernsLimit) {
        const value = usernsLimit === 'user.max_user_namespaces' ? 15000 : 1;
        const conf = '/etc/sysctl.d/70-tightbeam-userns.conf';
        fix = `printf '%s\\n' '${usernsLimit} = ${value}' | sudo tee ${conf} >/dev/null && sudo sysctl -p ${conf}`;
      }
      const commandNote = fix ? ` Have an administrator run: ${fix}` : '';
      notes.push(mode === 'quick'
        ? `Codex agents cannot run commands until an administrator repairs the sandbox.${installBubblewrap}${commandNote}`
        : `Disable Codex on this machine because its sandbox is unavailable.${installBubblewrap} Claude and Pi can run if configured.`);
    }
    add(upgrade, `Replace the user gateway service with a system service while keeping all data in ${base}.`);
    add(writeGateway || startGateway, mode === 'quick'
      ? `${versionChanged ? 'Restart' : 'Start'} a local-only Tightbeam user service with lighter isolation. It runs the release from your home directory and skips administrator sandbox changes.${logoutNote}`
      : `Start the Tightbeam system service under your ordinary user account, advertising ${advertisedOrigin}.`);
    add(linkCli, `Expose the Tightbeam command at ${commandLink}.`);
    add(needsPair, `Pair this computer and create the first Tightbeam administrator for ${account.username}.`);
    for (const { provider, harness, key, subscription } of pending) {
      add(true, `Set up your ${provider} credential for agent turns.${subscription && !env[key]
        ? ` You sign in once for Tightbeam, separately from any ${harness} login you already have.` : ''}`);
    }
    for (const { provider, key, native, subscription } of withoutKeys) {
      notes.push(native ? `Run tightbeam onboard ${provider} --as-user ${receipt?.admin ?? account.username} in a terminal to sign in.` :
        `Skip ${provider} credential setup until you ${subscription
          ? `run setup again in a terminal to sign in, or provide ${key}` : `provide ${key}`}.`);
    }
    add(needsMain, 'Create your main Tightbeam conversation.');
    add(installChatPackage, mac
      ? 'Download and verify the published Tightbeam Chat package. Chat does not update itself on macOS.'
      : 'Download and verify the published Tightbeam Chat package, and install it with Chat\'s own updater and hourly release check so it keeps itself up to date.');
    add(enableLinger, 'Try to keep your Tightbeam user services running after sign-out with loginctl enable-linger.');
    add(writeChatMap, 'Connect local Chat over loopback and recognize the advertised gateway address as an alias.');
    add(writeChat || startChat, `Start local Tightbeam Chat as a user service.${logoutNote}`);
    add(readiness || pending.length, 'Check whether this installation can run a turn.');
    add(needsFirstRun, interactiveWelcome ? 'Open Tightbeam Chat and start the welcome with your Tour Guide.'
      : 'Start the welcome with your Tour Guide and print a link to it.');
    for (const line of [...install, ...notes]) console.log(`- ${line}`);
    if (flags.dryRun || !install.length) return;
    if (!flags.yes && !['yes', 'y'].includes(await ask(answers, 'Install yes or no'))) {
      console.log('Setup stopped without changing anything. To install, run it again and answer yes.');
      return;
    }
    reader.close();
    process.stdin.pause();

    if ((stage || stageQuick) && (!/^v[0-9]+\.[0-9]+\.[0-9]+\+[0-9]+$/.test(tag ?? '') ||
        !/^[0-9a-f]{40}$/.test(release?.commit ?? ''))) {
      throw new Error('Setup needs the complete, verified Tightbeam release package.');
    }
    if (!receipt && (gatewayActive || fs.existsSync(gateway.file) || quickGateway.active() || fs.existsSync(quickGateway.file) ||
      chatActive || fs.existsSync(chat.file))) {
      throw new Error('A Tightbeam or Chat service already exists outside setup. Use its existing installation procedure.');
    }

    fs.mkdirSync(base, { recursive: true, mode: 0o700 });
    let nativeUnavailable = false;
    if (provisionNative) {
      try {
        provisionAntigravity();
      } catch {
        const message = 'Could not download or verify the pinned Antigravity CLI from storage.googleapis.com.';
        if (!eligible.some(({ enabled, native }) => enabled && !native)) throw new Error(message);
        nativeUnavailable = true;
        console.error(`${message} Continuing with the other available harnesses.`);
      }
    }
    const state = { ...receipt, mode: receipt?.mode ?? mode, host, port };
    const save = () => {
      const temporary = `${receiptPath}.${process.pid}`;
      fs.writeFileSync(temporary, `${JSON.stringify(state, null, 2)}\n`, { mode: 0o600 });
      fs.renameSync(temporary, receiptPath);
    };
    state.deviceId ??= `setup_${randomUUID()}`;
    state.admin ??= account.username;
    save();
    const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'tightbeam-setup-'));
    let removedQuick = false;
    let setupFailed = false;
    try {
      if (enableLinger && command('loginctl', ['--no-ask-password', 'enable-linger', account.username]).status !== 0) {
        state.lingerUnavailable = true;
        console.error('This account could not enable lingering. Tightbeam user services stop when you sign out.');
      }
      try {
        if (appArmor) {
          const profile = '/etc/apparmor.d/bwrap';
          if (!fs.existsSync(profile)) {
            const source = path.join(scratch, 'bwrap');
            fs.writeFileSync(source, appArmorProfile(bwrap));
            run('sudo', ['apparmor_parser', '-Q', source]);
            run('sudo', ['install', '-m', '0644', source, profile]);
          }
          run('sudo', ['apparmor_parser', '-r', profile]);
        } else if (sysctlKey) {
          const value = sysctlKey === 'user.max_user_namespaces' ? '15000' : '1';
          const source = path.join(scratch, 'userns.conf');
          fs.writeFileSync(source, `${sysctlKey} = ${value}\n`);
          const conf = '/etc/sysctl.d/70-tightbeam-userns.conf';
          run('sudo', ['install', '-m', '0644', source, conf]);
          run('sudo', ['sysctl', '-p', conf]);
        }
      } catch (error) {
        console.error(`The Codex sandbox repair could not be applied: ${error.message}`);
      }
      const disableCodex = checkNamespaces && (!bwrap || !canBubblewrap());
      if (disableCodex) {
        variables[namespaceProvider.namespaceEnv] = 'true';
        console.error('Codex is disabled on this machine because its sandbox is unavailable.');
      }
      const usable = eligible.filter(({ namespaceEnv, native }) => !(native && nativeUnavailable) &&
        (!namespaceEnv || !sandboxUnavailable || (namespaceFix && !disableCodex)));
      const usableEnabled = usable.filter(({ enabled }) => enabled);
      const replaceCodexDefault = disableCodex &&
        (!variables.TIGHTBEAM_DEFAULT_HARNESS || variables.TIGHTBEAM_DEFAULT_HARNESS === namespaceProvider.harness);
      if ((!variables.TIGHTBEAM_DEFAULT_HARNESS && !receipt?.main) || replaceCodexDefault) {
        const fallback = registry.find((row) => row.enabled !== false && !row.setup_namespace_env)?.wire_name;
        if (usableEnabled.length || replaceCodexDefault) variables.TIGHTBEAM_DEFAULT_HARNESS = usableEnabled[0]?.harness ?? fallback;
        if (replaceCodexDefault && env.TIGHTBEAM_DEFAULT_HARNESS === namespaceProvider.harness) {
          for (const key of ['TIGHTBEAM_DEFAULT_MODEL', 'TIGHTBEAM_DEFAULT_EFFORT', 'TIGHTBEAM_DEFAULT_CONTEXT']) delete variables[key];
        }
      }
      if (stageQuick) installQuick(payload, release);
      if (stage) await stageGateway(scratch, release, () => {
        if (upgrade) {
          state.gatewayFile ??= fs.readFileSync(quickGateway.file, 'utf8');
          save();
          quickGateway.remove();
          removedQuick = true;
        }
      });
      if (writeGateway || stage || stageQuick || (mac && startGateway)) {
        gateway.install(serviceContents('gateway', mode, binary, [], variables, home), scratch, gatewayActive);
      }
      else if (startGateway) gateway.start();
      await waitFor(async (reportFailure) => {
        const descriptor = jsonFile(path.join(base, 'gateway.json'));
        const response = await getJson(`${localOrigin}/version`, undefined, undefined, reportFailure);
        return descriptor?.port === port && response?.server === 'tightbeam' && response.version === version;
      }, 'The gateway did not become ready. Check the service log and run setup again.');
      if (versionChanged) {
        state.ready = false;
      }
      Object.assign(state, {
        mode, version, advertised, tag, codexDisabled: disableCodex,
        defaultHarness: variables.TIGHTBEAM_DEFAULT_HARNESS,
        antigravity,
      });
      if (antigravityChanged) state.nativeOnboarded = {};
      save();
      removedQuick = false;

      if (linkCli) {
        selectLink(commandLink, targetCli);
        if (!(env.PATH ?? '').split(path.delimiter).includes(path.dirname(commandLink))) {
          console.log(`Add ${path.dirname(commandLink)} to PATH to run tightbeam by name.`);
        }
      }

      if (needsPair) {
        const result = await pairFirstUser(localOrigin, state.deviceId, state.admin);
        state.admin = result.userId;
        save();
        fs.writeFileSync(credentials, result.token, { flag: 'wx', mode: 0o600 });
      }
      for (const { harness, provider, key, endpoint, daemon_credential, subscription, native } of pending) {
        if (!usable.some((item) => item.provider === provider)) continue;
        const onboard = ['onboard', provider, '--as-user', state.admin];
        if (endpoint) {
          onboard.push('--name', 'local', '--endpoint', endpoint);
        }
        // Ctrl-C during a sign-in reaches setup as well as the sign-in. Setup
        // stays running, so backing out of one provider's sign-in skips that
        // provider below, as a sign-in that fails does.
        const backOut = () => {};
        process.on('SIGINT', backOut);
        try {
          if (env[key]) {
            run(cli, [...onboard, '--api-key'], { input: env[key], stdio: ['pipe', 'inherit', 'inherit'], cwd: home });
          } else if (daemon_credential) {
            run(cli, [...onboard, '--daemon-credential'], { cwd: home });
          } else {
            run(cli, onboard, { cwd: home });
          }
          if (native) {
            (state.nativeOnboarded ??= {})[harness] = true;
            save();
          }
        } catch (error) {
          if (!env[key] && subscription && usableEnabled.length === 1) {
            throw new Error(`${provider} sign-in did not complete. It is the only usable harness. Sign in or configure another harness, then rerun setup. ${error instanceof CommandError ? error.message : errorReason(error)}`);
          }
          console.error(`Skipped ${provider} because credential onboarding did not complete: ${error.message}`);
          console.error(`To sign in to ${provider} later, run tightbeam setup again.`);
        } finally {
          process.off('SIGINT', backOut);
        }
      }
      if (installChatPackage && mac) installChat(scratch);
      if (needsMain || needsFirstRun) {
        const auth = await postSetup(localOrigin, '/api/setup/main-session', {},
          fs.readFileSync(credentials, 'utf8')).catch((error) => {
          if (needsMain) throw error;
          console.error(`Could not retry Tour Guide initialization: ${error.message}`);
          return { ok: false };
        });
        // A refused seed reports as the socket's error frame did; a rejected token as its failed sign-in.
        const refused = !auth.ok && auth.code && auth.code !== 'auth_failed';
        if (!needsMain && refused) console.error('Could not retry Tour Guide initialization: The gateway refused the local Chat setup request.');
        if (needsMain) {
          if (refused) throw new Error('The gateway refused the local Chat setup request.');
          if (!auth.ok) throw new Error('Could not set up the main Tightbeam session.');
          const streams = await getJson(`${localOrigin}/api/streams`, fs.readFileSync(credentials, 'utf8'), undefined,
            (reason) => console.error(`Could not read Tightbeam sessions: ${reason}`));
          state.main = streams?.streams?.find((stream) => stream.kind === 'main')?.sessionKey;
          if (!state.main) throw new Error('Could not find the main Tightbeam session.');
          save();
        }
      }
      if (writeChatMap) {
        const file = path.join(scratch, 'chat-gateways.json');
        fs.writeFileSync(file, `${JSON.stringify(chatMap, null, 2)}\n`, { mode: 0o600 });
        fs.copyFileSync(file, chatMapFile);
      }
      if (!mac && (writeChat || installChatPackage)) {
        installManagedChat(scratch, chatVariables(state.main, state.admin), chat);
        state.chatOrigin = chatOrigin;
        save();
      } else if (writeChat || (mac && startChat)) {
        chat.install(chatFile(state.main, state.admin), scratch, chatActive);
        state.chatOrigin = chatOrigin;
        save();
      } else if (startChat) {
        chat.start();
      }
      await waitFor(async (reportFailure) => {
        const target = await getJson(`${chatUrl}/chat-config.json`, undefined, undefined, reportFailure);
        return target?.sessionKey === state.main && target?.gateway === chatOrigin;
      }, 'Chat did not serve the installed Main conversation. Check its service log.');
      // Tuner opened on one conversation lists every agent, so a closed tab is not a dead end.
      const tuner = new URL('/tuner', chatUrl);
      const tunerLink = (session) => `${tuner}?session=${encodeURIComponent(session)}`;
      const credential = fs.readFileSync(credentials, 'utf8');
      const checkReadiness = (reportFailure = (reason) => console.error(`Could not read gateway readiness: ${reason}`)) => getJson(`${localOrigin}/api/setup-readiness`, credential, 8000, reportFailure);
      let report = await checkReadiness();
      if (!report?.ready && usableEnabled.length) {
        try {
          await waitFor(async (reportFailure) => {
            report = await checkReadiness(reportFailure) ?? report;
            return report?.ready;
          }, 'The model catalog did not confirm turn readiness.');
        } catch (error) {
          console.error(error.message);
        }
      }
      if (state.ready !== Boolean(report?.ready)) {
        state.ready = Boolean(report?.ready);
        save();
      }
      if (report?.lines) {
        for (const line of report.lines) console.log(line);
      } else {
        console.log('NOT READY: Tightbeam could not read the gateway readiness check.');
      }
      if (!state.ready) {
        // No agent can answer, so a chat link is not a next step yet.
        const harness = variables.TIGHTBEAM_DEFAULT_HARNESS;
        const provider = usableEnabled.find((item) => item.harness === harness) ?? usableEnabled[0];
        // An unreadable readiness check says nothing about sign-in, so rerunning setup is the repair.
        if (!report || !provider) {
          console.log('Tightbeam could not confirm that your agents can answer. Run tightbeam setup again.');
          return;
        }
        // The same sign-in setup runs, with the key read from its variable, as onboard --api-key requires.
        const { key, subscription, daemon_credential, endpoint, endpointEnv } = provider;
        const pipeKey = key && (env[key] || !(subscription || daemon_credential || endpoint));
        const repair = [`tightbeam onboard ${provider.provider} --as-user ${state.admin}`];
        if (endpoint) repair.push(`--name local --endpoint "$${endpointEnv}"`);
        if (pipeKey) repair.push('--api-key');
        else if (daemon_credential) repair.push('--daemon-credential');
        console.log(`To let your agents answer, run: ${pipeKey ? `printenv ${key} | ` : ''}${repair.join(' ')}`);
        console.log('Then run tightbeam setup again.');
        return;
      }
      if (welcomePending(targetCli, onboardingEnv)) {
        // Without a terminal the welcome is still sent; it prints the Tour Guide's link and finishes.
        const welcome = command(targetCli, ['onboard', '--first-run'], {
          cwd: home, env: onboardingEnv, stdio: 'inherit',
        });
        if (welcome.status === 0) return;
        console.error(`Tour Guide welcome did not complete: ${commandFailure(welcome)}`);
      }
      console.log(`Open Tightbeam to get started: ${tunerLink(state.main)}`);
      console.log(`Bookmark ${tuner} to find your agents again.`);
    } catch (error) {
      setupFailed = true;
      if (removedQuick && state.gatewayFile) {
        try {
          if (fs.existsSync(gateway.file) || gateway.active()) gateway.remove();
          quickGateway.install(state.gatewayFile, scratch, false);
        } catch (rollback) {
          throw new Error(`${error.message} The quick service could not be restored: ${rollback.message}`);
        }
      }
      throw error;
    } finally {
      try {
        fs.rmSync(scratch, { recursive: true, force: true });
      } catch (error) {
        const message = `Could not clean up setup scratch files: ${errorReason(error)}`;
        if (!setupFailed) throw new Error(message);
        console.error(message);
      }
    }
  } finally {
    reader.close();
  }
}

setup().catch((error) => {
  console.error(error.message);
  process.exitCode = 1;
});
