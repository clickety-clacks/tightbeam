#!/usr/bin/env python3
"""A relay between the packaged CLI and a real test gateway that withholds one
Firehose change class.

    firehose_class_filter.py <upstream port> <withheld class> <stats file> [<class> gap|reload]

It listens on a free loopback port and prints that port on its first line.
REST requests pass through unchanged, one per connection. On a WebSocket
upgrade, frames from the client pass through unchanged; text frames from the
gateway are JSON, and a "change" frame of the withheld class is dropped, with
later "change" and "heartbeat" sequence numbers lowered to close the gap, so the
client sees a continuous stream without that class. The stats file always holds
{"websockets": <upgrades relayed>, "withheld": <frames dropped>,
"disrupted": <frames disrupted>}.

With the optional pair, the first "change" frame of that class on each
connection is disrupted: "gap" raises its sequence number by one, as if a frame
had been lost, and "reload" replaces it with the gateway's reload_required
frame. Either way the client must drop the connection and read afresh.

The test uses it to show that a line the watch prints can only have come from
the classes that remain. It changes nothing the gateway does.
"""

import json
import os
import socket
import struct
import sys
import threading

UPSTREAM = int(sys.argv[1])
WITHHELD = sys.argv[2]
STATS = sys.argv[3]
DISRUPTED, DISRUPTION = (sys.argv[4], sys.argv[5]) if len(sys.argv) > 5 else (None, None)
assert DISRUPTION in (None, "gap", "reload"), DISRUPTION

lock = threading.Lock()
stats = {"websockets": 0, "withheld": 0, "disrupted": 0}


def save():
    tmp = STATS + ".tmp"
    with open(tmp, "w") as f:
        json.dump(stats, f)
    os.replace(tmp, STATS)


def bump(key):
    with lock:
        stats[key] += 1
        save()


def read_head(sock):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = sock.recv(65536)
        if not chunk:
            return None, b""
        data += chunk
    head, rest = data.split(b"\r\n\r\n", 1)
    return head.decode("latin-1").split("\r\n"), rest


def write_head(lines):
    return ("\r\n".join(lines) + "\r\n\r\n").encode("latin-1")


def without(lines, name):
    return [l for l in lines if not l.lower().startswith(name.lower() + ":")]


def pipe(src, dst):
    try:
        while True:
            chunk = src.recv(65536)
            if not chunk:
                break
            dst.sendall(chunk)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def read_exact(sock, n, buf):
    while len(buf[0]) < n:
        chunk = sock.recv(65536)
        if not chunk:
            raise EOFError
        buf[0] += chunk
    out, buf[0] = buf[0][:n], buf[0][n:]
    return out


def frame(opcode, payload):
    n = len(payload)
    if n < 126:
        header = struct.pack("!BB", 0x80 | opcode, n)
    elif n < 65536:
        header = struct.pack("!BBH", 0x80 | opcode, 126, n)
    else:
        header = struct.pack("!BBQ", 0x80 | opcode, 127, n)
    return header + payload


def filter_frames(upstream, client, pending):
    buf = [pending]
    offset = 0
    disrupted = False
    try:
        while True:
            b0, b1 = read_exact(upstream, 2, buf)
            fin, opcode, masked, n = b0 & 0x80, b0 & 0x0F, b1 & 0x80, b1 & 0x7F
            ext = b""
            if n == 126:
                ext = read_exact(upstream, 2, buf)
                n = struct.unpack("!H", ext)[0]
            elif n == 127:
                ext = read_exact(upstream, 8, buf)
                n = struct.unpack("!Q", ext)[0]
            mask = read_exact(upstream, 4, buf) if masked else b""
            payload = read_exact(upstream, n, buf)
            if opcode != 1 or not fin or masked:
                client.sendall(bytes([b0, b1]) + ext + mask + payload)
                continue
            message = json.loads(payload)
            kind = message.get("type") if isinstance(message, dict) else None
            if kind == "change" and message.get("class") == WITHHELD:
                offset += 1
                bump("withheld")
                continue
            if kind in ("change", "heartbeat") and isinstance(message.get("seq"), int):
                message["seq"] -= offset
            if kind == "change" and message.get("class") == DISRUPTED and not disrupted:
                disrupted = True
                bump("disrupted")
                if DISRUPTION == "gap":
                    message["seq"] += 1
                else:
                    message = {"type": "reload_required"}
            client.sendall(frame(1, json.dumps(message).encode()))
    except (EOFError, OSError, ValueError):
        pass
    finally:
        for s in (upstream, client):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def serve(client):
    lines, rest = read_head(client)
    if lines is None:
        client.close()
        return
    upstream = socket.create_connection(("127.0.0.1", UPSTREAM))
    upgrade = any(l.lower().startswith("upgrade:") and "websocket" in l.lower() for l in lines)
    if upgrade:
        # No compression, so the relay reads the gateway's frames as sent.
        upstream.sendall(write_head(without(lines, "Sec-WebSocket-Extensions")) + rest)
        response, pending = read_head(upstream)
        if response is None:
            client.close()
            return
        client.sendall(write_head(response))
        if response[0].split(" ")[1:2] == ["101"]:
            bump("websockets")
            threading.Thread(target=pipe, args=(client, upstream), daemon=True).start()
            filter_frames(upstream, client, pending)
        else:
            client.sendall(pending)
            pipe(upstream, client)
        return
    upstream.sendall(write_head(without(lines, "Connection") + ["Connection: close"]) + rest)
    threading.Thread(target=pipe, args=(client, upstream), daemon=True).start()
    pipe(upstream, client)


def main():
    with lock:
        save()
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", 0))
    listener.listen(16)
    print(listener.getsockname()[1], flush=True)
    while True:
        client, _ = listener.accept()
        threading.Thread(target=serve, args=(client,), daemon=True).start()


if __name__ == "__main__":
    main()
