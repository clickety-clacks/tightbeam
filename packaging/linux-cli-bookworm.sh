#!/bin/sh
# Build the packaged Linux CLI against Bookworm and test the archived result.
set -eu
cd "$(dirname "$0")/.."

build_image=rust@sha256:e8e9a26557403bec5a37ba8b0c3f57ec0992f984ade7dee820071ab418a86b85
runtime_image=debian@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
trap 'exit 1' HUP INT TERM

case "${1:-}" in
  build)
    source=$(git rev-parse --verify HEAD)
    test "$source" = "$2"
    output=$3
    mkdir "$output"
    git archive --format=tar "$source" cli priv > "$scratch/source.tar"
    docker run --rm --platform linux/amd64 -i -e "CLI_BUILDER_IMAGE=$build_image" "$build_image" sh -euc '
      test "$(getconf GNU_LIBC_VERSION)" = "glibc 2.36"
      mkdir /tmp/source /tmp/output
      tar -xf - -C /tmp/source
      cd /tmp/source
      {
        printf "Linux CLI builder: %s\n" "$CLI_BUILDER_IMAGE"
        getconf GNU_LIBC_VERSION
        rustc --version
        cargo --version
      } > /tmp/output/toolchain.txt
      TIGHTBEAM_BUNDLED_HARKLIGHT_AGENT=1 cargo build --locked --release --manifest-path cli/Cargo.toml >&2
      cp cli/target/release/tightbeam /tmp/output/
      tar -C /tmp/output -cf - tightbeam toolchain.txt
    ' < "$scratch/source.tar" > "$scratch/output.tar"
    tar -xf "$scratch/output.tar" -C "$output" tightbeam toolchain.txt
    test -s "$output/tightbeam"
    test -s "$output/toolchain.txt"
    cat "$output/toolchain.txt"
    printf '%s\n' "$source" > "$output/source-sha"
    (cd "$output" && sha256sum tightbeam source-sha toolchain.txt > SHA256SUMS)
    ;;
  verify-archive)
    archive=$2
    original=$3
    python3 packaging/extract-payload.py "$archive" "$scratch"
    package=$scratch/tightbeam
    cli=$package/bin/tightbeam
    cmp "$original" "$cli"
    sha256sum "$archive" "$cli"
    LC_ALL=C readelf --version-info "$cli" > "$scratch/versions"
    awk '
      /Name: GLIBC_/ {
        print
        for (i = 1; i < NF; ++i) {
          if ($i != "Name:") continue
          version = $(i + 1)
          sub(/^GLIBC_/, "", version)
          if (version !~ /^[0-9]+\.[0-9]+(\.[0-9]+)?$/) bad = 1
          split(version, part, ".")
          if (part[1] > 2 || (part[1] == 2 && part[2] > 36)) bad = 1
          ++seen
        }
      }
      END { if (!seen || bad) exit 1 }
    ' "$scratch/versions"
    docker run --rm --platform linux/amd64 --network none --user 65534:65534 \
      -e HOME=/tmp --mount "type=bind,source=$package,target=/package,readonly" \
      "$runtime_image" sh -euc '
        test "$(getconf GNU_LIBC_VERSION)" = "glibc 2.36"
        /package/bin/tightbeam --version

        # These are independent compatibility observations, not CLI requirements.
        report() {
          label=$1; shift
          status=0
          "$@" || status=$?
          printf "%s Bookworm exit=%s\n" "$label" "$status"
        }
        report bundled-harklight-agent /package/libexec/harklight-agent --version
        for runtime in /package/release/erts-*/bin; do
          report packaged-erts "$runtime/beam.smp" -V
          report packaged-epmd "$runtime/epmd" -help
        done
      '
    ;;
  *)
    echo "usage: $0 build <source-sha> <output-dir> | verify-archive <archive> <built-cli>" >&2
    exit 2
    ;;
esac
