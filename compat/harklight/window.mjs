// Which releases a compatibility check covers: the release marked latest, plus the one before it.
// Read from the public releases at the time of use, never from a list kept here.
// The rule is the one Harklight Chat uses for Tightbeam (tightbeam-chat scripts/compat/window.mjs).
//
// Usage: node compat/harklight/window.mjs <tightbeam|harklight-agent|harklight-server> [--current]
// Prints a JSON array of {version, tag}, oldest first. --current prints only the latest release.

export const REPOSITORIES = {
  tightbeam: 'clickety-clacks/tightbeam',
  'harklight-agent': 'clickety-clacks/harklight-agent',
  'harklight-server': 'clickety-clacks/harklight-server',
};

// Tightbeam tags are vX.Y.Z+N; Harklight Agent and Server tags are vX.Y.Z.
const TAGS = {
  tightbeam: /^v(\d+)\.(\d+)\.(\d+)\+(\d+)$/,
  'harklight-agent': /^v(\d+)\.(\d+)\.(\d+)$/,
  'harklight-server': /^v(\d+)\.(\d+)\.(\d+)$/,
};

const compare = (left, right) => left.map((part, index) => part - right[index]).find(Boolean) ?? 0;

/**
 * The release marked latest, and the release before it. The current release is the one marked latest,
 * not the highest number. For Tightbeam the previous release is the newest build of the version numbered
 * below the current one. The Agent and Server cut several patch releases a day, so for them the previous
 * release is the previous release tag.
 */
export function supportWindow(product, releases, latestTag) {
  const tag = TAGS[product];
  if (!tag) throw new Error(`Unknown product ${product}.`);
  const builds = releases.filter(release => release.draft === false && release.prerelease === false)
    .map(release => ({ tag: release.tag_name, parts: tag.exec(release.tag_name ?? '')?.slice(1).map(Number) }))
    .filter(release => release.parts);
  const current = builds.find(release => release.tag === latestTag);
  if (!current) throw new Error(`The latest ${product} release ${latestTag} was not among the published releases.`);
  const width = product === 'tightbeam' ? 3 : current.parts.length;
  const previous = builds.filter(release => compare(release.parts.slice(0, width), current.parts.slice(0, width)) < 0)
    .sort((left, right) => compare(left.parts, right.parts)).at(-1);
  if (!previous) throw new Error(`No published ${product} release precedes ${latestTag}.`);
  return [previous, current].map(({ tag: name, parts }) => ({ version: parts.slice(0, 3).join('.'), tag: name }));
}

if (process.argv[1] && import.meta.url.endsWith(process.argv[1].split('/').at(-1))) {
  const [product, flag] = process.argv.slice(2);
  const repository = REPOSITORIES[product];
  if (!repository) throw new Error('Usage: window.mjs <tightbeam|harklight-agent|harklight-server> [--current]');
  const get = async path => {
    const response = await fetch(`https://api.github.com/repos/${repository}/${path}`, {
      headers: { accept: 'application/vnd.github+json', 'user-agent': 'harklight-compat-window',
        ...(process.env.GITHUB_TOKEN ? { authorization: `Bearer ${process.env.GITHUB_TOKEN}` } : {}) },
    });
    if (!response.ok) throw new Error(`${repository} releases returned HTTP ${response.status}.`);
    return response.json();
  };
  const [releases, latest] = await Promise.all([get('releases?per_page=100'), get('releases/latest')]);
  const window = supportWindow(product, releases, latest.tag_name);
  process.stdout.write(`${JSON.stringify(flag === '--current' ? window.slice(-1) : window)}\n`);
}
