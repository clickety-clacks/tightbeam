import { spawn, spawnSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createInterface } from 'node:readline';
import { setTimeout as delay } from 'node:timers/promises';

const [cli, encodedRegistry, antigravityReleases, antigravityRuntime, ...args] = process.argv.slice(1);
const registry = JSON.parse(encodedRegistry);
const home = os.homedir();
const mac = process.platform === 'darwin';
const base = process.env.TIGHTBEAM_BASE_DIR ?? process.env.TIGHTBEAM_HOME ?? installedBase();
const receiptPath = path.join(base, 'setup.json');
const account = os.userInfo();
const interactiveWelcome = Boolean(process.stdin.isTTY && process.stdout.isTTY);
const chatRoot = path.join(home, '.local/share/tightbeam-chat');
const chatCurrent = path.join(chatRoot, 'current');
const root = '/opt/tightbeam';
const quickRoot = path.join(home, '.local/share/tightbeam');
const chatUrl = 'http://127.0.0.1:4178';
const upgradeGuide = 'https://github.com/clickety-clacks/tightbeam/blob/main/docs/UPGRADE.md';
const env = { ...process.env, TIGHTBEAM_BASE_DIR: base };
for (const key of ['TIGHTBEAM_TOKEN', 'TIGHTBEAM_GATEWAY_URL', 'TIGHTBEAM_URL', 'TIGHTBEAM_SESSION', 'TIGHTBEAM_SESSION_FILE']) delete env[key];

// Without a base directory in the environment, an installation made in another
// place than ~/.tightbeam is found through the service that runs it.
function installedBase() {
  const usual = path.join(home, '.tightbeam');
  if (fs.existsSync(path.join(usual, 'setup.json'))) return usual;
  const files = mac
    ? [path.join(home, 'Library/LaunchAgents/com.tightbeam.gateway.plist'), '/Library/LaunchDaemons/com.tightbeam.gateway.plist']
    : [path.join(home, '.config/systemd/user/tightbeam.service'), '/etc/systemd/system/tightbeam.service'];
  for (const file of files) {
    let text;
    try { text = fs.readFileSync(file, 'utf8'); } catch { continue; }
    const value = mac
      ? text.match(/<key>TIGHTBEAM_BASE_DIR<\/key><string>([^<]*)<\/string>/)?.[1]
        .replaceAll('&lt;', '<').replaceAll('&gt;', '>').replaceAll('&amp;', '&')
      : text.match(/^Environment="TIGHTBEAM_BASE_DIR=((?:[^"\\]|\\.)*)"$/m)?.[1]
        .replace(/\\(.)/g, '$1').replaceAll('%%', '%');
    if (value && fs.existsSync(path.join(value, 'setup.json'))) return value;
  }
  return usual;
}

// Homebrew deletes a formula's versioned directory when it upgrades it. Its opt
// link always names the installed version, so services and links use that.
function stable(text) {
  return text.replace(/\/Cellar\/([^/:<"]+)\/[^/:<"]+/g, '/opt/$1');
}

// Replaces a file in one step, so a full disk or a kill leaves the old one.
function replaceFile(file, contents) {
  const exists = fs.existsSync(file);
  const mode = exists ? fs.statSync(file).mode & 0o777 : 0o644;
  if (exists) file = fs.realpathSync(file);
  const staging = `${file}.setup-${randomUUID()}`;
  try {
    fs.writeFileSync(staging, contents, { mode });
    fs.renameSync(staging, file);
  } finally {
    fs.rmSync(staging, { force: true });
  }
}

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
    throw Object.assign(new CommandError(`${path.basename(file)} failed: ${commandFailure(result)}`), { signal: result.signal });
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

function saveReceipt(receipt) {
  const temporary = `${receiptPath}.${process.pid}`;
  fs.writeFileSync(temporary, `${JSON.stringify(receipt, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(temporary, receiptPath);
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
  const target = `${domain}/${label}`;
  // launchctl print exits 113 ("Could not find service") once the label is
  // gone; any other failure means its state is unknown, so stop rather than guess.
  const loaded = () => {
    const state = command('launchctl', ['print', target]);
    if (state.status === 0) return true;
    if (state.status === 113 || /Could not find service/i.test(`${state.stdout ?? ''}${state.stderr ?? ''}`)) return false;
    throw new Error(`Could not read launchctl state for ${target} (status ${state.status ?? state.error?.code ?? 'unknown'}).`);
  };
  const write = (contents, scratch) => {
    if (system) {
      const source = path.join(scratch, path.basename(file));
      fs.writeFileSync(source, contents);
      execute('install', ['-m', '0644', source, file]);
    } else {
      fs.mkdirSync(path.dirname(file), { recursive: true });
      replaceFile(file, contents);
    }
  };
  const bootstrap = (reload) => bootstrapLaunchd({
    target,
    // The bootout already ran for a reload; only wait for it here.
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
  return {
    file,
    log: mac ? `${path.join(base, kind)}.log and ${path.join(base, kind)}.err.log`
      : `journalctl ${[...systemctl, '-u', linuxName].join(' ')}`,
    active: () => mac
      ? command('launchctl', ['print', `${domain}/${label}`]).status === 0
      : command('systemctl', [...systemctl, 'is-active', '--quiet', linuxName]).status === 0,
    enabled: () => mac
      ? fs.existsSync(file)
      : command('systemctl', [...systemctl, 'is-enabled', '--quiet', linuxName]).status === 0,
    install(contents, scratch, reload) {
      if (mac && reload) execute('launchctl', ['bootout', target]);
      write(contents, scratch);
      if (mac) {
        bootstrap(reload);
      } else {
        execute('systemctl', [...systemctl, 'daemon-reload']);
        execute('systemctl', [...systemctl, 'enable', '--now', linuxName]);
        if (reload) execute('systemctl', [...systemctl, 'restart', linuxName]);
      }
    },
    // An upgrade stops the service, changes what it runs, and launches it again.
    // Returns the signal that interrupted the command, if one did.
    stop() {
      if (!mac) {
        try {
          execute('systemctl', [...systemctl, 'stop', linuxName]);
        } catch (error) {
          // Ctrl-C ends systemctl, not the stop it asked for. Wait for that, and
          // go on only when systemd says that the service has stopped.
          let state;
          do {
            if (state) sleepSync(250);
            const result = command('systemctl', [...systemctl, 'show', linuxName, '--property=ActiveState,Job']);
            state = result.status === 0 ? result.stdout : '';
          } while (/^ActiveState=deactivating$|^Job=[1-9]/m.test(state));
          if (!/^ActiveState=(?:inactive|failed)$/m.test(state)) throw error;
          return error.signal;
        }
        return undefined;
      }
      if (!loaded()) return undefined;
      // bootout reports status 36 while a gateway that is finishing its turns
      // is still stopping; the label disappears once it has stopped.
      const [program, ...args] = [...(system ? ['sudo'] : []), 'launchctl', 'bootout', target];
      const result = command(program, args, { stdio: ['inherit', 'inherit', 'pipe'] });
      const deadline = Date.now() + (result.status === 0 || result.status === 36 || result.signal ? 180000 : 0);
      while (loaded()) {
        if (Date.now() >= deadline) throw new Error(`launchctl could not stop ${target}${result.stderr ? `: ${result.stderr.trim()}` : ''}.`);
        sleepSync(250);
      }
      return result.signal;
    },
    replace(contents, scratch) {
      if (system) {
        const source = path.join(scratch, path.basename(file));
        fs.writeFileSync(source, contents);
        execute('install', ['-m', '0644', source, `${file}.new`]);
        execute('mv', ['-f', `${file}.new`, file]);
      } else {
        replaceFile(file, contents);
      }
      if (!mac) execute('systemctl', [...systemctl, 'daemon-reload']);
    },
    launch() {
      if (!mac) execute('systemctl', [...systemctl, 'start', linuxName]);
      else if (loaded()) execute('launchctl', ['kickstart', target]);
      else bootstrap(true);
    },
    // Its process ID, and how often its manager has started it.
    process() {
      const result = mac ? command('launchctl', ['print', target])
        : command('systemctl', [...systemctl, 'show', linuxName, '--property=MainPID,NRestarts']);
      const field = (name) => Number(result.stdout?.match(new RegExp(`^\\s*${name}\\s*=\\s*(\\d+)`, 'm'))?.[1] ?? 0);
      return mac ? { pid: field('pid'), starts: field('runs') } : { pid: field('MainPID'), starts: field('NRestarts') };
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

const plistString = (value) => `<string>${String(value).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')}</string>`;
const unitLiteral = (value) => JSON.stringify(value.replaceAll('%', '%%'));
const unitArgument = (value) => unitLiteral(value.replaceAll('$', () => '$$'));
const unitEnvironment = (variables) => Object.entries(variables)
  .map(([key, value]) => `Environment=${unitLiteral(`${key}=${value}`)}`).join('\n');

function serviceContents(kind, mode, binary, args, environment, workingDir) {
  const variables = Object.fromEntries(Object.entries(environment).map(([key, value]) => [key, stable(String(value))]));
  const system = kind === 'gateway' && mode === 'full';
  if (mac) {
    const logBase = path.join(base, kind);
    return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key>${plistString(`com.tightbeam.${kind}`)}
${system ? `<key>UserName</key>${plistString(account.username)}` : ''}
<key>ProgramArguments</key><array>${[binary, ...args].map(plistString).join('')}</array>
<key>WorkingDirectory</key>${plistString(workingDir)}
<key>EnvironmentVariables</key><dict>
${Object.entries(variables).map(([key, value]) => `<key>${key}</key>${plistString(value)}`).join('\n')}
</dict>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
<key>ExitTimeOut</key><integer>120</integer>
<key>StandardOutPath</key>${plistString(`${logBase}.log`)}
<key>StandardErrorPath</key>${plistString(`${logBase}.err.log`)}
</dict></plist>
`;
  }

  return `[Unit]
Description=Tightbeam ${kind}
${system ? 'Wants=network-online.target\nAfter=network-online.target' : ''}
[Service]
Type=exec
${system ? `User=${account.uid}\nGroup=${account.gid}` : ''}
WorkingDirectory=${workingDir.replaceAll('%', '%%')}
ExecStart=${[binary, ...args].map(unitArgument).join(' ')}
${unitEnvironment(variables)}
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

const chatReleasesUrl = 'https://github.com/clickety-clacks/tightbeam-chat/releases';

function publishedChat(scratch) {
  const sums = path.join(scratch, 'chat-SHA256SUMS');
  download(`${chatReleasesUrl}/latest/download/SHA256SUMS`, sums);
  const packages = checksumEntries(sums).filter((entry) =>
    /^tightbeam-chat-v\d+\.\d+\.\d+\.tar\.gz$/.test(entry[2]));
  if (packages.length !== 1) throw new Error('The Chat release must provide one package checksum.');
  const [, digest, name] = packages[0];
  return { digest, name, tag: name.slice('tightbeam-chat-'.length, -'.tar.gz'.length) };
}

function fetchChatPackage(scratch, { digest, name, tag } = publishedChat(scratch)) {
  const file = path.join(scratch, name);
  download(`${chatReleasesUrl}/download/${tag}/${name}`, file);
  if (createHash('sha256').update(fs.readFileSync(file)).digest('hex') !== digest) {
    throw new Error('Tightbeam Chat package checksum mismatch.');
  }
  return { file, digest, tag };
}

// macOS keeps this layout: Chat's updater and release watcher are systemd-only.
function installChat(scratch, published) {
  const { file, digest } = fetchChatPackage(scratch, published);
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

const fullChatMap = path.join(base, 'setup-chat-gateways.json');

function chatVariables(mode, origin, main, admin) {
  return {
    TIGHTBEAM_BASE_DIR: base,
    CHAT_PUBLIC_ORIGIN: chatUrl, CHAT_DEFAULT_GATEWAY_ORIGIN: origin, CHAT_DEFAULT_SESSION_KEY: main,
    CHAT_DEFAULT_PRINCIPAL_KEY: admin,
    ...(mode === 'full' ? { CHAT_GATEWAY_MAP_FILE: fullChatMap } : {}),
  };
}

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
    fs.symlinkSync(stable(process.execPath), nodeLink);
  }

  const contents = envFileContents({
    PATH: [path.dirname(stable(process.execPath)), '/usr/local/bin', '/usr/bin', '/bin'].join(path.delimiter),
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

function copyQuick(payload, release) {
  const builds = path.join(quickRoot, 'builds');
  const target = path.join(builds, release.commit);
  fs.mkdirSync(builds, { recursive: true });
  if (!fs.existsSync(target)) {
    const staging = fs.mkdtempSync(path.join(builds, '.stage-'));
    try {
      // Homebrew changes some files in its own copy, so its package also
      // carries the release archive.
      const archive = path.join(payload, 'release.tgz');
      if (fs.existsSync(archive)) {
        run('tar', ['-xzf', archive, '-C', staging]);
        fs.renameSync(path.join(staging, 'tightbeam'), target);
      } else {
        fs.cpSync(payload, staging, { recursive: true, verbatimSymlinks: true });
        fs.renameSync(staging, target);
      }
    } finally {
      fs.rmSync(staging, { recursive: true, force: true });
    }
  }
  return target;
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

function stageGateway(scratch, release) {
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
  selector(['stage', '--root', root, '--package', file, '--checksums', path.resolve(checksums),
    '--provenance', path.resolve(provenance)]);
  return `sha256-${digest}`;
}

function selector(args) {
  run('sudo', [process.execPath, path.join(path.dirname(cli), 'tightbeam-select'), ...args]);
}

function selectGateway(build) {
  selector(['select', '--root', root, '--build', build, '--base-dir', base]);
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
  const installed = jsonFile(receiptPath);
  if (installed?.main) mode ??= installed.mode;
  if (installed?.main && newer(ownRelease()?.tag, installed.tag) && mode === installed.mode &&
    ['quick', 'full'].includes(installed.mode)) {
    await upgrade({ dryRun: flags.dryRun });
    return;
  }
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
    const chatMapFile = mode === 'full' ? fullChatMap : undefined;
    const aliases = advertisedOrigin === localOrigin ? [] : [advertisedOrigin];
    const chatMap = chatMapFile && { version: 1, gateways: [{ origin: localOrigin, baseDir: base, aliases }] };
    const writeChatMap = chatMapFile && JSON.stringify(jsonFile(chatMapFile)) !== JSON.stringify(chatMap);
    const version = run(cli, ['--version'], { stdio: 'pipe' }).trim();
    const convert = receipt?.mode === 'quick' && mode === 'full';
    const gateway = service('gateway', mode);
    const quickGateway = service('gateway', 'quick');
    const chat = service('chat', 'quick');
    const release = ownRelease();
    const tag = release?.tag;
    const versionChanged = Boolean(receipt?.tag && receipt.tag !== tag);
    if (receipt?.mode === 'full' && versionChanged) {
      throw new Error(`Back up and upgrade the existing full installation using the Tightbeam upgrade procedure at ${upgradeGuide}.`);
    }
    if (convert && versionChanged) {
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
      PATH: stable(env.PATH ?? ''),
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
    const chatFile = (main, admin) => serviceContents('chat', 'quick', stable(process.execPath),
      ['--preserve-symlinks-main', path.join(chatCurrent, 'server/chat-server.mjs')],
      { HOME: home, PATH: stable(env.PATH ?? ''), ...chatVariables(mode, chatOrigin, main, admin) }, chatCurrent);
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
    const writeGateway = !fs.existsSync(gateway.file) || convert || receipt?.advertised !== advertised ||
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
    add(convert, `Replace the user gateway service with a system service while keeping all data in ${base}.`);
    add(writeGateway || startGateway, mode === 'quick'
      ? `${versionChanged ? 'Restart' : 'Start'} a local-only Tightbeam user service with lighter isolation. It runs the release from your home directory and skips administrator sandbox changes.${logoutNote}`
      : `Start the Tightbeam system service under your ordinary user account, advertising ${advertisedOrigin}.`);
    const brew = brewPrefix(payload);
    const watch = Boolean(brew) && mode === 'quick' && !watcherInstalled(brew);
    add(watch, 'Upgrade Tightbeam in the background whenever Homebrew upgrades its package.');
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
    const save = () => saveReceipt(state);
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
      if (stageQuick) selectLink(quickLink, copyQuick(payload, release));
      if (stage) {
        const build = stageGateway(scratch, release);
        if (convert) {
          state.gatewayFile ??= fs.readFileSync(quickGateway.file, 'utf8');
          save();
          quickGateway.remove();
          removedQuick = true;
        }
        selectGateway(build);
      }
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
      if (watch) registerWatcher(brew);
      if (mode === 'full') removeWatcher();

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
        installManagedChat(scratch, chatVariables(mode, chatOrigin, state.main, state.admin), chat);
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

// ---- Upgrading a completed installation ----
//
// Setup from a newer package, `tightbeam upgrade` and the Homebrew watcher all
// run upgrade(). It prepares the new build beside the running one, then stops
// the service, backs up the database, switches and starts it again. If the new
// build does not start, the old one comes back with its database.

const payload = path.resolve(path.dirname(cli), '..');
const backups = path.join(base, 'upgrade-backups');
const upgradeLog = path.join(base, 'upgrade.log');
const database = path.join(base, 'state.db');
// The gateway records here which build owns the database.
const owner = path.join(base, 'build-owner.json');

function ownRelease() {
  return jsonFile(path.join(payload, 'setup-build.json'));
}

// Release tags are vX.Y.Z+BUILD.
function newer(tag, than) {
  const parts = (value) => value?.match(/^v(\d+)\.(\d+)\.(\d+)\+(\d+)$/)?.slice(1).map(Number);
  const [left, right] = [parts(tag), parts(than)];
  if (!left || !right) return false;
  const index = left.findIndex((part, at) => part !== right[at]);
  return index >= 0 && left[index] > right[index];
}

const named = (tag) => String(tag).replace(/^v/, '');

// The Homebrew prefix a package directory belongs to, if Homebrew installed it.
function brewPrefix(directory) {
  return directory.match(/^(.*)\/Cellar\/tightbeam\/[^/]+\/libexec$/)?.[1];
}

function homebrewTightbeam() {
  const brew = available('brew');
  const prefixes = [brewPrefix(payload), env.HOMEBREW_PREFIX, brew && path.dirname(path.dirname(brew)),
    '/opt/homebrew', '/home/linuxbrew/.linuxbrew', '/usr/local'];
  for (const prefix of prefixes.filter(Boolean)) {
    const tag = jsonFile(path.join(prefix, 'opt/tightbeam/libexec/setup-build.json'))?.tag;
    if (tag) return { prefix, tag };
  }
}

// node:sqlite prints an experimental warning on Node 24.
async function sqlite() {
  const { emitWarning } = process;
  process.emitWarning = () => {};
  try {
    return await import('node:sqlite');
  } finally {
    process.emitWarning = emitWarning;
  }
}

// One upgrade at a time. SQLite's file lock ends with the process that holds
// it, so an upgrade that was killed leaves nothing to clean up.
async function upgradeLock(quiet) {
  const { DatabaseSync } = await sqlite();
  const lock = new DatabaseSync(path.join(base, 'upgrade.lock'));
  for (let waiting = false; ; waiting = true) {
    try {
      lock.exec('BEGIN EXCLUSIVE');
      return () => lock.close();
    } catch (error) {
      if (error.errcode !== 5) throw error;
      if (!waiting && !quiet) console.log('Another Tightbeam upgrade is running. Waiting for it to finish.');
      await delay(1000);
    }
  }
}

const quickCurrent = path.join(quickRoot, 'current');
const selectedLink = (mode) => (mode === 'full' ? path.join(root, 'current') : quickCurrent);

function selectBuild(mode, target) {
  if (linkTarget(selectedLink(mode)) === target) return;
  if (mode === 'full') selectGateway(path.basename(target));
  else selectLink(quickCurrent, target);
}

function cpuSeconds(pid) {
  const time = command('ps', ['-o', 'time=', '-p', String(pid)]).stdout?.trim();
  if (!time) return;
  const [clock, days = 0] = time.split('-').reverse();
  return clock.split(':').reduce((total, part) => total * 60 + Number(part), 0) + Number(days) * 86400;
}

// The first start of a new build migrates the database, which can take many
// minutes, so wait for as long as the service is alive and working.
async function gatewayAnswers(gateway, receipt, version, interrupted = () => false) {
  const quietMs = 300000;
  const { starts } = gateway.process();
  let alive = Date.now();
  let checked = Date.now();
  let cpu;
  for (;;) {
    const answer = await getJson(`http://127.0.0.1:${receipt.port}/version`, undefined, undefined, () => {});
    if (answer?.server === 'tightbeam' && answer.version === version) return;
    if (interrupted()) throw new Error('The upgrade was interrupted.');
    const now = gateway.process();
    if (now.starts - starts >= 2) throw new Error('The service keeps stopping and restarting.');
    if (now.pid) alive = Date.now();
    else if (Date.now() - alive > 30000) throw new Error('The service stopped.');
    if (now.pid && Date.now() - checked > quietMs) {
      const used = cpuSeconds(now.pid);
      // A migration keeps the process busy; one that used almost no processor
      // time in five minutes is stuck.
      if (cpu?.pid === now.pid && used - cpu.used < 3) throw new Error('The service is running but not answering.');
      cpu = { pid: now.pid, used };
      checked = Date.now();
      console.log('Still starting. The first start after an upgrade can take several minutes with a large database.');
      // Keep sudo's sign-in, so putting the old build back would not stop at a password.
      if (receipt.mode === 'full') command('sudo', ['-n', '-v']);
    }
    await delay(1000);
  }
}

// Removes a backup an upgrade made, and nothing else that is in its directory.
function removeBackup(directory) {
  const entry = fs.lstatSync(directory, { throwIfNoEntry: false });
  if (!entry) return;
  if (!entry.isDirectory()) throw new Error(`${directory} is not a backup directory.`);
  for (const name of ['state.db', 'state.db-journal', 'state.db-wal', 'state.db-shm', 'build-owner.json']) {
    fs.rmSync(path.join(directory, name), { force: true });
  }
  try {
    fs.rmdirSync(directory);
  } catch (error) {
    if (!['ENOTEMPTY', 'EEXIST'].includes(error.code)) throw error;
  }
}

// Runs with the service stopped, so the copy holds everything Tightbeam accepted.
async function backUp({ tag, mode }) {
  if (!fs.existsSync(database)) throw new Error('The database is missing.');
  const directory = path.join(backups, tag);
  removeBackup(directory);
  fs.mkdirSync(directory, { recursive: true, mode: 0o700 });
  const { DatabaseSync, backup } = await sqlite();
  const source = new DatabaseSync(database);
  try {
    await backup(source, path.join(directory, 'state.db'), {
      rate: 65536,
      // Keep sudo's sign-in, so a long copy does not end at a password.
      progress: () => { if (mode === 'full') command('sudo', ['-n', '-v']); },
    });
  } finally {
    source.close();
  }
  if (fs.existsSync(owner)) fs.copyFileSync(owner, path.join(directory, 'build-owner.json'));
}

// Moves the backup back into place. Only renames, so a full disk cannot stop it,
// and a restore that was cut short continues where it was.
function restoreDatabase(directory, keep) {
  const copy = path.join(directory, 'state.db');
  const ownerCopy = path.join(directory, 'build-owner.json');
  if (fs.existsSync(copy)) {
    if (keep) {
      const kept = path.join(backups, `replaced-${Date.now()}`);
      fs.mkdirSync(kept, { mode: 0o700 });
      for (const suffix of ['', '-wal', '-shm']) {
        if (fs.existsSync(`${database}${suffix}`)) fs.linkSync(`${database}${suffix}`, path.join(kept, `state.db${suffix}`));
      }
      console.log(`The new version may have been used before it stopped. The database it left is kept in ${kept}.`);
    }
    for (const suffix of ['-wal', '-shm']) fs.rmSync(`${database}${suffix}`, { force: true });
    fs.renameSync(copy, database);
    if (!fs.existsSync(ownerCopy)) fs.rmSync(owner, { force: true });
  }
  if (fs.existsSync(ownerCopy)) fs.renameSync(ownerCopy, owner);
}

const switched = ({ mode, upgrade: { target } }) => linkTarget(selectedLink(mode)) === target;

// Puts back the build, database and service an upgrade replaced. The database
// goes first: while the new build is selected, the restore is not finished.
async function rollBack(receipt, gateway, recovering = false) {
  const directory = path.join(backups, receipt.tag);
  const undo = switched(receipt);
  // A killed upgrade can leave a stop still under way.
  if (undo || recovering) gateway.stop();
  if (undo) {
    restoreDatabase(directory, recovering);
    selectBuild(receipt.mode, receipt.upgrade.previous);
  }
  if (!gateway.process().pid) {
    // Whether it runs is settled below; without a stop it may never have ended.
    try { gateway.launch(); } catch (error) { console.error(error.message); }
  }
  // Nothing below may keep the old build from running.
  delete receipt.upgrade;
  try {
    saveReceipt(receipt);
    removeBackup(directory);
  } catch (error) {
    console.error(`Could not clean up after the upgrade: ${errorReason(error)}`);
  }
  await gatewayAnswers(gateway, receipt, receipt.version);
}

// Finishes or undoes an upgrade that was killed. Its new build may have been
// used since, so that is started again before its database is given up. Returns
// whether the upgrade is now done.
async function recover(receipt, gateway) {
  if (switched(receipt) && (gateway.process().pid || fs.existsSync(path.join(backups, receipt.tag, 'state.db')))) {
    let works = true;
    try {
      if (!gateway.process().pid) gateway.launch();
      await gatewayAnswers(gateway, receipt, receipt.upgrade.version);
    } catch {
      works = false;
    }
    if (works) {
      finishUpgrade(receipt);
      return true;
    }
  }
  await rollBack(receipt, gateway, true);
  return false;
}

// What follows once the new build runs. None of it can fail the upgrade.
async function afterUpgrade(receipt) {
  console.log(`Tightbeam ${named(receipt.tag)} is running.`);
  try {
    const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'tightbeam-upgrade-'));
    try {
      await updateChat(receipt, scratch);
    } finally {
      fs.rmSync(scratch, { recursive: true, force: true });
    }
  } catch (error) {
    console.error(`Tightbeam Chat was not updated: ${error.message}`);
  }
  const brew = brewPrefix(payload);
  if (brew && receipt.mode === 'quick') registerWatcher(brew);
  try {
    await reportSatellites(receipt);
  } catch (error) {
    console.error(`Could not check for other machines: ${errorReason(error)}`);
  }
}

// Records the upgrade as done, and keeps this build and the one before it.
function finishUpgrade(receipt) {
  const { version, tag, previous } = receipt.upgrade;
  const before = receipt.tag;
  Object.assign(receipt, { version, tag });
  delete receipt.upgrade;
  delete receipt.failed;
  saveReceipt(receipt);

  const real = (file) => { try { return fs.realpathSync(file); } catch { return undefined; } };
  const inUse = [payload, quickCurrent, previous].map(real);
  const list = (directory) => {
    try {
      return fs.readdirSync(directory, { withFileTypes: true }).filter((entry) => entry.isDirectory()).map(({ name }) => name);
    } catch {
      return [];
    }
  };
  const remove = (directory, action) => {
    try {
      action();
    } catch (error) {
      console.error(`Could not remove ${directory}: ${errorReason(error)}`);
    }
  };
  for (const [directory, name] of [
    [path.join(home, '.local/share/tightbeam-install'), /^[0-9a-f]{64}$/],
    ...(receipt.mode === 'quick' ? [[path.join(quickRoot, 'builds'), /^[0-9a-f]{40}$/]] : []),
  ]) {
    for (const entry of list(directory).filter((item) => name.test(item))) {
      const build = path.join(directory, entry);
      let made;
      try { made = jsonFile(path.join(build, 'setup-build.json'))?.tag; } catch { /* not a build setup made */ }
      if (newer(tag, made) && made !== before && !inUse.includes(real(build))) {
        remove(build, () => fs.rmSync(build, { recursive: true, force: true }));
      }
    }
  }
  for (const entry of list(backups)) {
    const directory = path.join(backups, entry);
    if (/^v\d+\.\d+\.\d+\+\d+$/.test(entry) && entry !== before) remove(directory, () => removeBackup(directory));
  }
}

async function updateChat(receipt, scratch) {
  const chat = service('chat', 'quick');
  if (!fs.existsSync(chat.file)) return;
  let restart = false;
  if (mac) {
    const contents = fs.readFileSync(chat.file, 'utf8');
    try {
      const published = publishedChat(scratch);
      if (linkTarget(chatCurrent) !== path.join(chatRoot, `sha256-${published.digest}`)) {
        installChat(scratch, published);
        restart = true;
        console.log(`Updated Tightbeam Chat to ${named(published.tag)}.`);
      }
    } finally {
      if (restart || stable(contents) !== contents) chat.install(stable(contents), scratch, chat.active());
    }
  } else {
    const nodeLink = path.join(home, '.local/bin/node');
    let node;
    try { node = fs.readlinkSync(nodeLink); } catch { /* absent, or not a link setup made */ }
    if (node && stable(node) !== node) {
      selectLink(nodeLink, stable(node));
      restart = true;
    }
    if (chatManaged()) {
      const contents = fs.readFileSync(chatServerEnv, 'utf8');
      if (stable(contents) !== contents) {
        replaceFile(chatServerEnv, stable(contents));
        restart = true;
      }
      if (restart) run('systemctl', ['--user', 'restart', 'tightbeam-chat']);
    } else {
      installManagedChat(scratch, chatVariables(receipt.mode, receipt.chatOrigin ?? `http://127.0.0.1:${receipt.port}`,
        receipt.main, receipt.admin), chat);
      restart = true;
    }
  }
  if (restart) {
    await waitFor(async (reportFailure) => await getJson(`${chatUrl}/chat-config.json`, undefined, undefined, reportFailure),
      'Chat did not answer after its update.');
  }
}

async function reportSatellites(receipt) {
  const { DatabaseSync } = await sqlite();
  const db = new DatabaseSync(database, { readOnly: true });
  let names;
  try {
    names = db.prepare('SELECT name FROM hosts WHERE ssh IS NOT NULL ORDER BY name').all().map(({ name }) => name);
  } finally {
    db.close();
  }
  if (names.length) {
    console.log(`Tightbeam on ${names.join(', ')} still needs updating. For each, run: tightbeam assimilate <ssh-dest> --name <name> --as-user ${receipt.admin} (${upgradeGuide}#refreshing-satellite-clis)`);
  }
}

// Stopping the gateway also ends the agents it runs. When one of them runs the
// upgrade, hand it to a process that outlives the gateway.
const outside = 'TIGHTBEAM_UPGRADE_OUTSIDE';
function insideGateway(gateway) {
  if (env[outside]) return false;
  if (!mac) {
    try {
      return /\/tightbeam\.service(?:\/|$)/m.test(fs.readFileSync('/proc/self/cgroup', 'utf8'));
    } catch {
      return false;
    }
  }
  const { pid: gatewayPid } = gateway.process();
  for (let pid = process.ppid; gatewayPid && pid > 1;) {
    if (pid === gatewayPid) return true;
    pid = Number(command('ps', ['-o', 'ppid=', '-p', String(pid)]).stdout?.trim());
  }
  return false;
}

function continueOutside() {
  if (mac) {
    const log = fs.openSync(upgradeLog, 'a', 0o600);
    spawn(cli, ['upgrade'], { cwd: home, env: { ...env, [outside]: '1' }, detached: true, stdio: ['ignore', log, log] }).unref();
    fs.closeSync(log);
  } else {
    const kept = ['HOME', 'PATH', 'TIGHTBEAM_BASE_DIR', 'TIGHTBEAM_SETUP_RELEASE_DIR'].filter((key) => env[key]);
    run('systemd-run', ['--user', '--quiet', '--collect', `--working-directory=${home}`,
      ...kept.map((key) => `--setenv=${key}=${env[key]}`), `--setenv=${outside}=1`,
      `--property=StandardOutput=append:${upgradeLog}`, `--property=StandardError=append:${upgradeLog}`,
      cli, 'upgrade'], { env: { ...env, XDG_RUNTIME_DIR: env.XDG_RUNTIME_DIR ?? `/run/user/${account.uid}` } });
  }
  console.log(`The upgrade stops this session along with Tightbeam, so it continues in the background. Its result is in ${upgradeLog}.`);
}

function printPlan(receipt, tag, brew) {
  for (const line of [
    `Upgrade Tightbeam ${named(receipt.tag)} to ${named(tag)} in ${receipt.mode} mode, keeping all data in ${base}.`,
    'Restart the service with a backup of the database. If the new version does not start, the old one comes back with its data.',
    'Remove releases older than the one before it, and update Tightbeam Chat if a newer one is published.',
    ...(brew && receipt.mode === 'quick' && !watcherInstalled(brew)
      ? ['Upgrade Tightbeam in the background whenever Homebrew upgrades its package.'] : []),
  ]) console.log(`- ${line}`);
}

// Upgrades the installation when this package is newer than it. Returns what
// is installed, for the command to decide what else to try.
async function upgrade({ dryRun = false, ifInstalled = false } = {}) {
  if (account.uid === 0) throw new Error('Run this from your ordinary user account. An upgrade requests sudo when needed.');
  if (Number(process.versions.node.split('.')[0]) < 24) throw new Error('Install Node.js 24 or later and run this again.');
  const release = ownRelease();
  const unlock = dryRun ? () => {} : await upgradeLock(ifInstalled);
  try {
    const receipt = jsonFile(receiptPath);
    const gateway = service('gateway', receipt.mode);
    if (receipt.upgrade && !dryRun && insideGateway(gateway)) {
      continueOutside();
      return { ...receipt, upgraded: true };
    }
    const recovered = Boolean(receipt.upgrade) && !dryRun && await recover(receipt, gateway);
    if (!newer(release?.tag, receipt.tag)) {
      if (recovered) await afterUpgrade(receipt);
      return { ...receipt, upgraded: recovered };
    }
    // The watcher can fire again without a new release, and a failed attempt
    // restarts Tightbeam, so only a person tries the same release again.
    if (ifInstalled && receipt.failed === release.tag) return receipt;

    if (!fs.existsSync(gateway.file)) {
      throw new Error(`The Tightbeam service file is missing. To put it back, run: ${path.join(home, '.local/bin/tightbeam')} setup --mode ${receipt.mode}`);
    }
    const brew = brewPrefix(payload);
    if (dryRun) {
      printPlan(receipt, release.tag, brew);
      return { ...receipt, tag: release.tag, upgraded: true };
    }
    if (!/^[0-9a-f]{40}$/.test(release.commit ?? '')) throw new Error('An upgrade needs the complete, verified Tightbeam release package.');
    const previous = linkTarget(selectedLink(receipt.mode));
    if (!previous) throw new Error(`No Tightbeam build is selected at ${selectedLink(receipt.mode)}.`);
    if (insideGateway(gateway)) {
      continueOutside();
      return { ...receipt, tag: release.tag, upgraded: true };
    }

    console.log(`${ifInstalled ? `${new Date().toISOString()} ` : ''}Upgrading Tightbeam ${named(receipt.tag)} to ${named(release.tag)}.`);
    const version = run(cli, ['--version'], { stdio: 'pipe' }).trim();
    const scratch = fs.mkdtempSync(path.join(os.tmpdir(), 'tightbeam-upgrade-'));
    try {
      const target = receipt.mode === 'full' ? `builds/${stageGateway(scratch, release)}` : copyQuick(payload, release);

      // The running gateway has read its service file, so a repair waits for the restart.
      const contents = fs.readFileSync(gateway.file, 'utf8');
      if (stable(contents) !== contents) gateway.replace(stable(contents), scratch);
      // On record before the stop, so the next run finishes or undoes it if this one is killed.
      receipt.upgrade = { version, tag: release.tag, target, previous };
      saveReceipt(receipt);

      // From here until the new build answers, an interruption or a closed
      // terminal puts the old build back rather than leaving nothing running.
      let interrupted = false;
      const interrupt = () => { interrupted = true; };
      const signals = ['SIGINT', 'SIGTERM', 'SIGHUP'];
      for (const signal of signals) process.on(signal, interrupt);
      for (const stream of [process.stdout, process.stderr]) stream.on('error', () => {});
      const check = () => { if (interrupted) throw new Error('The upgrade was interrupted.'); };
      try {
        console.log('Stopping Tightbeam and backing up its database.');
        if (gateway.stop()) interrupted = true;
        check();
        await backUp(receipt);
        check();
        selectBuild(receipt.mode, target);
        console.log('Starting the new version.');
        gateway.launch();
        await gatewayAnswers(gateway, receipt, version, () => interrupted);
      } catch (error) {
        // Ctrl-C can end a command before this process handles the signal. The
        // command says so, except through sudo, so give the signal a moment too.
        await delay(200);
        if (error.signal) interrupted = true;
        console.error(`The upgrade to ${named(release.tag)} failed: ${interrupted ? 'The upgrade was interrupted.' : error.message}`);
        console.log(`Putting Tightbeam ${named(receipt.tag)} back.`);
        if (!interrupted) receipt.failed = release.tag;
        try {
          await rollBack(receipt, gateway);
        } catch (failure) {
          throw new Error(`Tightbeam ${named(receipt.tag)} could not be started again: ${failure.message} Its log: ${gateway.log}. Run tightbeam upgrade to try again.`);
        }
        throw new Error(`Tightbeam ${named(receipt.tag)} is running again with its data. The service log: ${gateway.log}`);
      } finally {
        for (const signal of signals) process.off(signal, interrupt);
      }

      finishUpgrade(receipt);
      await afterUpgrade(receipt);
    } finally {
      fs.rmSync(scratch, { recursive: true, force: true });
    }
    return { ...receipt, upgraded: true };
  } finally {
    unlock();
  }
}

// `tightbeam upgrade` usually runs the installed build, so when this package is
// not the newer one, it hands over to the place the newer one comes from.
async function upgradeCommand(flags) {
  if (flags.some((flag) => !['--if-installed', '--dry-run'].includes(flag))) {
    throw new Error('Usage: tightbeam upgrade [--if-installed] [--dry-run]');
  }
  const ifInstalled = flags.includes('--if-installed');
  const dryRun = flags.includes('--dry-run');
  const receipt = jsonFile(receiptPath);
  if (!receipt?.main || !['quick', 'full'].includes(receipt.mode)) {
    if (ifInstalled) return;
    if (receipt) throw new Error('Tightbeam setup has not finished here. Run tightbeam setup.');
    if (fs.existsSync(database)) {
      throw new Error(`This Tightbeam installation is managed outside setup. Upgrade it using the procedure at ${upgradeGuide}.`);
    }
    throw new Error('Tightbeam is not installed here. Run tightbeam setup.');
  }
  const installed = await upgrade({ dryRun, ifInstalled });
  if (installed.upgraded || ifInstalled) return;

  const handOver = (file, args) => {
    // Ctrl-C reaches the upgrade too, which puts the old build back; wait for it.
    const wait = () => {};
    process.on('SIGINT', wait);
    const result = command(file, [...args, ...(dryRun ? ['--dry-run'] : [])], { cwd: home, stdio: 'inherit' });
    process.off('SIGINT', wait);
    if (result.error) throw new Error(`Could not run ${path.basename(file)}: ${errorReason(result.error)}`);
    process.exitCode = result.status ?? 1;
  };
  const homebrew = homebrewTightbeam();
  if (homebrew && newer(homebrew.tag, installed.tag)) {
    handOver(path.join(homebrew.prefix, 'opt/tightbeam/bin/tightbeam'), ['upgrade']);
    return;
  }
  if (homebrew?.tag === installed.tag) {
    if (installed.mode === 'quick' && !dryRun) registerWatcher(homebrew.prefix);
    console.log(`Tightbeam ${named(installed.tag)} is running, the same version as its Homebrew package. For a newer one, run: brew upgrade tightbeam`);
    return;
  }
  // npm versions are X.Y.Z-build.BUILD.
  const latest = run('npm', ['view', 'tightbeam@latest', 'version'], { cwd: home, stdio: ['ignore', 'pipe', 'inherit'] }).trim();
  const tag = `v${latest.replace('-build.', '+')}`;
  if (newer(tag, installed.tag)) {
    // npx would download and keep the release before it could show a plan.
    if (dryRun) printPlan(installed, tag);
    else handOver('npx', ['--yes', 'tightbeam@latest']);
  } else console.log(`Tightbeam ${named(installed.tag)} is running. It is the latest version.`);
}

// ---- Upgrading after `brew upgrade` ----
//
// Homebrew runs its own hooks in a sandbox that cannot reach an installation,
// so the user's service manager watches Homebrew's opt link instead. Homebrew
// replaces that link once per upgrade. launchd follows a watched link to its
// old target and misses the change, so on macOS the directory holding the
// links is watched.
//
// Homebrew can still change the new files after it replaces the link, and
// holds the formula's lock until it is done. A change during a run starts no
// second run, so the script looks at the link again before it ends.
const watcherScript = `exec >>"$2" 2>&1
link=$1/opt/tightbeam
lock=$1/var/homebrew/locks/tightbeam.formula.lock
locked() {
  [ -e "$lock" ] || return 1
  if [ -r /proc/locks ]; then grep -q ":$(stat -c %i "$lock") " /proc/locks
  else [ -n "$(/usr/sbin/lsof -t "$lock" 2>/dev/null)" ]; fi
}
while :; do
  while locked; do sleep 1; done
  tries=0
  until [ -x "$link/bin/tightbeam" ]; do
    tries=$((tries + 1))
    [ "$tries" -le 60 ] || exit 0
    sleep 1
  done
  before=$(readlink "$link")
  "$link/bin/tightbeam" upgrade --if-installed
  status=$?
  [ "$(readlink "$link")" != "$before" ] || exit "$status"
done
`;

function watcherFiles(prefix) {
  const program = ['/bin/sh', '-c', watcherScript, 'tightbeam-upgrade', prefix, upgradeLog];
  const variables = {
    HOME: home,
    PATH: [path.join(prefix, 'opt/node/bin'), path.join(prefix, 'bin'), '/usr/bin', '/bin', '/usr/sbin', '/sbin'].join(':'),
    TIGHTBEAM_BASE_DIR: base,
  };
  if (mac) {
    return { [path.join(home, 'Library/LaunchAgents/com.tightbeam.upgrade.plist')]: `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.tightbeam.upgrade</string>
<key>ProgramArguments</key><array>${program.map(plistString).join('')}</array>
<key>EnvironmentVariables</key><dict>
${Object.entries(variables).map(([key, value]) => `<key>${key}</key>${plistString(value)}`).join('\n')}
</dict>
<key>WatchPaths</key><array>${plistString(path.join(prefix, 'opt'))}</array>
</dict></plist>
` };
  }
  const units = path.join(home, '.config/systemd/user');
  return {
    [path.join(units, 'tightbeam-upgrade.service')]: `[Unit]
Description=Upgrade Tightbeam to its Homebrew package

[Service]
Type=oneshot
ExecStart=${program.map(unitArgument).join(' ')}
${unitEnvironment(variables)}
`,
    [path.join(units, 'tightbeam-upgrade.path')]: `[Unit]
Description=Upgrade Tightbeam after Homebrew upgrades its package

[Path]
PathChanged=${path.join(prefix, 'opt/tightbeam').replaceAll('%', '%%')}

[Install]
WantedBy=default.target
`,
  };
}

function watcherInstalled(prefix) {
  return Object.entries(watcherFiles(prefix)).every(([file, contents]) =>
    fs.existsSync(file) && fs.readFileSync(file, 'utf8') === contents);
}

function installWatcher(prefix) {
  const files = watcherFiles(prefix);
  for (const [file, contents] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, contents);
  }
  if (!mac) {
    run('systemctl', ['--user', 'daemon-reload']);
    run('systemctl', ['--user', 'enable', 'tightbeam-upgrade.path']);
    run('systemctl', ['--user', 'restart', 'tightbeam-upgrade.path']);
    return;
  }
  // launchd would end this process with the job it runs in. It reads the new
  // file at the next login.
  if (process.env.XPC_SERVICE_NAME === 'com.tightbeam.upgrade') return;
  command('launchctl', ['bootout', `gui/${account.uid}/com.tightbeam.upgrade`]);
  run('launchctl', ['bootstrap', `gui/${account.uid}`, Object.keys(files)[0]]);
}

function registerWatcher(prefix) {
  try {
    if (!watcherInstalled(prefix)) {
      try {
        installWatcher(prefix);
      } catch (error) {
        // Its files say that background upgrades work, so a later run tries again.
        removeWatcher();
        throw error;
      }
      console.log('From now on, Tightbeam upgrades itself in the background after each brew upgrade.');
    }
  } catch (error) {
    console.error(`Could not set up background upgrades: ${error.message} Run tightbeam upgrade after each brew upgrade.`);
  }
}

// Only a quick installation can upgrade without a password.
function removeWatcher() {
  const files = Object.keys(watcherFiles('/')).filter((file) => fs.existsSync(file));
  if (!files.length) return;
  if (mac) command('launchctl', ['bootout', `gui/${account.uid}/com.tightbeam.upgrade`]);
  else command('systemctl', ['--user', 'disable', '--now', 'tightbeam-upgrade.path']);
  for (const file of files) fs.rmSync(file, { force: true });
  if (!mac) command('systemctl', ['--user', 'daemon-reload']);
}

(args[0] === 'upgrade' ? upgradeCommand(args.slice(1)) : setup()).catch((error) => {
  console.error(error.message);
  process.exitCode = 1;
});
