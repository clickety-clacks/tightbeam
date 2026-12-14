#!/bin/sh
# Assemble the per-platform npm tarball. Run ON the target platform (no cross-compiling):
#   sh packaging/assemble.sh
# Produces tightbeam-<version>-<os>-<arch>.tgz installable via `npm install <file>`.
set -eu
cd "$(dirname "$0")/.."
VERSION=$(grep -oE '^version = "[^"]+"' cli/Cargo.toml | cut -d'"' -f2)
OS=$(uname -s | tr 'A-Z' 'a-z'); ARCH=$(uname -m); [ "$ARCH" = arm64 ] && ARCH=aarch64

# REFUSE AN UNSUPPORTED PLATFORM BY NAME. The ruling is darwin-arm64 and linux-x64 only.
# This used to map every non-aarch64 machine to npm's "x64" and build anyway, so a
# linux-arm64 box produced a package labelled x64 — npm would then happily install a
# binary that cannot run there. An unsupported platform is dirt to report, not a default
# to fall back on.
case "$OS-$ARCH" in
  darwin-aarch64|linux-x86_64) ;;
  *)
    echo "packaging: unsupported platform $OS-$ARCH." >&2
    echo "Supported: darwin-aarch64 (Apple silicon) and linux-x86_64." >&2
    echo "The package bundles a compiled runtime and CLI, so it must be built on the" >&2
    echo "platform it will run on. Build this one on a supported machine." >&2
    exit 1
    ;;
esac
TAR_METADATA_FLAGS=
if [ "$OS" = darwin ]; then
  # BSD tar records host metadata unless every class is disabled explicitly.
  TAR_METADATA_FLAGS="--no-mac-metadata --no-xattrs --no-acls --no-fflags"
fi

case "$ARCH" in aarch64) NPM_CPU=arm64 ;; x86_64) NPM_CPU=x64 ;; esac
OUT="_build/npm/tightbeam"
rm -rf _build/npm && mkdir -p "$OUT/bin"
# cli/Cargo.toml is the release version authority, but it is outside Mix's
# compiler inputs. Without an explicit project clean, changing only that file
# can leave _build/prod/lib/tightbeam-<old> in place and `mix release
# --overwrite` will faithfully repackage the stale application. Clean only the
# application (dependencies remain cached), then build the release whose
# version was read above.
MIX_ENV=prod mix clean
MIX_ENV=prod mix release tightbeam_gateway --overwrite --quiet
# The marker makes this CLI run only the bundled Harklight Agent, wherever it
# is copied. A source build has no marker and finds harklight-agent on PATH.
if [ "$OS-$ARCH" = linux-x86_64 ] && [ -n "${TIGHTBEAM_LINUX_CLI_DIR:-}" ]; then
  cli_dir=$TIGHTBEAM_LINUX_CLI_DIR
  if [ "$(cat "$cli_dir/source-sha")" != "$(git rev-parse --verify HEAD)" ]; then
    echo "packaging: baseline Linux CLI was built from a different checkout" >&2
    exit 1
  fi
  expected=$(cut -d' ' -f1 "$cli_dir/SHA256SUMS")
  actual=$(sha256sum "$cli_dir/tightbeam" | cut -d' ' -f1)
  if [ "$actual" != "$expected" ] || [ -z "$expected" ]; then
    echo "packaging: baseline Linux CLI digest mismatch" >&2
    exit 1
  fi
  install -m 0755 "$cli_dir/tightbeam" "$OUT/bin/tightbeam"
else
  TIGHTBEAM_BUNDLED_HARKLIGHT_AGENT=1 cargo build --release --manifest-path cli/Cargo.toml
  cp cli/target/release/tightbeam "$OUT/bin/tightbeam"
fi
cp packaging/tightbeam-gateway "$OUT/bin/tightbeam-gateway"
cp packaging/tightbeam-select "$OUT/bin/tightbeam-select"
cp -R _build/prod/rel/tightbeam_gateway "$OUT/release"
# Metadata chooses the same input for both platforms. Validate and copy only
# into this staged release, before manifest generation and archive hashing.
catalog_source=seed
if [ "${TIGHTBEAM_KNOWN_MODELS_INPUT+x}" = x ]; then
  case "$TIGHTBEAM_KNOWN_MODELS_INPUT" in
    /*) ;;
    *) echo "Known-model catalog input must be an absolute file path" >&2; exit 1 ;;
  esac
  if [ ! -f "$TIGHTBEAM_KNOWN_MODELS_INPUT" ]; then
    echo "Known-model catalog input must be a regular file" >&2
    exit 1
  fi
  catalog_source=input
fi
catalog_digest=$("$OUT/release/bin/tightbeam_gateway" eval \
  'IO.puts(Tightbeam.KnownModels.install_release_asset!(System.get_env("TIGHTBEAM_KNOWN_MODELS_INPUT")))')
printf 'Known-model catalog source=%s sha256=%s\n' "$catalog_source" "$catalog_digest"
cp -R packaging/release-install "$OUT/release-install"
sh packaging/stage-optional-relay.sh "$OUT" "$OS" packaging/relay-source
sh packaging/stage-harklight-agent.sh "$OUT" "$OS" "$ARCH"

# This identifies packages assembled from a checkout for setup. It carries
# no upgrade authority. Source archives must still assemble without Git.
if SOURCE=$(git rev-parse --verify HEAD 2>/dev/null); then
  BUILD=$(git rev-list --count "$SOURCE")
  printf '{"commit":"%s","tag":"v%s+%s"}\n' "$SOURCE" "$VERSION" "$BUILD" > "$OUT/setup-build.json"
fi

# Only the validated tagged push and exact canonical main release-candidate
# lanes embed automatic live-base adoption authority.
sh packaging/write-release-provenance.sh "$OUT/release-provenance.json"
sed "s/\"name\": \"tightbeam\"/\"name\": \"tightbeam\",\n  \"version\": \"$VERSION\",\n  \"os\": [\"$OS\"],\n  \"cpu\": [\"$NPM_CPU\"]/" packaging/package.json > "$OUT/package.json"
ARTIFACT="_build/npm/tightbeam-$VERSION-$OS-$ARCH.tgz"
python3 packaging/extract-payload.py --tree "$OUT"
elixir packaging/payload-manifest.exs generate "$OUT"
TEMP_ARTIFACT="$ARTIFACT.tmp.$$"
trap 'rm -f "$TEMP_ARTIFACT"' EXIT HUP INT TERM
(cd _build/npm && tar $TAR_METADATA_FLAGS -czf "$(basename "$TEMP_ARTIFACT")" tightbeam)
sh packaging/finalize-artifact.sh "$TEMP_ARTIFACT" "$ARTIFACT" "$VERSION"
echo "artifact: $ARTIFACT"
