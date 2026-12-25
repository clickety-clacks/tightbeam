// The compatibility statement a release carries, computed from the matrix cells that passed.
// A cell whose compatibility set failed, that was not run, or that did not run the compatibility set is
// left out; nothing here is written by hand.
//
// Usage: node compat/harklight/declare.mjs <tightbeam|harklight-agent|harklight-server> <version> <results dir> <compatibility.json out> [<Harklight API version>]
// Reads every cell.json under <results dir> (written by compat/harklight/action.yml), writes
// compatibility.json and prints the release-notes line.
import fs from 'node:fs';
import path from 'node:path';

// Product name on the command line → key in cell.json and compatibility.json, and its display name.
const KEYS = { tightbeam: 'tightbeam', 'harklight-agent': 'harklightAgent', 'harklight-server': 'harklightServer' };
const NAMES = { tightbeam: 'Tightbeam', harklightAgent: 'Harklight Agent', harklightServer: 'Harklight Server' };
// What each product declares, in the order its line names them.
const OTHERS = {
  tightbeam: ['harklightAgent', 'harklightServer'],
  harklightAgent: ['tightbeam', 'harklightServer'],
  harklightServer: ['harklightAgent', 'tightbeam'],
};

const parts = version => version.split('.').map(Number);
const byVersion = (left, right) => parts(left).map((part, index) => part - parts(right)[index]).find(Boolean) ?? 0;

export function readCells(resultsDir) {
  const cells = [];
  const walk = dir => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const file = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(file);
      else if (entry.name === 'cell.json') cells.push(JSON.parse(fs.readFileSync(file, 'utf8')));
    }
  };
  if (fs.existsSync(resultsDir)) walk(resultsDir);
  return cells;
}

// A cell is evidence of support when its compatibility set and its scratch_only check passed; other
// scenarios are report rows and never remove a version (Harklight Release's ruling). A cell that did
// not run the compatibility set (the deliberately incompatible Agents of the incompatibility scenario)
// never counts. A cell from a harness without per-scenario results counts when it passed.
export function supports(cell) {
  if (cell.supportEvidence === false) return false;
  if (!Array.isArray(cell.scenarios)) return cell.passed === true;
  return cell.scenarios.some(scenario => scenario.name === 'compat' && scenario.passed === true)
    && !(cell.operations ?? []).some(operation => operation.scenario === 'cell' && operation.status !== 'pass');
}

export function declare(product, version, cells, apiVersion = null) {
  const key = KEYS[product];
  if (!key) throw new Error(`Unknown product ${product}.`);
  const others = OTHERS[key];
  const passed = cells.filter(cell => supports(cell) && cell.versions?.[key] === version);
  const supported = Object.fromEntries(others.map(other => [other,
    [...new Set(passed.map(cell => cell.versions[other]).filter(Boolean))].sort(byVersion)]));
  const list = versions => (versions.length ? versions.join(', ') : 'None verified');
  // A Tightbeam package that ships its own Agent says which; whether it passed shows in the list above.
  const ships = [...new Set(cells.filter(cell => cell.bundledAgent === true && cell.versions?.[key] === version)
    .map(cell => cell.versions.harklightAgent).filter(Boolean))];
  // A Tightbeam release names the Harklight API version its code speaks (priv/harklight-api-version).
  const line = `Compatible with ${NAMES[others[0]]}: ${list(supported[others[0]])}. ` +
    `${NAMES[others[1]]}: ${list(supported[others[1]])}.` +
    (ships.length ? ` Ships Harklight Agent: ${ships.join(', ')}.` : '') +
    (apiVersion ? ` Harklight API version: ${apiVersion}.` : '');
  const compatibility = {
    format: 'harklight-compatibility/v1',
    product,
    version,
    statement: line,
    ...Object.fromEntries(others.map(other => [other, { supportedVersions: supported[other] }])),
    ...(ships.length ? { shipsHarklightAgent: ships[0] } : {}),
    ...(apiVersion ? { harklightApiVersion: apiVersion } : {}),
    tested: passed.map(cell => ({ versions: cell.versions, run: cell.run })),
  };
  return { line, compatibility };
}

if (process.argv[1] && import.meta.url.endsWith(process.argv[1].split('/').at(-1))) {
  const [product, version, resultsDir, out, apiVersion] = process.argv.slice(2);
  if (!out) throw new Error('Usage: declare.mjs <product> <version> <results dir> <compatibility.json out> [<Harklight API version>]');
  const { line, compatibility } = declare(product, version, readCells(resultsDir), apiVersion || null);
  fs.writeFileSync(out, `${JSON.stringify(compatibility, null, 2)}\n`);
  process.stdout.write(`${line}\n`);
}
