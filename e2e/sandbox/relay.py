#!/usr/bin/env python3
"""Byte relay between a TCP loopback port and a Unix socket.

A Unix socket is a file, so it is reachable from both sides of a network
namespace. The sandbox uses two relays to expose the gateway's port:
  inside:  relay.py unix-to-tcp SOCKET PORT   (socket -> 127.0.0.1:PORT in the sandbox)
  outside: relay.py tcp-to-unix PORT SOCKET   (host 127.0.0.1:PORT -> socket)
"""
import os
import socket
import sys
import threading


def pump(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def serve(listener, connect):
    while True:
        client, _ = listener.accept()
        try:
            upstream = connect()
        except OSError:
            client.close()
            continue
        threading.Thread(target=pump, args=(client, upstream), daemon=True).start()
        threading.Thread(target=pump, args=(upstream, client), daemon=True).start()


def main(argv):
    mode = argv[0]
    if mode == "unix-to-tcp":
        path, port = argv[1], int(argv[2])
        if os.path.exists(path):
            os.unlink(path)
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(path)
        listener.listen(64)
        serve(listener, lambda: socket.create_connection(("127.0.0.1", port)))
    elif mode == "tcp-to-unix":
        port, path = int(argv[1]), argv[2]
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", port))
        listener.listen(64)

        def connect():
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(path)
            return s

        serve(listener, connect)
    else:
        raise SystemExit("usage: relay.py unix-to-tcp SOCKET PORT | tcp-to-unix PORT SOCKET")


if __name__ == "__main__":
    main(sys.argv[1:])
