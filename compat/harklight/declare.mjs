// The compatibility statement a release carries, computed from the matrix cells that passed.
// A cell that failed or was not run is left out; nothing here is written by hand.
//
// Usage: node compat/harklight/declare.mjs <tightbeam|harklight-agent|harklight-server> <version> <results dir> <compatibility.json out>
// Reads every cell.json under <results dir> (written by .github/workflows/harklight-compat.yml),
// writes compatibility.json and prints the release-notes line.
import fs from 'node:fs';
import path from 'node:path';

const NAMES = { tightbeam: 'Tightbeam', 'harklight-agent': 'Harklight Agent', 'harklight-server': 'Harklight Server' };
// What each product declares, in the order its line names them.
const OTHERS = {
  tightbeam: ['harklight-agent', 'harklight-server'],
  'harklight-agent': ['tightbeam', 'harklight-server'],
  'harklight-server': ['harklight-agent', 'tightbeam'],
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

export function declare(product, version, cells) {
  const others = OTHERS[product];
  if (!others) throw new Error(`Unknown product ${product}.`);
  const passed = cells.filter(cell => cell.passed === true && cell.versions?.[product] === version);
  const supported = Object.fromEntries(others.map(other => [other,
    [...new Set(passed.map(cell => cell.versions[other]).filter(Boolean))].sort(byVersion)]));
  const list = versions => (versions.length ? versions.join(', ') : 'None verified');
  const line = `Compatible with ${NAMES[others[0]]}: ${list(supported[others[0]])}. ` +
    `${NAMES[others[1]]}: ${list(supported[others[1]])}.`;
  const compatibility = {
    format: 'harklight-compatibility/v1',
    product,
    version,
    statement: line,
    ...Object.fromEntries(others.map(other => [other, { supportedVersions: supported[other] }])),
    tested: passed.map(cell => ({ versions: cell.versions, run: cell.run })),
  };
  return { line, compatibility };
}

if (process.argv[1] && import.meta.url.endsWith(process.argv[1].split('/').at(-1))) {
  const [product, version, resultsDir, out] = process.argv.slice(2);
  if (!out) throw new Error('Usage: declare.mjs <product> <version> <results dir> <compatibility.json out>');
  const { line, compatibility } = declare(product, version, readCells(resultsDir));
  fs.writeFileSync(out, `${JSON.stringify(compatibility, null, 2)}\n`);
  process.stdout.write(`${line}\n`);
}
