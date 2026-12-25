import assert from 'node:assert/strict';
import childProcess from 'node:child_process';
import fs from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import timers from 'node:timers/promises';

process.removeAllListeners('warning');
const oldTag = 'v0.1.0+10';
const newTag = 'v0.2.0+20';
const commit = (letter) => letter.repeat(40);

if (process.env.UPGRADE_CASE) {
  // The upgrade process: a service manager with one gateway service whose
  // builds behave as the case says.
  const { DatabaseSync } = await import('node:sqlite');
  const scenario = process.env.UPGRADE_CASE;
  const { HOME: home, TIGHTBEAM_BASE_DIR: base, UPGRADE_LOG: log } = process.env;
  const current = path.join(home, '.local/share/tightbeam/current');
  const database = path.join(base, 'state.db');
  const record = (entry) => fs.appendFileSync(log, `${entry}\n`);
  const build = () => JSON.parse(fs.readFileSync(path.join(current, 'setup-build.json'), 'utf8'));
  let running = !['killed', 'stopped'].includes(scenario);
  let draining = 0;
  let starts = 0;
  let pid = 100;
  Object.defineProperty(process, 'platform', { value: 'linux' });
  os.userInfo = () => ({ uid: 1001, gid: 1001, username: 'fixture' });
  // Waiting takes no time here, but the clock moves as if it did.
  let waited = 0;
  const now = Date.now;
  Date.now = () => now() + waited;
  timers.setTimeout = async (milliseconds) => {
    waited += milliseconds;
    // The manager starts a build that exits again.
    if (running && !answers()) starts += 1;
  };
  const answers = () => build().tag === oldTag || !['broken', 'killed', 'interrupted'].includes(scenario);
  const { spawnSync } = childProcess;
  childProcess.spawnSync = (file, args) => {
    if (file === 'tar') return spawnSync('tar', args, { env: { PATH: '/usr/bin:/bin' } });
    if (args[0] === '--version') return { status: 0, stdout: '0.2.0\n' };
    if (file === 'systemd-run') { record(`systemd-run ${args.join(' ')}`); return { status: 0 }; }
    if (file === 'npm') return { status: 0, stdout: `${process.env.UPGRADE_NPM}\n` };
    if (file === 'npx') { record(`npx ${args.join(' ')}`); return { status: 0 }; }
    assert.equal(file, 'systemctl', `unexpected ${file} ${args}`);
    const verb = args[1];
    if (scenario === 'no manager') {
      // No user bus: every systemctl fails, and the gateway keeps running and writing.
      record(verb);
      if (verb === 'start') {
        const db = new DatabaseSync(database);
        db.exec("INSERT INTO work VALUES ('since')");
        db.close();
      }
      return { status: 1, stdout: '' };
    }
    if (verb === 'show' && args.some((arg) => arg.includes('ActiveState'))) {
      if (draining) draining -= 1;
      else running = false;
      return { status: 0, stdout: `ActiveState=${running ? 'deactivating' : 'inactive'}\nJob=${running ? 7 : 0}\n` };
    }
    if (verb === 'show') return { status: 0, stdout: `MainPID=${running ? pid : 0}\nNRestarts=${starts}\n` };
    record(`${verb} ${args.slice(2).join(' ')}`.trim());
    if (verb === 'enable' && scenario === 'no watcher') return { status: 1 };
    if (verb === 'stop' && scenario === 'stopping') {
      // Ctrl-C ends systemctl while the gateway is still finishing its turns.
      process.kill(process.pid, 'SIGINT');
      draining = 2;
      return { status: null, signal: 'SIGINT' };
    }
    if (verb === 'stop') running = false;
    if (verb === 'start') {
      running = true;
      starts = 0;
      pid += 1;
      record(`runs ${build().tag}`);
      if (build().tag === newTag) {
        // A first start migrates the database and takes ownership of it.
        const db = new DatabaseSync(database);
        if (!db.prepare("SELECT 1 FROM pragma_table_info('work') WHERE name = 'migrated'").get()) {
          db.exec('ALTER TABLE work ADD COLUMN migrated');
        }
        db.close();
        fs.writeFileSync(`${database}-shm`, 'stale');
        fs.writeFileSync(path.join(base, 'build-owner.json'), 'new');
        if (scenario === 'interrupted') {
          process.kill(process.pid, 'SIGINT');
          return { status: null, signal: 'SIGINT' };
        }
      }
    }
    return { status: 0 };
  };
  if (scenario === 'inside') {
    const read = fs.readFileSync;
    fs.readFileSync = (file, ...rest) => (file === '/proc/self/cgroup'
      ? '0::/user.slice/user-1001.slice/user@1001.service/app.slice/tightbeam.service\n' : read(file, ...rest));
  }
  globalThis.fetch = async (url) => {
    assert.ok(url.endsWith('/version'));
    if (!running || !answers()) throw new TypeError('refused');
    return Response.json({ server: 'tightbeam', version: build().tag === oldTag ? '0.1.0' : '0.2.0' });
  };
  syncBuiltinESMExports();
} else {
  const { DatabaseSync } = await import('node:sqlite');
  const source = fs.readFileSync(new URL('../src/setup.mjs', import.meta.url), 'utf8');

  const builds = '.local/share/tightbeam/builds';
  const downloads = '.local/share/tightbeam-install';

  function run(scenario, args, prepare = () => {}, packageTag = newTag, variables = {}) {
    const home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'setup-upgrade-')));
    const at = (...parts) => path.join(home, ...parts);
    const write = (file, text, mode = 0o600) => {
      fs.mkdirSync(path.dirname(at(file)), { recursive: true });
      fs.writeFileSync(at(file), text, { mode });
    };
    const makeBuild = (directory, tag, letter) => {
      write(`${directory}/setup-build.json`, JSON.stringify({ tag, commit: commit(letter) }));
      write(`${directory}/bin/tightbeam`, '', 0o755);
    };
    makeBuild(`${builds}/${commit('a')}`, oldTag, 'a');
    makeBuild(`${builds}/${commit('0')}`, 'v0.0.9+5', '0');
    makeBuild(`${downloads}/${'1'.repeat(64)}`, oldTag, 'a');
    makeBuild(`${downloads}/${'2'.repeat(64)}`, 'v0.0.9+5', '0');
    makeBuild(`${downloads}/${'3'.repeat(64)}`, 'v0.3.0+30', 'c');
    makeBuild(`${downloads}/${'4'.repeat(64)}`, packageTag, 'b');
    write(`${downloads}/notes`, 'not made by setup');
    fs.symlinkSync(at(builds, commit('a')), at('.local/share/tightbeam/current'));
    const unit = '.config/systemd/user/tightbeam.service';
    write(unit, '[Service]\nEnvironment="PATH=/usr/bin"\n');
    write('state/upgrade-backups/v0.0.9+5/state.db', 'older backup');
    write('state/build-owner.json', 'old');
    write('state/setup.json', JSON.stringify({
      mode: 'quick', host: 'fixture', port: 11373, version: '0.1.0', tag: oldTag, main: 'fixture', admin: 'fixture', ready: true,
    }));
    // Committed rows that are still only in the write-ahead log.
    const live = new DatabaseSync(at('live.db'));
    live.exec("PRAGMA journal_mode=WAL; CREATE TABLE hosts (name, ssh); INSERT INTO hosts VALUES ('here', NULL), ('far', 'me@far');");
    live.exec('PRAGMA wal_checkpoint(TRUNCATE); CREATE TABLE work (title); INSERT INTO work VALUES (\'kept\');');
    for (const suffix of ['', '-wal']) fs.copyFileSync(at(`live.db${suffix}`), at(`state/state.db${suffix}`));
    live.close();
    prepare({ at, write, makeBuild });
    const before = fs.readFileSync(at('state/setup.json'), 'utf8');
    const log = at('commands');
    fs.writeFileSync(log, '');
    const result = childProcess.spawnSync(process.execPath, [
      '--import', fileURLToPath(import.meta.url), '--input-type=module', '-e', source, '--',
      at(downloads, '4'.repeat(64), 'bin/tightbeam'), '[]', '[]', '', ...args,
    ], {
      env: { HOME: home, TMPDIR: home, PATH: at('bin'), TIGHTBEAM_BASE_DIR: at('state'),
        UPGRADE_CASE: scenario, UPGRADE_LOG: log, ...variables },
      encoding: 'utf8', input: '',
    });
    let rows;
    if (fs.existsSync(at('state/state.db'))) {
      const db = new DatabaseSync(at('state/state.db'));
      try {
        rows = db.prepare('SELECT * FROM work').all().map((row) => ({ ...row }));
      } finally {
        db.close();
      }
    }
    const list = (directory) => fs.readdirSync(at(directory)).sort();
    const seen = {
      ...result, rows, before,
      commands: fs.readFileSync(log, 'utf8').split('\n').filter(Boolean),
      receipt: JSON.parse(fs.readFileSync(at('state/setup.json'), 'utf8')),
      receiptText: fs.readFileSync(at('state/setup.json'), 'utf8'),
      program: fs.readFileSync(at('.local/share/tightbeam/current/bin/tightbeam'), 'utf8'),
      current: path.basename(fs.readlinkSync(at('.local/share/tightbeam/current'))),
      unit: fs.existsSync(at(unit)) ? fs.readFileSync(at(unit), 'utf8') : undefined,
      units: list('.config/systemd/user'),
      owner: fs.readFileSync(at('state/build-owner.json'), 'utf8'),
      builds: list(builds), downloads: list(downloads).map((name) => name.slice(0, 5)), backups: fs.statSync(at('state/upgrade-backups')).isDirectory() ? list('state/upgrade-backups') : [],
      oldBackup: fs.existsSync(at('state/upgrade-backups/v0.0.9+5')) ? list('state/upgrade-backups/v0.0.9+5') : [],
      elsewhere: fs.existsSync(at('elsewhere')) ? list('elsewhere') : [],
      state: list('state'),
    };
    fs.chmodSync(at(builds), 0o700);
    fs.rmSync(home, { recursive: true, force: true });
    return seen;
  }

  const upgradeCommands = ['stop tightbeam', 'start tightbeam', `runs ${newTag}`];
  const restored = (seen, label) => {
    assert.equal(seen.status, 1, `${label}: ${seen.stdout}${seen.stderr}`);
    assert.equal(seen.current, commit('a'), label);
    assert.deepEqual(seen.rows, [{ title: 'kept' }], label);
    assert.equal(seen.owner, 'old', label);
    assert.equal(seen.commands.at(-1), `runs ${oldTag}`, label);
    assert.equal(seen.receipt.tag, oldTag, label);
    assert.equal(seen.receipt.upgrade, undefined, label);
    assert.deepEqual(seen.backups.filter((name) => !name.startsWith('replaced-')), ['v0.0.9+5'], label);
    assert.match(seen.stderr, /Tightbeam 0\.1\.0\+10 is running again with its data\. The service log: journalctl --user -u tightbeam/, label);
  };

  // Setup from a newer package upgrades without a question, with or without the installed mode.
  for (const args of [[], ['--mode', 'quick'], ['upgrade'], ['upgrade', '--if-installed']]) {
    const seen = run('works', args);
    const label = args.join(' ');
    assert.equal(seen.status, 0, `${label}: ${seen.stderr}`);
    assert.equal(seen.stderr, '', label);
    assert.match(seen.stdout, /^Tightbeam 0\.2\.0\+20 is running\.$/m, label);
    assert.match(seen.stdout, /^Tightbeam on far still needs updating\. For each, run: tightbeam assimilate /m, label);
    assert.doesNotMatch(seen.stdout, /Choose quick or full|Install yes or no/, label);
    assert.deepEqual(seen.commands, upgradeCommands, label);
    assert.equal(seen.current, commit('b'), label);
    assert.deepEqual(seen.rows, [{ title: 'kept', migrated: null }], label);
    assert.deepEqual([seen.receipt.tag, seen.receipt.version, seen.receipt.main, seen.receipt.upgrade],
      [newTag, '0.2.0', 'fixture', undefined], label);
    assert.equal(seen.unit, '[Service]\nEnvironment="PATH=/usr/bin"\n', label);
    // The running build and the one before it stay; so does a newer download.
    assert.deepEqual(seen.builds, [commit('a'), commit('b')], label);
    assert.deepEqual(seen.downloads, ['11111', '33333', '44444', 'notes'], label);
    assert.deepEqual(seen.backups, [oldTag], label);
  }

  // A build that keeps stopping: the old one comes back with its data, rows in the write-ahead log included.
  {
    const seen = run('broken', ['upgrade', '--if-installed']);
    restored(seen, 'broken');
    assert.equal(seen.receipt.failed, newTag);
  }

  // An interrupted upgrade is undone too, but says nothing about the release.
  {
    const seen = run('interrupted', ['upgrade', '--if-installed']);
    restored(seen, 'interrupted');
    assert.equal(seen.receipt.failed, undefined);
  }

  // The watcher does not try a release again after it failed. A person does, and the watcher tries a newer one.
  {
    const failed = (tag) => ({ at, write }) => write('state/setup.json',
      JSON.stringify({ ...JSON.parse(fs.readFileSync(at('state/setup.json'), 'utf8')), failed: tag }));
    const skipped = run('works', ['upgrade', '--if-installed'], failed(newTag));
    assert.deepEqual([skipped.status, skipped.stdout, skipped.stderr, skipped.commands], [0, '', '', []]);
    assert.equal(skipped.receiptText, skipped.before);
    for (const [args, tag] of [[['upgrade'], newTag], [[], newTag], [['upgrade', '--if-installed'], 'v0.1.5+15']]) {
      const seen = run('works', args, failed(tag));
      const label = `${args.join(' ')} after ${tag}`;
      assert.equal(seen.status, 0, `${label}: ${seen.stderr}`);
      assert.deepEqual(seen.commands, upgradeCommands, label);
      assert.deepEqual([seen.receipt.tag, seen.receipt.failed], [newTag, undefined], label);
    }
  }

  // A failed backup starts the old build again and goes no further.
  {
    const seen = run('works', ['upgrade'], ({ at }) => {
      for (const suffix of ['', '-wal']) fs.rmSync(at(`state/state.db${suffix}`));
    });
    assert.equal(seen.status, 1);
    assert.match(seen.stderr, /failed: The database is missing\./);
    assert.deepEqual(seen.commands, ['stop tightbeam', 'start tightbeam', `runs ${oldTag}`]);
    assert.equal(seen.current, commit('a'));
    assert.deepEqual(seen.receipt, { ...JSON.parse(seen.before), failed: newTag });
  }

  // So does one that leaves nothing to write a backup to, or to clean up.
  {
    const seen = run('works', ['upgrade'], ({ at }) => {
      fs.rmSync(at('state/upgrade-backups'), { recursive: true });
      fs.writeFileSync(at('state/upgrade-backups'), 'a file');
    });
    assert.equal(seen.status, 1);
    assert.deepEqual(seen.commands, ['stop tightbeam', 'start tightbeam', `runs ${oldTag}`]);
    assert.match(seen.stderr, /Could not clean up after the upgrade: Error \(ENOTDIR\)[^]*is running again with its data/);
    assert.deepEqual([seen.receipt.tag, seen.receipt.upgrade], [oldTag, undefined]);
  }

  // Ctrl-C during the stop ends systemctl but not the stop, so the old build is started once it has stopped.
  {
    const seen = run('stopping', ['upgrade']);
    assert.equal(seen.status, 1);
    assert.match(seen.stderr, /The upgrade was interrupted/);
    assert.deepEqual(seen.commands, ['stop tightbeam', 'start tightbeam', `runs ${oldTag}`]);
    assert.deepEqual(seen.rows, [{ title: 'kept' }]);
    assert.deepEqual([seen.receipt.upgrade, seen.receipt.failed], [undefined, undefined]);
  }

  // A stop that cannot be confirmed changes nothing: the gateway may still be running.
  {
    const seen = run('no manager', ['upgrade']);
    assert.equal(seen.status, 1);
    assert.match(seen.stderr, /failed: systemctl failed: exit status 1[^]*is running again with its data/);
    assert.deepEqual(seen.commands, ['stop', 'show', 'show', 'start', 'show']);
    assert.deepEqual(seen.rows, [{ title: 'kept' }, { title: 'since' }]);
    assert.deepEqual([seen.current, seen.receipt.upgrade], [commit('a'), undefined]);
  }

  // Pruning leaves what setup did not make.
  {
    const strange = `${builds}/${commit('d')}`;
    const seen = run('works', ['upgrade'], ({ at, write }) => {
      write(`${strange}/notes`, 'mine');
      write(`${downloads}/${'5'.repeat(64)}`, 'mine');
      write('state/upgrade-backups/v0.0.9+5/notes', 'mine');
      write('elsewhere/state.db', 'mine');
      fs.symlinkSync(at('elsewhere'), at('state/upgrade-backups/v0.0.8+4'));
    });
    assert.equal(seen.status, 0, seen.stderr);
    assert.deepEqual(seen.builds, [commit('a'), commit('b'), commit('d')]);
    assert.deepEqual(seen.downloads, ['11111', '33333', '44444', '55555', 'notes']);
    assert.deepEqual(seen.backups, ['v0.0.8+4', 'v0.0.9+5', oldTag]);
    assert.deepEqual([seen.oldBackup, seen.elsewhere], [['notes'], ['state.db']]);
    assert.equal(seen.stderr, '');
  }

  // Trouble while getting ready never touches the running installation.
  {
    const seen = run('works', ['upgrade'], ({ at }) => fs.chmodSync(at('.local/share/tightbeam/builds'), 0o500));
    assert.equal(seen.status, 1);
    assert.deepEqual(seen.commands, []);
    assert.equal(seen.receiptText, seen.before);
  }

  // Leaves an upgrade as a kill does, once it switched builds or before that.
  const killed = (done, change) => ({ at, write, makeBuild }) => {
    const receipt = JSON.parse(fs.readFileSync(at('state/setup.json'), 'utf8'));
    const target = at(builds, commit('b'));
    makeBuild(`${builds}/${commit('b')}`, newTag, 'b');
    write('state/setup.json', JSON.stringify({ ...receipt,
      upgrade: { version: '0.2.0', tag: newTag, target, previous: at(builds, commit('a')) } }));
    const backup = `state/upgrade-backups/${oldTag}`;
    write(`${backup}/build-owner.json`, 'old');
    if (!done) {
      write(`${backup}/state.db`, 'half a copy');
      return;
    }
    const link = at('.local/share/tightbeam/current');
    fs.rmSync(link);
    fs.symlinkSync(target, link);
    const db = new DatabaseSync(at('state/state.db'));
    db.exec(`VACUUM INTO '${at(backup, 'state.db')}'; ${change}`);
    db.close();
    write('state/build-owner.json', 'new');
  };

  // The new build does not start: it is undone, then tried again. Its database is kept, in case it was used.
  {
    const seen = run('killed', ['upgrade'], killed(true, 'DELETE FROM work;'));
    restored(seen, 'killed');
    assert.deepEqual(seen.commands, ['start tightbeam', `runs ${newTag}`, 'stop tightbeam', 'start tightbeam', `runs ${oldTag}`,
      ...upgradeCommands, 'stop tightbeam', 'start tightbeam', `runs ${oldTag}`]);
    assert.equal(seen.backups.filter((name) => name.startsWith('replaced-')).length, 1);
    assert.match(seen.stdout, /The database it left is kept in .*\/upgrade-backups\/replaced-\d+\./);
  }

  // The new build ran, was used and was stopped: it starts again with that work.
  for (const args of [['upgrade', '--if-installed'], ['upgrade'], []]) {
    const seen = run('stopped', args, killed(true, "INSERT INTO work VALUES ('since');"));
    assert.equal(seen.status, 0, seen.stderr);
    assert.deepEqual(seen.commands, ['start tightbeam', `runs ${newTag}`]);
    // It ends like an upgrade that was not killed.
    assert.match(seen.stdout, /^Tightbeam 0\.2\.0\+20 is running\.\nTightbeam on far still needs updating/m);
    assert.deepEqual(seen.rows.map(({ title }) => title), ['kept', 'since']);
    assert.deepEqual([seen.receipt.tag, seen.receipt.upgrade], [newTag, undefined]);
  }

  // Killed before the switch: the database was never the new build's, so it stays.
  {
    const seen = run('stopped', ['upgrade'], killed(false));
    assert.equal(seen.status, 0, seen.stderr);
    assert.deepEqual(seen.commands, ['stop tightbeam', 'start tightbeam', `runs ${oldTag}`, ...upgradeCommands]);
    assert.deepEqual(seen.rows, [{ title: 'kept', migrated: null }]);
  }

  // A dry run prints the plan and changes nothing.
  for (const args of [['--dry-run'], ['upgrade', '--dry-run']]) {
    const seen = run('works', args);
    assert.equal(seen.status, 0, seen.stderr);
    assert.match(seen.stdout, /^- Upgrade Tightbeam 0\.1\.0\+10 to 0\.2\.0\+20 in quick mode/);
    assert.deepEqual(seen.commands, []);
    assert.equal(seen.receiptText, seen.before);
    assert.deepEqual(seen.builds, [commit('0'), commit('a')]);
    assert.ok(!seen.state.includes('upgrade.lock'));
  }

  // Nothing newer: the watcher's run is silent, and a person is told.
  {
    const silent = run('works', ['upgrade', '--if-installed'], undefined, oldTag);
    assert.deepEqual([silent.status, silent.stdout, silent.stderr, silent.commands], [0, '', '', []]);
    const latest = run('works', ['upgrade'], undefined, oldTag, { UPGRADE_NPM: '0.1.0-build.10' });
    assert.equal(latest.status, 0, latest.stderr);
    assert.equal(latest.stdout, 'Tightbeam 0.1.0+10 is running. It is the latest version.\n');
    const npx = run('works', ['upgrade'], undefined, oldTag, { UPGRADE_NPM: '0.2.0-build.20' });
    assert.deepEqual([npx.status, npx.commands], [0, ['npx --yes tightbeam@latest']]);
    // npx would download the release, so a dry run does not start it.
    const plan = run('works', ['upgrade', '--dry-run'], undefined, oldTag, { UPGRADE_NPM: '0.2.0-build.20' });
    assert.deepEqual([plan.status, plan.commands], [0, []]);
    assert.match(plan.stdout, /^- Upgrade Tightbeam 0\.1\.0\+10 to 0\.2\.0\+20 in quick mode/);
  }

  // A watcher that could not be registered leaves no files, so the next run tries again.
  for (const [scenario, watched] of [['works', true], ['no watcher', false]]) {
    const seen = run(scenario, ['upgrade'], ({ write, makeBuild }) => {
      makeBuild('opt/tightbeam/libexec', oldTag, 'a');
      write('bin/brew', '', 0o755);
    }, oldTag);
    assert.equal(seen.status, 0, seen.stderr);
    assert.deepEqual(seen.units, watched
      ? ['tightbeam-upgrade.path', 'tightbeam-upgrade.service', 'tightbeam.service'] : ['tightbeam.service']);
    assert.match(watched ? seen.stdout : seen.stderr, watched ? /From now on/ : /Could not set up background upgrades/);
  }

  // Without its service file, an installation is not set up again from the newer package.
  for (const args of [[], ['upgrade'], ['--dry-run']]) {
    const seen = run('works', args, ({ at }) => fs.rmSync(at('.config/systemd/user/tightbeam.service')));
    assert.deepEqual([seen.status, seen.commands, seen.receiptText], [1, [], seen.before]);
    assert.match(seen.stderr, /service file is missing\. To put it back, run: .*\/\.local\/bin\/tightbeam setup --mode quick/);
  }

  // No installation, or one that setup did not make.
  {
    const text = (args) => {
      const home = fs.mkdtempSync(path.join(os.tmpdir(), 'setup-upgrade-none-'));
      try {
        fs.mkdirSync(path.join(home, 'state'));
        if (args.managed) fs.writeFileSync(path.join(home, 'state/state.db'), '');
        return childProcess.spawnSync(process.execPath, ['--input-type=module', '-e', source, '--', '/none/bin/tightbeam',
          '[]', '[]', '', 'upgrade', ...args.flags], {
          env: { HOME: home, PATH: '', TIGHTBEAM_BASE_DIR: path.join(home, 'state') }, encoding: 'utf8' });
      } finally {
        fs.rmSync(home, { recursive: true, force: true });
      }
    };
    const quiet = text({ flags: ['--if-installed'], managed: true });
    assert.deepEqual([quiet.status, quiet.stdout, quiet.stderr], [0, '', '']);
    assert.match(text({ flags: [], managed: true }).stderr, /managed outside setup.*docs\/UPGRADE\.md/);
    assert.match(text({ flags: [] }).stderr, /not installed here\. Run tightbeam setup\./);
  }

  // An agent inside Tightbeam hands the upgrade to a process that outlives the gateway.
  // So does one that first has to finish an upgrade that was killed.
  for (const prepare of [undefined, killed(false), killed(true, 'DELETE FROM work;')]) {
    const seen = run('inside', ['upgrade'], prepare);
    assert.equal(seen.status, 0, seen.stderr);
    assert.equal(seen.commands.length, 1);
    assert.match(seen.commands[0], /^systemd-run --user .*--setenv=TIGHTBEAM_UPGRADE_OUTSIDE=1 .*\/bin\/tightbeam upgrade$/);
    assert.match(seen.stdout, /continues in the background/);
    assert.equal(seen.receiptText, seen.before);
  }

  // Homebrew changes some files in its package; the release archive in it is what gets installed.
  {
    const seen = run('works', [], ({ at, write, makeBuild }) => {
      makeBuild('release/tightbeam', newTag, 'b');
      write('release/tightbeam/bin/tightbeam', 'as released', 0o755);
      const packaged = at(downloads, '4'.repeat(64));
      const made = childProcess.spawnSync('tar', ['-czf', path.join(packaged, 'release.tgz'), '-C', at('release'), 'tightbeam']);
      assert.equal(made.status, 0);
      fs.writeFileSync(path.join(packaged, 'bin/tightbeam'), 'changed by Homebrew');
    });
    assert.equal(seen.status, 0, seen.stderr);
    assert.equal(seen.current, commit('b'));
    assert.equal(seen.program, 'as released');
  }

  // Versioned Homebrew paths in the service file become Homebrew's stable ones, before the service stops.
  {
    const seen = run('works', [], ({ write }) => write('.config/systemd/user/tightbeam.service',
      'Environment="PATH=/brew/Cellar/node/24.1.0/bin:/brew/Cellar/tightbeam/0.1.18_10/bin:/usr/bin"\n'));
    assert.equal(seen.status, 0, seen.stderr);
    assert.equal(seen.unit, 'Environment="PATH=/brew/opt/node/bin:/brew/opt/tightbeam/bin:/usr/bin"\n');
    assert.deepEqual(seen.commands, ['daemon-reload', ...upgradeCommands]);
  }
}
