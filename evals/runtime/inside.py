"""Guest-side lifecycle. No case plan or answer data is available here."""

import os
import json
from pathlib import Path
import signal
import socket
import subprocess
import threading


def pump(source, target):
    try:
        while data := source.recv(65536):
            target.sendall(data)
    except OSError:
        pass
    finally:
        for channel in (source, target):
            try:
                channel.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            channel.close()


def relay(listener, connect):
    while True:
        client, _ = listener.accept()
        try:
            upstream = connect()
        except OSError:
            client.close()
            continue
        threading.Thread(target=pump, args=(client, upstream), daemon=True).start()
        threading.Thread(target=pump, args=(upstream, client), daemon=True).start()


def unix_connect(path):
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.connect(path)
    return connection


def main():
    Path("/run/eval/gateway-namespace.json").write_text(json.dumps({
        "network_namespace": os.readlink("/proc/self/ns/net")}))
    # These fixed endpoints carry inference, service calls and gateway traffic.
    # None accepts an arbitrary upstream address.
    inference = socket.socket()
    inference.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    inference.bind(("127.0.0.1", 18080))
    inference.listen()
    service = socket.socket()
    service.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    service.bind(("127.0.0.1", 18082))
    service.listen()
    threading.Thread(target=relay, args=(service, lambda: unix_connect("/run/eval/service.sock")), daemon=True).start()
    gateway = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    gateway.bind("/run/eval/gateway.sock")
    gateway.listen()
    threading.Thread(target=relay, args=(inference, lambda: unix_connect("/run/eval/inference.sock")), daemon=True).start()
    threading.Thread(target=relay, args=(gateway, lambda: socket.create_connection(("127.0.0.1", 18081))), daemon=True).start()
    for worker in json.loads(Path("/work/remote-hosts.json").read_text()):
        listener = socket.socket()
        listener.bind(("127.0.0.1", worker["port"]))
        listener.listen()
        path = "/run/eval/" + worker["name"] + "/ssh.sock"
        threading.Thread(target=relay, args=(listener, lambda path=path: unix_connect(path)), daemon=True).start()
    child = subprocess.Popen(["/opt/package/bin/tightbeam-gateway", "start"], cwd="/work")
    def stop(*_):
        child.terminate()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    raise SystemExit(child.wait())


if __name__ == "__main__":
    main()
