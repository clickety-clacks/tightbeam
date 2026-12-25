// Makes the release after a staged one, for upgrade smokes: the same package
// under a later build number, commit and matching manifests, which a gateway
// needs to see before it takes over an existing database.
//
// usage: make-newer-package.mjs STAGE OUTPUT PLATFORM BUILDS-LATER [broken]
//
// A broken release overwrites the database when its service starts and exits,
// as a failed migration could, so only a restored backup brings the data back.
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const [stage, output, platform, later, broken] = process.argv.slice(2);
const read = (file) => JSON.parse(fs.readFileSync(file, 'utf8'));
const write = (file, value) => fs.writeFileSync(file, `${JSON.stringify(value)}\n`);
const sha256 = (value) => createHash('sha256').update(value).digest('hex');
const tar = (...args) => {
  const result = spawnSync('tar', args, { stdio: 'inherit' });
  if (result.status !== 0) throw new Error(`tar ${args[0]} failed`);
};

const staged = read(path.join(stage, 'release-provenance.json'));
const [, version, build] = staged.tag.match(/^v([^+]+)\+(\d+)$/);
const tag = `v${version}+${Number(build) + Number(later)}`;
// The gateway reports the start of its commit, which stays the same.
const commit = staged.commit.slice(0, -1) + ((parseInt(staged.commit.at(-1), 16) + Number(later)) % 16).toString(16);
const name = `tightbeam-${version}-${platform}-${commit.slice(0, 7)}.tgz`;

fs.mkdirSync(output, { recursive: true });
const work = fs.mkdtempSync(path.join(output, '.work-'));
tar('-xzf', path.join(stage, name), '-C', work);
const root = path.join(work, 'tightbeam');
write(path.join(root, 'setup-build.json'), { commit, tag });
const provenance = path.join(root, 'release-provenance.json');
write(provenance, { ...read(provenance), tag, commit });
if (broken) {
  fs.writeFileSync(path.join(root, 'bin/tightbeam-gateway'), `#!/bin/sh
echo 'This release does not start.' >&2
[ "$#" -gt 0 ] || echo 'not a database' >"$TIGHTBEAM_BASE_DIR/state.db"
exit 1
`);
}

// The same manifest packaging/payload-manifest.exs writes; hosted runners have no Elixir.
const manifest = path.join(root, `release/lib/tightbeam-${version}/build-manifest.json`);
const files = fs.readdirSync(root, { recursive: true, withFileTypes: true })
  .filter((entry) => !entry.isDirectory())
  .map((entry) => path.relative(root, path.join(entry.parentPath, entry.name)))
  .filter((file) => path.join(root, file) !== manifest)
  .sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))
  .map((file) => ({ path: file, sha256: sha256(fs.readFileSync(path.join(root, file))) }));
const encoded = files.map((file) => `${Buffer.byteLength(file.path)}:${file.path}:${file.sha256}\n`).join('');
write(manifest, { format: 'tightbeam-payload/v1', files, buildIdentity: sha256(`tightbeam-payload/v1\n${encoded}`) });

tar('-czf', path.join(output, name), '-C', work, 'tightbeam');
fs.rmSync(work, { recursive: true, force: true });
fs.writeFileSync(path.join(output, 'SHA256SUMS'), `${sha256(fs.readFileSync(path.join(output, name)))}  ${name}\n`);
write(path.join(output, 'release-provenance.json'), { ...staged, tag, commit, assets: [name] });
