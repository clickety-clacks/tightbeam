"""Trusted worker services in a private namespace, before the native sandbox."""

import os
import signal
import socket
import subprocess
import threading

from inside import relay, unix_connect


def serve(port, path):
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", port))
    listener.listen()
    threading.Thread(target=relay, args=(listener, lambda: unix_connect(path)), daemon=True).start()


def main():
    # Only 18080/1/2 are granted to native evaluated sandboxes. Port 18083 is
    # the separate trusted host-control route, never part of an agent grant.
    for port, name in ((18080, "inference"), (18081, "gateway"),
                       (18082, "service"), (18083, "control")):
        serve(port, "/run/eval/" + name + ".sock")
    ssh = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    ssh.bind("/run/eval/ssh.sock")
    ssh.listen()
    threading.Thread(target=relay, args=(ssh, lambda: socket.create_connection(("127.0.0.1", 22022))), daemon=True).start()
    subprocess.run(["/usr/sbin/sshd", "-t", "-f", "/control/sshd_config"], check=True)
    child = subprocess.Popen(["/usr/sbin/sshd", "-D", "-e", "-f", "/control/sshd_config"])
    def stop(*_):
        child.terminate()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    # A readback of the worker's own namespace, without recording host secrets.
    with open("/run/eval/worker-ready.json", "w") as stream:
        import json
        json.dump({"pid": os.getpid(), "network_namespace": os.readlink("/proc/self/ns/net"),
                   "native_cli": "/opt/package/bin/tightbeam", "ssh_port": 22022}, stream)
    raise SystemExit(child.wait())


if __name__ == "__main__":
    main()
