#!/usr/bin/env node
// Runs OpenCode for Tightbeam. Four modes, each given one JSON specification:
//
//   compose  write OpenCode's configuration and sign-ins into its private home
//   catalog  compose, then print the models OpenCode offers with them
//   check    ask one model for one word, to learn whether it answers again
//   acp      run `opencode acp`, adding what its ACP replies leave out
//
// The sign-ins belong to other harnesses on this host. compose reads the API
// keys from their files and never writes to those files.
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawn, spawnSync } = require('node:child_process');

const REQUEST_TIMEOUT_MS = 10000;

function readJson(file) {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return null; }
}
function readText(file) {
  try { return fs.readFileSync(file, 'utf8').trim(); }
  catch (error) { if (error.code === 'ENOENT' || error.code === 'EPERM') return ''; throw error; }
}
function text(value) {
  return typeof value === 'string' && value.trim() !== '' ? value.trim() : null;
}
function write(file, content, mode) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const staged = `${file}.${process.pid}.new`;
  fs.writeFileSync(staged, content, { mode });
  fs.renameSync(staged, file);
}

function places(home) {
  return {
    XDG_CONFIG_HOME: path.join(home, 'config'),
    XDG_DATA_HOME: path.join(home, 'data'),
    XDG_STATE_HOME: path.join(home, 'state'),
    XDG_CACHE_HOME: path.join(home, 'cache'),
  };
}
const authFile = home => path.join(places(home).XDG_DATA_HOME, 'opencode', 'auth.json');

function childEnv(home) {
  const env = {};
  // Settings OpenCode would take from the gateway's own environment.
  for (const [name, value] of Object.entries(process.env)) {
    if (!name.startsWith('OPENCODE')) env[name] = value;
  }
  return Object.assign(env, places(home), {
    // OpenCode looks for the user's own skills, instructions and settings here.
    OPENCODE_TEST_HOME: home,
    OPENCODE_DISABLE_EXTERNAL_SKILLS: '1',
    OPENCODE_DISABLE_AUTOUPDATE: '1',
    // zsh keeps here-documents in /tmp unless told otherwise, and a sandbox has its own.
    TMPPREFIX: process.env.TMPPREFIX ?? path.join(os.tmpdir(), 'zsh'),
  });
}

// An API key from another harness's sign-in file. A subscription sign-in is
// not one, and `metadata` is the authority on which of the two a file holds.
function apiKey(source) {
  if (!source.file) return null;
  if (source.metadata && readJson(source.metadata)?.kind !== 'api_key') return null;
  const bytes = readText(source.file);
  if (!bytes) return null;
  let value = null;
  try { value = JSON.parse(bytes); } catch { return bytes; }
  if (value === null || typeof value !== 'object') return bytes;
  for (const field of source.field ?? []) value = value?.[field];
  return text(value);
}

// A provider can put the key it refused in its answer.
function mask(value, keys) {
  return keys.reduce((result, key) => result.split(key).join('[REDACTED]'), value);
}

async function localProvider(record) {
  const headers = record.apiKey ? { authorization: `Bearer ${record.apiKey}` } : {};
  const response = await fetch(`${record.endpoint}/models`, {
    headers, signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  });
  const body = await response.text();
  if (!response.ok) {
    const keys = record.apiKey ? [record.apiKey] : [];
    throw Object.assign(new Error(mask(body, keys).slice(0, 500)), { status: response.status });
  }
  let listed;
  try { listed = JSON.parse(body).data; } catch { listed = null; }
  const models = {};
  for (const model of Array.isArray(listed) ? listed : []) {
    const id = text(model?.id);
    if (!id) continue;
    const context = Number.isInteger(model.max_model_len) && model.max_model_len > 0 ? model.max_model_len : 131072;
    models[id] = { name: id, tool_call: true, limit: { context, output: Math.min(32768, context) } };
  }
  if (Object.keys(models).length === 0) throw new Error('the endpoint lists no models');
  return models;
}

async function compose(spec) {
  const home = spec.home;
  const xdg = places(home);
  const configDir = path.join(xdg.XDG_CONFIG_HOME, 'opencode');
  const configFile = path.join(configDir, 'opencode.json');
  const previous = readJson(configFile)?.provider ?? {};
  const auth = {};
  const provider = {};
  const errors = {};

  for (const source of spec.sources) {
    const key = apiKey(source);
    if (!key) continue;
    auth[source.id] = { type: 'api', key };
    if (source.baseURL) provider[source.id] = { options: { baseURL: source.baseURL } };
  }

  let names = [];
  try { names = fs.readdirSync(spec.local).filter(name => name.endsWith('.json')).sort(); }
  catch (error) { if (error.code !== 'ENOENT') throw error; }
  await Promise.all(names.map(async file => {
    const record = readJson(path.join(spec.local, file));
    const name = path.basename(file, '.json');
    if (record?.name !== name || !text(record.endpoint)) return;
    // The name can also be that of a provider above, which is another one.
    const id = spec.sources.some(source => source.id === name) ? name + spec.localSuffix : name;
    let models;
    try { models = await localProvider(record); }
    catch (error) {
      errors[id] = { status: error.status ?? null, message: String(error.cause?.code ?? error.message) };
      // An endpoint that is down for the moment keeps the models it had.
      models = previous[id]?.models;
      if (!models) return;
    }
    const baseURL = record.endpoint.endsWith('/v1') ? record.endpoint : `${record.endpoint}/v1`;
    provider[id] = {
      name, npm: '@ai-sdk/openai-compatible', options: { baseURL }, models,
      // OpenCode adds its own list for a name it knows.
      whitelist: Object.keys(models),
    };
    // A keyless endpoint still needs a value, or OpenCode leaves it out.
    auth[id] = { type: 'api', key: text(record.apiKey) ?? 'local' };
  }));

  const config = {
    $schema: 'https://opencode.ai/config.json',
    autoupdate: false,
    share: 'disabled',
    // Only what Tightbeam has a sign-in for, whatever the environment holds.
    enabled_providers: Object.keys(auth).sort(),
    provider,
    // Tightbeam's rails decide; the plugin runs them before every tool call.
    permission: { '*': 'allow', skill: { '*': 'allow', [spec.identitySkill]: 'deny' } },
    // Relative paths are looked up in each session's directory.
    skills: { paths: [path.join(home, 'skills'), '.agents/skills', spec.sessionSkills] },
    // Titles are for OpenCode's own screens and cost a model call.
    agent: { title: { disable: true } },
  };
  write(configFile, JSON.stringify(config, null, 2), 0o600);
  write(authFile(home), JSON.stringify(auth), 0o600);

  // OpenCode installs its plugin types from npm beside any plugin, and waits for
  // that before it starts. The plugin needs none, so say they are there.
  fs.mkdirSync(path.join(configDir, 'node_modules'), { recursive: true });
  // It also adds this file when it is missing, which a sandbox refuses.
  write(path.join(configDir, '.gitignore'), '*\n', 0o600);
  const dependencies = { '@opencode-ai/plugin': '*' };
  write(path.join(configDir, 'package.json'), JSON.stringify({ private: true, dependencies }), 0o600);
  write(path.join(configDir, 'package-lock.json'),
    JSON.stringify({ lockfileVersion: 3, packages: { '': { dependencies } } }), 0o600);
  return { providers: config.enabled_providers, errors };
}

function catalogModels(output) {
  const models = [];
  let lines = null;
  for (const line of output.split('\n')) {
    if (line === '{') lines = [];
    if (lines) lines.push(line);
    if (line === '}' && lines) {
      const model = JSON.parse(lines.join('\n'));
      models.push({
        provider: model.providerID, id: model.id, name: model.name, status: model.status,
        limit: model.limit, variants: Object.keys(model.variants ?? {}),
        input: Object.entries(model.capabilities?.input ?? {}).filter(([, on]) => on).map(([kind]) => kind),
        tools: model.capabilities?.toolcall === true,
      });
      lines = null;
    }
  }
  return models;
}

// It has a home of its own: two OpenCode programs that start in a new home at
// once both create its database, and one of them fails.
async function catalog(spec) {
  const home = path.join(spec.home, 'catalog');
  const composed = await compose({ ...spec, home });
  let models = [];
  if (composed.providers.length > 0) {
    const run = spawnSync('opencode', ['models', '--verbose', '--pure'], {
      cwd: home, env: childEnv(home), encoding: 'utf8', maxBuffer: 64 * 1024 * 1024,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    if (run.error) throw run.error;
    if (run.status !== 0) throw new Error(`opencode models exited ${run.status}: ${run.stderr.trim().slice(0, 500)}`);
    models = catalogModels(run.stdout);
  }
  return { ...composed, models };
}

// --- check -------------------------------------------------------------------

function readEvents(file, offset) {
  const bytes = fs.readFileSync(file);
  const end = Math.max(bytes.lastIndexOf(10) + 1, offset);
  const events = bytes.subarray(offset, end).toString('utf8').split('\n').filter(Boolean).map(line => JSON.parse(line));
  return { events, offset: end };
}

// It runs in a home of its own, so it leaves the sessions' history alone.
async function check(spec) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), 'tightbeam-opencode-check-'));
  try {
    const composed = await compose({ ...spec, home });
    const [provider] = spec.model.split('/');
    if (!composed.providers.includes(provider)) {
      const error = composed.errors[provider]?.message;
      return error ? { ...composed, outcome: 'failed', error } : { ...composed, outcome: 'uncheckable', error: `no API key for ${provider}` };
    }
    const keys = Object.values(readJson(authFile(home))).map(entry => entry.key);
    const configDir = path.join(places(home).XDG_CONFIG_HOME, 'opencode');
    const configFile = path.join(configDir, 'opencode.json');
    const config = readJson(configFile);
    config.agent.check = { mode: 'primary', prompt: 'Answer in one word.', permission: { '*': 'deny' } };
    write(configFile, JSON.stringify(config), 0o600);
    // The sessions' plugin, which says when OpenCode is waiting out a limit.
    const plugin = path.join('plugin', 'tightbeam.js');
    write(path.join(configDir, plugin),
      fs.readFileSync(path.join(places(spec.home).XDG_CONFIG_HOME, 'opencode', plugin)), 0o600);

    const events = path.join(home, 'events.jsonl');
    fs.writeFileSync(events, '', { mode: 0o600 });
    const env = childEnv(home);
    env.TIGHTBEAM_OPENCODE_PLUGIN = JSON.stringify({ events, auth: authFile(home), original: {} });
    const args = ['run', '--model', spec.model, '--agent', 'check', '--title', 'check', 'Reply with OK.'];
    const child = spawn('opencode', args, { cwd: home, env, stdio: ['ignore', 'pipe', 'pipe'] });
    let output = '';
    for (const stream of [child.stdout, child.stderr]) stream.on('data', chunk => { output = (output + chunk).slice(-4000); });
    let expired = false;
    const timer = setTimeout(() => { expired = true; child.kill('SIGKILL'); }, spec.timeoutMs);
    const status = await new Promise((resolve, reject) => {
      child.on('error', reject);
      child.on('close', resolve);
    });
    clearTimeout(timer);

    const failure = readEvents(events, 0).events.findLast(event => event.type !== 'loaded');
    if (failure) {
      const error = failure.message ?? failure.error?.data?.message ?? failure.error?.name;
      return { ...composed, outcome: 'failed', error: String(error) };
    }
    if (expired) return { ...composed, outcome: 'inconclusive', error: 'the check timed out' };
    if (status === 0) return { ...composed, outcome: 'succeeded', error: null };
    return { ...composed, outcome: 'uncheckable', error: mask(output.trim(), keys) };
  } finally { fs.rmSync(home, { recursive: true, force: true }); }
}

// --- acp ---------------------------------------------------------------------

function real(directory) {
  try { return fs.realpathSync(directory); } catch { return path.resolve(directory); }
}

function acp(spec) {
  const home = spec.home;
  const original = {};
  for (const name of Object.keys(places(home))) original[name] = process.env[name] ?? null;
  // The plugin appends here before OpenCode sends the reply the line belongs to,
  // so a reply that has arrived finds its line already written.
  const events = path.join(home, 'state', `tightbeam-events-${process.pid}.jsonl`);
  fs.mkdirSync(path.dirname(events), { recursive: true });
  fs.writeFileSync(events, '', { mode: 0o600 });
  const env = childEnv(home);
  env.TIGHTBEAM_OPENCODE_PLUGIN = JSON.stringify({ events, auth: authFile(home), original });
  const child = spawn('opencode', ['acp'], { cwd: home, env, stdio: ['pipe', 'pipe', 'inherit'] });

  let offset = 0;
  let server = null;
  const loaded = new Set();
  const failures = new Map();
  function noteEvents() {
    const read = readEvents(events, offset);
    offset = read.offset;
    for (const event of read.events) {
      if (event.type === 'loaded') { loaded.add(real(event.directory)); server = event.server; }
      else failures.set(event.sessionID, event);
    }
  }

  function turnError(failure) {
    if (failure.type === 'limit') {
      const message = failure.message;
      return {
        code: -32603, message: `OpenCode stopped at a provider limit: ${message}`,
        data: {
          errorKind: 'opencode_provider_limit', provider: failure.provider,
          resetAt: failure.resetAt, finalError: message,
        },
      };
    }
    const data = failure.error?.data ?? {};
    const message = String(data.message ?? failure.error?.name ?? 'unknown error').slice(0, 1000);
    return {
      code: -32603, message: `OpenCode turn failed: ${message}`,
      data: {
        errorKind: 'opencode_turn_failed', errorName: failure.error?.name ?? null,
        statusCode: data.statusCode ?? null, finalError: message,
        responseBody: data.responseBody?.slice(0, 2000) ?? null,
        retryAfter: data.responseHeaders?.['retry-after'] ?? null,
      },
    };
  }

  // OpenCode gives a missing conversation and a broken one the same answer.
  async function missing(sessionID) {
    if (!server) return false;
    try {
      const response = await fetch(new URL(`/session/${encodeURIComponent(sessionID)}`, server), {
        signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
      });
      return response.status === 404;
    } catch { return false; }
  }

  const requests = new Map();
  // OpenCode announces a changed setting and then answers the request that changed
  // it with the same settings. The answer to the next request can overtake the
  // announcement, which would then bring the older settings back.
  function answered(message) {
    if (message.params?.update?.sessionUpdate !== 'config_option_update') return false;
    return [...requests.values()].some(request =>
      request.method === 'session/set_config_option' && request.params?.sessionId === message.params.sessionId);
  }
  async function reply(message) {
    const request = requests.get(message.id);
    if (!request) return message;
    requests.delete(message.id);
    noteEvents();
    const sessionID = request.params?.sessionId;
    if (request.method === 'session/prompt') {
      const failure = failures.get(sessionID);
      failures.delete(sessionID);
      if (failure && (message.error || failure.type === 'limit')) {
        return { jsonrpc: '2.0', id: message.id, error: turnError(failure) };
      }
      return message;
    }
    if (message.error) {
      if (sessionID && message.error.data?.service === 'session' && await missing(sessionID)) {
        return {
          jsonrpc: '2.0', id: message.id,
          error: { code: -32602, message: `Invalid params: session not found: ${sessionID}`, data: { sessionId: sessionID } },
        };
      }
      return message;
    }
    // Without the plugin, nothing would run the rails.
    if (request.params?.cwd && !loaded.has(real(request.params.cwd))) {
      return {
        jsonrpc: '2.0', id: message.id,
        error: { code: -32603, message: 'OpenCode did not load the Tightbeam plugin, so its rails would not run', data: { errorKind: 'opencode_plugin_missing' } },
      };
    }
    return message;
  }

  function lines(stream, handle) {
    let rest = '';
    stream.setEncoding('utf8');
    stream.on('data', chunk => {
      const parts = (rest + chunk).split('\n');
      rest = parts.pop();
      for (const part of parts) if (part.trim()) handle(part);
    });
  }

  lines(process.stdin, line => {
    const message = JSON.parse(line);
    if (message.method && message.id !== undefined) {
      requests.set(message.id, message);
      if (message.method === 'session/prompt') { noteEvents(); failures.delete(message.params?.sessionId); }
    }
    child.stdin.write(line + '\n');
  });
  process.stdin.on('end', () => child.stdin.end());
  child.stdin.on('error', () => {});

  // One at a time, so nothing overtakes a reply that is still being looked at.
  let queue = Promise.resolve();
  lines(child.stdout, line => {
    queue = queue.then(async () => {
      let out = line;
      let message = null;
      try { message = JSON.parse(line); } catch { process.stderr.write(line + '\n'); return; }
      if (answered(message)) return;
      if (message.id !== undefined && !message.method) out = JSON.stringify(await reply(message));
      process.stdout.write(out + '\n');
    });
  });

  for (const signal of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(signal, () => child.kill(signal));
  child.on('error', error => {
    console.error(`OpenCode could not start: ${error.message}`);
    fs.rmSync(events, { force: true });
    process.exit(1);
  });
  child.on('close', async (code, signal) => {
    await queue;
    fs.rmSync(events, { force: true });
    if (signal) { process.removeAllListeners(signal); process.kill(process.pid, signal); }
    else process.exit(code);
  });
}

async function main() {
  const [mode, argument] = process.argv.slice(2);
  const spec = JSON.parse(argument);
  process.umask(0o077);
  if (mode === 'acp') return acp(spec);
  const result = await { compose, catalog, check }[mode](spec);
  process.stdout.write(JSON.stringify(result) + '\n');
}
main().catch(error => { console.error(`OpenCode ${process.argv[2]} failed: ${error.message}`); process.exitCode = 1; });
