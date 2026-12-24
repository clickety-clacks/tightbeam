#!/usr/bin/env bash
# Run a command (normally `tightbeam-gateway start`) in a loopback-only network
# sandbox, for the e2e harness's scripted legs. Linux only.
#
#   loopback-ns.sh --dir DIR --expose PORT
#                  [--fake-port PORT --fake-script RULES.json --fake-log REQUESTS.jsonl]
#                  -- COMMAND [ARGS...]
#
# What the sandbox gives the command:
#   - a new network namespace whose only interface is loopback, so no process
#     inside can reach any outside host;
#   - /etc/resolv.conf pointing at a DNS stub on 127.0.0.1, and the host's
#     resolver sockets (systemd-resolved, nscd) hidden, so name lookups for
#     outside hosts reach the stub and are recorded;
#   - HTTP(S)_PROXY pointing at a sink that records proxied targets;
#   - the fake model server (fake_model.py) on 127.0.0.1:<fake-port>, when asked;
#   - its own user id, not root;
#   - when LOOPBACK_NS_SMALL_DISK is SIZE:PATH, a fresh tmpfs of SIZE (as
#     `mount -o size=` takes it, e.g. 1g) on the existing directory PATH, seen
#     only inside the sandbox and empty again at each start: a small disk for a
#     test that needs one whatever the host's own disks are.
# Each name lookup and proxied request is a line in DIR/egress.jsonl. A
# direct connection to an IP address fails too, but leaves no record.
#
# The command's 127.0.0.1:<expose> port is relayed through a Unix socket (in
# a short directory under /tmp: socket paths are limited to about 100 bytes,
# and DIR may be deeper than that) to the same port on the host's loopback,
# so callers outside reach the gateway as usual. No other network path
# crosses; the filesystem, including the host's file-based Unix sockets, is
# the host's. The relays' errors go to DIR/relay-*.out.
#
# Needs: util-linux unshare with --map-user (2.38+), iproute2 `ip`, python3,
# and unprivileged user namespaces enabled. SIGTERM stops the command (the
# gateway shuts down gracefully) and then the helpers. Exit status is the
# command's.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fake_model="$here/../fake_model/fake_model.py"
proxy_port=3128

dir="" expose="" fake_port="" fake_script="" fake_log="" stage="${LOOPBACK_NS_STAGE:-outer}"
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) dir="$2"; shift 2 ;;
    --expose) expose="$2"; shift 2 ;;
    --fake-port) fake_port="$2"; shift 2 ;;
    --fake-script) fake_script="$2"; shift 2 ;;
    --fake-log) fake_log="$2"; shift 2 ;;
    --) shift; break ;;
    *) echo "loopback-ns: unknown argument $1" >&2; exit 64 ;;
  esac
done
if [ "$(uname -s)" != Linux ]; then
  echo "loopback-ns: needs a Linux network namespace; not available on $(uname -s)" >&2
  exit 69
fi
if [ -z "$dir" ] || [ -z "$expose" ] || [ $# -eq 0 ]; then
  echo "usage: loopback-ns.sh --dir DIR --expose PORT [--fake-port P --fake-script F --fake-log L] -- COMMAND..." >&2
  exit 64
fi
if [ -n "$fake_port" ] && { [ -z "$fake_script" ] || [ -z "$fake_log" ]; }; then
  echo "loopback-ns: --fake-port needs --fake-script and --fake-log" >&2
  exit 64
fi
args=(--dir "$dir" --expose "$expose")
[ -n "$fake_port" ] && args+=(--fake-port "$fake_port" --fake-script "$fake_script" --fake-log "$fake_log")

helpers=()
child=""
stop() {
  if [ -n "$child" ]; then
    kill -TERM "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
  fi
  for pid in "${helpers[@]}"; do kill "$pid" 2>/dev/null || true; done
}

case "$stage" in
  outer)
    # Host side: the outside half of the port relay, then the namespaces.
    mkdir -p "$dir"
    touch "$dir/egress.jsonl"  # appended across restarts of the same sandbox
    sockdir=$(mktemp -d /tmp/lns.XXXXXX)
    python3 -I "$here/relay.py" tcp-to-unix "$expose" "$sockdir/expose.sock" 2> "$dir/relay-outside.out" & helpers+=($!)
    trap 'stop; rm -rf "$sockdir"; exit 143' TERM INT
    LOOPBACK_NS_STAGE=netns LOOPBACK_NS_UID="$(id -u)" LOOPBACK_NS_GID="$(id -g)" LOOPBACK_NS_SOCK="$sockdir/expose.sock" \
      unshare --user --map-root-user --net --mount --propagation private \
      "$0" "${args[@]}" -- "$@" & child=$!
    set +e; wait "$child"; status=$?; set -e
    child=""
    stop
    rm -rf "$sockdir"
    exit "$status"
    ;;
  netns)
    # Inside the new namespaces, as the namespace's root: loopback, resolver,
    # recorders, the inside half of the relay, the fake model server.
    ip link set lo up
    printf 'nameserver 127.0.0.1\noptions attempts:1 timeout:1\n' > "$dir/resolv.conf"
    # /etc/resolv.conf is often a symlink into /run/systemd/resolve, which is
    # about to be hidden, so find its real path first and put the stub's
    # resolv.conf there afterwards.
    resolv=$(readlink -f /etc/resolv.conf || true)
    for hidden in /run/systemd/resolve /run/nscd; do
      if [ -d "$hidden" ]; then mount -t tmpfs tmpfs "$hidden"; fi
    done
    case "$resolv" in
      /run/systemd/resolve/*|/run/nscd/*) cp "$dir/resolv.conf" "$resolv" ;;
      ?*) if [ -e "$resolv" ]; then mount --bind "$dir/resolv.conf" "$resolv"; fi ;;
    esac
    if [ -n "${LOOPBACK_NS_SMALL_DISK:-}" ]; then
      mount -t tmpfs -o "size=${LOOPBACK_NS_SMALL_DISK%%:*},mode=0700" tmpfs "${LOOPBACK_NS_SMALL_DISK#*:}"
    fi
    python3 -I "$here/egress.py" --log "$dir/egress.jsonl" --proxy-port "$proxy_port" > "$dir/egress.out" 2>&1 & helpers+=($!)
    python3 -I "$here/relay.py" unix-to-tcp "$LOOPBACK_NS_SOCK" "$expose" 2> "$dir/relay-inside.out" & helpers+=($!)
    if [ -n "$fake_port" ]; then
      python3 -I "$fake_model" --port "$fake_port" --script "$fake_script" --log "$fake_log" \
        > "$dir/fake_model.out" 2>&1 & helpers+=($!)
    fi
    for _ in $(seq 1 50); do
      grep -q "egress: ready" "$dir/egress.out" 2>/dev/null && break
      sleep 0.1
    done
    trap 'stop; exit 143' TERM INT
    proxy="http://127.0.0.1:$proxy_port"
    unshare --user --map-user="$LOOPBACK_NS_UID" --map-group="$LOOPBACK_NS_GID" -- \
      env -u LOOPBACK_NS_STAGE -u LOOPBACK_NS_UID -u LOOPBACK_NS_GID -u LOOPBACK_NS_SOCK -u LOOPBACK_NS_SMALL_DISK \
      HTTPS_PROXY="$proxy" HTTP_PROXY="$proxy" https_proxy="$proxy" http_proxy="$proxy" \
      NO_PROXY=127.0.0.1,localhost no_proxy=127.0.0.1,localhost \
      "$@" & child=$!
    set +e; wait "$child"; status=$?; set -e
    child=""
    stop
    exit "$status"
    ;;
  *) echo "loopback-ns: bad stage $stage" >&2; exit 70 ;;
esac
