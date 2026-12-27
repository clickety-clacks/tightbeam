#!/bin/sh
# Build the complete Linux archive on Bookworm, or prove the extracted archive
# in a separate Bookworm runtime with a fresh home and no external network.
set -eu
cd "$(dirname "$0")/.."

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
trap 'exit 1' HUP INT TERM

runtime_image=node@sha256:2eff7bfe375e165896a9398f15ec98647a1882909c9fb31fca16dd3e1dfe3624

case "${1:-}" in
  build)
    source=$(git rev-parse --verify HEAD)
    test "$source" = "$2"
    output=$3
    mkdir -p "$output"
    # Start with the exact committed tree and Git ancestry. Reused worktrees may
    # contain native dependencies from a different distro.
    git clone --quiet --no-local --no-checkout . "$scratch/source"
    # Candidate validation consults the actual upstream refs from inside Docker.
    git -C "$scratch/source" remote set-url origin "$(git remote get-url origin)"
    git -C "$scratch/source" checkout --quiet --detach "$source"
    mkdir "$scratch/context"
    image=$(docker build --platform linux/amd64 --quiet \
      -f "$PWD/packaging/linux-package-bookworm.Dockerfile" "$scratch/context")
    docker run --rm --platform linux/amd64 --user "$(id -u):$(id -g)" \
      -e HOME=/tmp/build-home -e LC_ALL=C.UTF-8 -e TIGHTBEAM_BOOKWORM_BUILD=1 \
      -e GITHUB_SHA -e GITHUB_REPOSITORY -e GITHUB_EVENT_NAME -e GITHUB_REF_TYPE \
      -e GITHUB_REF -e GITHUB_REF_NAME -e GITHUB_WORKFLOW_REF -e GITHUB_WORKFLOW_SHA \
      -e CANDIDATE_BRANCH -e CANDIDATE_REF -e CANDIDATE_SHA \
      -e CANDIDATE_PROTECTED_BASE_SHA -e MANUAL_BRANCH_CANDIDATE \
      --mount "type=bind,source=$scratch/source,target=/source" \
      --workdir /source "$image" sh -euc '
        mkdir "$HOME"
        test "$(getconf GNU_LIBC_VERSION)" = "glibc 2.36"
        otp=$(cat /usr/local/lib/erlang/releases/28/OTP_VERSION)
        test "$otp" = 28.5.0.10
        test "$(elixir --short-version)" = 1.19.5
        mix local.hex --force
        mix local.rebar --force
        MIX_ENV=prod mix deps.get --check-locked
        sh packaging/assemble.sh
        {
          printf "Linux CLI and Gateway builder (Rust/Bookworm): %s\n" "$TIGHTBEAM_RUST_IMAGE"
          printf "Bookworm OTP source image: %s\n" "$TIGHTBEAM_OTP_IMAGE"
          printf "OTP patch: %s\nElixir OTP 28 archive SHA-256: %s\n" "$otp" "$TIGHTBEAM_ELIXIR_SHA"
          getconf GNU_LIBC_VERSION
          elixir --version
          rustc --version
          cargo --version
        } > _build/npm/toolchain.txt
      '
    cp "$scratch/source"/_build/npm/tightbeam-*.tgz "$scratch/source/_build/npm/toolchain.txt" "$output/"
    mkdir -p "$output/e2e"
    cp "$scratch/source"/_build/npm/e2e/* "$output/e2e/"
    cat "$output/toolchain.txt"
    printf '%s\n' "$source" > "$output/source-sha"
    (cd "$output" && sha256sum tightbeam-*.tgz source-sha toolchain.txt > SHA256SUMS)
    ;;
  verify-archive)
    archive=$(realpath "$2")
    python3 packaging/extract-payload.py "$archive" "$scratch"
    package=$scratch/tightbeam
    set -- "$package/bin/tightbeam" "$package"/release/erts-*/bin/beam.smp \
      "$package"/release/erts-*/bin/epmd "$package"/release/lib/crypto-*/priv/lib/crypto.so \
      "$package"/release/lib/exqlite-*/priv/sqlite3_nif.so \
      "$package"/release/lib/tightbeam-*/priv/topline_unicode.so "$package/libexec/harklight-agent"
    sha256sum "$archive" "$@"
    for member do
      printf '%s\n' "${member#"$package"/}"
      LC_ALL=C readelf --wide --dyn-syms "$member" > "$scratch/symbols"
      awk '$7 == "UND" && $8 ~ /@GLIBC_/ {
        version = $8
        sub(/^.*@/, "", version)
        print ($5 == "WEAK" ? "weak" : "strong"), version
      }' "$scratch/symbols" | LC_ALL=C sort -u
      LC_ALL=C readelf --version-info "$member" > "$scratch/versions"
      case "$member" in
        */harklight-agent) baseline=0 ;;
        *) baseline=1 ;;
      esac
      awk -v baseline="$baseline" '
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
        END { if (!seen || (baseline && bad)) exit 1 }
      ' "$scratch/versions"
    done
    docker run --rm --init --platform linux/amd64 --network none --user 65534:65534 \
      -e HOME=/tmp --mount "type=bind,source=$archive,target=/package.tgz,readonly" \
      --mount "type=bind,source=$PWD/packaging,target=/proof,readonly" \
      "$runtime_image" sh -euc '
        test "$(getconf GNU_LIBC_VERSION)" = "glibc 2.36"
        python3 /proof/gateway-smoke.py /package.tgz
        scratch=$(mktemp -d)
        python3 /proof/extract-payload.py /package.tgz "$scratch"
        "$scratch/tightbeam/bin/tightbeam" --version
        status=0
        "$scratch/tightbeam/libexec/harklight-agent" --version || status=$?
        printf "bundled-harklight-agent Bookworm exit=%s\n" "$status"
      '
    ;;
  *)
    echo "usage: $0 build <source-sha> <output-dir> | verify-archive <archive>" >&2
    exit 2
    ;;
esac
