#!/usr/bin/env python3
"""Record every outside connection attempt made inside a loopback-only sandbox.

Runs inside the sandbox's network namespace. Nothing it receives is forwarded:
  - a DNS stub on 127.0.0.1:53 (UDP and TCP) logs each queried name and answers
    REFUSED, so a resolver lookup for a provider host is recorded;
  - an HTTP proxy sink on 127.0.0.1:<proxy-port> logs each proxied target
    (CONNECT host:port or absolute URL) and answers 403, for clients that honour
    HTTP(S)_PROXY.

Usage: egress.py --log EGRESS.jsonl --proxy-port PORT
Each attempt is one JSON line: {"t", "via": "dns"|"proxy", "host", "process"}.
"process" names the program that owned the connecting socket (from /proc),
or is null when it could not be found.
"""
import argparse
import glob
import json
import os
import socket
import socketserver
import struct
import sys
import threading
import time

LOG = None
LOCK = threading.Lock()


def socket_inode(table, port):
    """Inode of the 127.0.0.1:port socket in /proc/net/<table> (this namespace)."""
    try:
        with open("/proc/net/" + table) as f:
            next(f)
            for line in f:
                fields = line.split()
                local = fields[1]
                if local.endswith(":%04X" % port) and local.startswith("0100007F"):
                    return fields[9]
    except OSError:
        pass
    return None


def process_of(table, port):
    inode = socket_inode(table, port)
    if not inode:
        return None
    target = "socket:[%s]" % inode
    for fd in glob.glob("/proc/[0-9]*/fd/*"):
        try:
            if os.readlink(fd) == target:
                pid = fd.split("/")[2]
                with open("/proc/%s/cmdline" % pid, "rb") as f:
                    argv = [a.decode("utf-8", "replace") for a in f.read().split(b"\0") if a]
                # Name the program, not its arguments (they may carry secrets).
                names = [os.path.basename(a) for a in argv[:2]]
                return " ".join(names) if names else None
        except OSError:
            continue
    return None


def record(via, host, process=None):
    with LOCK:
        LOG.write(json.dumps({"t": time.time(), "via": via, "host": host, "process": process}) + "\n")
        LOG.flush()


def qname(packet):
    labels, i = [], 12
    while i < len(packet) and packet[i] != 0:
        n = packet[i]
        labels.append(packet[i + 1:i + 1 + n].decode("ascii", "replace"))
        i += 1 + n
    return ".".join(labels), i + 5


def refused(packet):
    if len(packet) < 12:
        return None
    _, end = qname(packet)
    flags = struct.unpack("!H", packet[2:4])[0]
    reply_flags = 0x8000 | (flags & 0x0100) | 0x0080 | 5  # QR, RD copied, RA, REFUSED
    return packet[:2] + struct.pack("!HHHHH", reply_flags, 1, 0, 0, 0) + packet[12:end]


class Udp(socketserver.BaseRequestHandler):
    def handle(self):
        packet, sock = self.request
        name, _ = qname(packet)
        record("dns", name, process_of("udp", self.client_address[1]))
        reply = refused(packet)
        if reply:
            sock.sendto(reply, self.client_address)


class Tcp(socketserver.StreamRequestHandler):
    def handle(self):
        head = self.rfile.read(2)
        if len(head) < 2:
            return
        packet = self.rfile.read(struct.unpack("!H", head)[0])
        name, _ = qname(packet)
        record("dns", name, process_of("tcp", self.client_address[1]))
        reply = refused(packet)
        if reply:
            self.wfile.write(struct.pack("!H", len(reply)) + reply)


class Proxy(socketserver.StreamRequestHandler):
    def handle(self):
        line = self.rfile.readline(8192).decode("latin1").split()
        if len(line) >= 2:
            target = line[1]
            if "://" in target:
                target = target.split("://", 1)[1].split("/", 1)[0]
            record("proxy", target, process_of("tcp", self.client_address[1]))
        self.wfile.write(b"HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\nconnection: close\r\n\r\n")


class UdpServer(socketserver.ThreadingUDPServer):
    allow_reuse_address = True


class TcpServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def main(argv):
    global LOG
    parser = argparse.ArgumentParser()
    parser.add_argument("--log", required=True)
    parser.add_argument("--proxy-port", type=int, required=True)
    args = parser.parse_args(argv)
    LOG = open(args.log, "a")
    servers = [
        UdpServer(("127.0.0.1", 53), Udp),
        TcpServer(("127.0.0.1", 53), Tcp),
        TcpServer(("127.0.0.1", args.proxy_port), Proxy),
    ]
    for server in servers:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    print("egress: ready", flush=True)
    threading.Event().wait()


if __name__ == "__main__":
    main(sys.argv[1:])
