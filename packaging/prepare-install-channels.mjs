import { copyFile, mkdir, readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { archives, platforms as supportedPlatforms, releaseIdentity, releaseUrl } from './npm/release.mjs';

const [tag, checksumFile, output, platform = "all"] = process.argv.slice(2);
const { version, build, npmVersion } = releaseIdentity(tag);
const selected = Object.keys(supportedPlatforms).filter(key => platform === 'all' || supportedPlatforms[key] === platform);
if (!selected.length) throw new Error('Unsupported candidate platform: ' + platform);
const platforms = archives(tag, await readFile(checksumFile, 'utf8'), selected);

function resource(name, platform) {
  if (!platforms[platform]) return '';
  const { name: archive, sha256 } = platforms[platform];
  return [
    '  on_' + name + ' do',
    '    url "' + releaseUrl(tag, archive) + '"',
    '    sha256 "' + sha256 + '"',
    '  end',
  ].join('\n');
}

const formula = `class Tightbeam < Formula
  desc "Run and coordinate AI agents"
  homepage "https://github.com/clickety-clacks/tightbeam"
  version "${version}"
  revision ${build}

  depends_on arch: :arm64 if OS.mac?
  depends_on arch: :x86_64 if OS.linux?
  depends_on "node"

${resource('macos', 'darwin-arm64')}

${resource('linux', 'linux-x64')}

  def install
    libexec.install Dir["*"]
    # Homebrew changes some packaged scripts, and an upgraded gateway
    # takes over a database only from files that match their release. Setup
    # unpacks this copy.
    cp cached_download, libexec/"release.tgz"
    bin.install_symlink libexec/"bin/tightbeam"
  end

  def caveats
    home = Pathname(Dir.home)
    if OS.mac?
      system_service = Pathname("/Library/LaunchDaemons/com.tightbeam.gateway.plist")
      user_service = home/"Library/LaunchAgents/com.tightbeam.gateway.plist"
      watcher = home/"Library/LaunchAgents/com.tightbeam.upgrade.plist"
    else
      system_service = Pathname("/etc/systemd/system/tightbeam.service")
      user_service = home/".config/systemd/user/tightbeam.service"
      watcher = home/".config/systemd/user/tightbeam-upgrade.path"
    end

    if system_service.exist?
      "To upgrade your running Tightbeam, run: #{opt_bin}/tightbeam upgrade"
    elsif user_service.exist? && watcher.exist?
      <<~EOS
        Your running Tightbeam upgrades itself in the background within a moment.
        To do it now and see the result, run: #{opt_bin}/tightbeam upgrade
      EOS
    elsif user_service.exist?
      <<~EOS
        To upgrade your running Tightbeam, run: #{opt_bin}/tightbeam upgrade
        After that, it upgrades itself in the background after each brew upgrade.
      EOS
    else
      "Run tightbeam setup to configure Tightbeam."
    end
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/tightbeam --version")
  end
end
`;

const npmOutput = join(output, 'npm');
await mkdir(npmOutput, { recursive: true });
for (const file of ['release.mjs', 'install.mjs', 'README.md']) {
  await copyFile(new URL('./npm/' + file, import.meta.url), join(npmOutput, file));
}
const manifest = JSON.parse(await readFile(new URL('./npm/package.json', import.meta.url), 'utf8'));
manifest.version = npmVersion;
manifest.tightbeamRelease = tag;
await writeFile(join(npmOutput, 'package.json'), JSON.stringify(manifest, null, 2) + '\n');
await writeFile(join(output, 'tightbeam.rb'), formula);
