"""Run the shipped Discord watcher against a synthetic Discord on loopback.

The gateway and REST endpoints below speak real websocket and HTTP, so the
watcher's own connection, framing, heartbeat, posting and reply code all run.
Only the `tightbeam` program is replaced, except under --live-cli, where the
caller's PATH supplies the real CLI.
"""

import base64
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import socket
import struct
import sys
import tempfile
import threading
import unittest
import unittest.mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROGRAM = Path(__file__).resolve().parents[1] / "priv/kungfu/sentinels/sentinels/discord"
TOKEN = "fixture-bot-token"
BOT = "100"
BOT_ROLE = "500"
GUILD = "10"
CHANNEL = "200"


def load():
    loader = importlib.machinery.SourceFileLoader("discord_watch", str(PROGRAM))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(module)
    return module


def message(id, content, author=("300", "carla", "Carla"), mentions=(), roles=(), type=0, guild=GUILD):
    data = {
        "id": id,
        "type": type,
        "channel_id": CHANNEL,
        "author": {"id": author[0], "username": author[1], "global_name": author[2]},
        "content": content,
        "mentions": [{"id": user, "username": "someone"} for user in mentions],
        "mention_roles": list(roles),
    }
    if guild is not None:
        data["guild_id"] = guild
    return data


class FakeDiscord:
    """One gateway connection and the REST routes the watcher uses."""

    def __init__(self, dispatches, expected_posts, refuse=(), busy=()):
        self.dispatches = dispatches
        self.expected_posts = expected_posts
        self.refuse = set(refuse)
        self.busy = set(busy)
        self.requests = []
        self.client_frames = []
        self.errors = []
        self.answered = 0
        self.posted = threading.Event()
        if expected_posts == 0:
            self.posted.set()

        self.listener = socket.create_server(("127.0.0.1", 0))
        gateway_port = self.listener.getsockname()[1]
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def reply(self, status, value):
                body = json.dumps(value).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                fake.requests.append(("GET", self.path, dict(self.headers), None))
                if self.path == "/api/v10/gateway":
                    self.reply(200, {"url": f"ws://127.0.0.1:{gateway_port}"})
                else:
                    self.reply(404, {"message": "404: Not Found"})

            def do_POST(self):
                length = int(self.headers["Content-Length"])
                body = json.loads(self.rfile.read(length))
                fake.requests.append(("POST", self.path, dict(self.headers), body))
                channel = self.path.split("/")[4]
                if channel in fake.busy:
                    fake.busy.discard(channel)
                    self.reply(429, {"message": "You are being rate limited.", "retry_after": 0.01})
                    return
                if channel in fake.refuse:
                    self.reply(403, {"message": "Missing Access", "code": 50001})
                else:
                    posts = [r for r in fake.requests if r[0] == "POST"]
                    self.reply(200, {"id": f"900{len(posts)}", "channel_id": channel})
                fake.answered += 1
                if fake.answered >= fake.expected_posts:
                    fake.posted.set()

        self.http = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.api = f"http://127.0.0.1:{self.http.server_address[1]}/api/v10"
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        self.gateway = threading.Thread(target=self.serve_gateway, daemon=True)
        self.gateway.start()

    def close(self):
        self.http.shutdown()
        self.http.server_close()
        self.listener.close()

    # The server side of the websocket: unmasked frames out, masked frames in.
    def send_frame(self, connection, opcode, payload, final=True):
        first = (0x80 if final else 0) | opcode
        length = len(payload)
        if length < 126:
            header = struct.pack(">BB", first, length)
        elif length < 65536:
            header = struct.pack(">BBH", first, 126, length)
        else:
            header = struct.pack(">BBQ", first, 127, length)
        connection.sendall(header + payload)

    def send_json(self, connection, value):
        self.send_frame(connection, 0x1, json.dumps(value).encode())

    def read_exact(self, connection, count):
        data = b""
        while len(data) < count:
            chunk = connection.recv(count - len(data))
            if not chunk:
                raise EOFError("client closed")
            data += chunk
        return data

    def read_frame(self, connection):
        first, second = self.read_exact(connection, 2)
        length = second & 0x7F
        if length == 126:
            length = struct.unpack(">H", self.read_exact(connection, 2))[0]
        elif length == 127:
            length = struct.unpack(">Q", self.read_exact(connection, 8))[0]
        if not second & 0x80:
            raise AssertionError("client frame was not masked")
        mask = self.read_exact(connection, 4)
        payload = bytes(b ^ mask[i % 4] for i, b in enumerate(self.read_exact(connection, length)))
        return first & 0x0F, payload

    def read_json(self, connection):
        opcode, payload = self.read_frame(connection)
        if opcode != 0x1:
            raise AssertionError(f"unexpected client opcode {opcode}")
        value = json.loads(payload)
        self.client_frames.append(value)
        return value

    def serve_gateway(self):
        try:
            connection, _ = self.listener.accept()
        except OSError:
            return
        try:
            with connection:
                connection.settimeout(20)
                request = b""
                while b"\r\n\r\n" not in request:
                    request += connection.recv(4096)
                self.handshake = request.decode()
                connection.sendall(
                    b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                    b"Connection: Upgrade\r\nSec-WebSocket-Accept: fixture\r\n\r\n"
                )
                self.send_json(connection, {"op": 10, "d": {"heartbeat_interval": 45000}, "s": None, "t": None})
                identify = self.read_json(connection)
                assert identify["op"] == 2, identify

                sequence = 0
                for kind, data in self.dispatches:
                    sequence += 1
                    frame = {"op": 0, "t": kind, "s": sequence, "d": data}
                    if kind == "MESSAGE_CREATE" and data["content"] == "fragmented":
                        encoded = json.dumps(frame).encode()
                        self.send_frame(connection, 0x1, encoded[:10], final=False)
                        self.send_frame(connection, 0x9, b"ping")
                        self.send_frame(connection, 0x0, encoded[10:20], final=False)
                        self.send_frame(connection, 0x0, encoded[20:])
                    else:
                        self.send_json(connection, frame)

                # Ask for a heartbeat; the watcher answers with the last sequence.
                self.send_json(connection, {"op": 1, "d": None, "s": None, "t": None})
                while True:
                    opcode, payload = self.read_frame(connection)
                    if opcode == 0xA:
                        self.pong = payload
                        continue
                    beat = json.loads(payload)
                    self.client_frames.append(beat)
                    break
                self.send_json(connection, {"op": 11, "d": None, "s": None, "t": None})

                self.posted.wait(20)
                self.send_frame(connection, 0x8, struct.pack(">H", 1000) + b"fixture done")
        except Exception as error:  # surfaced by the test
            self.errors.append(repr(error))


FAKE_TIGHTBEAM = """#!/usr/bin/env python3
import json, os, sys
if sys.argv[1:3] == ["sentinel", "demand"]:
    with open(os.environ["FIXTURE_DEMAND_ARGS"], "a", encoding="utf-8") as out:
        out.write(json.dumps(sys.argv[1:]) + chr(10))
    sys.stdout.write(open(os.environ["FIXTURE_DEMAND"], encoding="utf-8").read())
    sys.exit(0)
with open(os.environ["FIXTURE_POSTS"], "a", encoding="utf-8") as out:
    out.write(json.dumps(sys.argv[1:], ensure_ascii=False) + chr(10))
sys.exit(int(os.environ.get("FIXTURE_POST_EXIT", "0")))
"""


def run_watcher(fake, env):
    module = load()
    module.API = fake.api
    # One demand read per run keeps the request order exact.
    module.DEMAND_SECONDS = 3600
    stderr = io.StringIO()
    with unittest.mock.patch.dict(os.environ, env), contextlib.redirect_stderr(stderr):
        status = module.main()
    fake.gateway.join(20)
    return status, stderr.getvalue()


def details(argv):
    pairs = [argv[i + 1].split("=", 1) for i in range(6, len(argv), 2)]
    return argv[3], argv[5], dict(pairs)


class DiscordWatcherTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        root = Path(self.dir.name)
        bin = root / "bin"
        bin.mkdir()
        (bin / "tightbeam").write_text(FAKE_TIGHTBEAM)
        (bin / "tightbeam").chmod(0o755)
        self.posts = root / "posts.jsonl"
        self.demand = root / "demand.json"
        self.demand_args = root / "demand-args.jsonl"
        self.demand.write_text(json.dumps({"demand": []}))
        self.env = {
            "PATH": f"{bin}:{os.environ['PATH']}",
            "DISCORD_BOT_TOKEN": TOKEN,
            "FIXTURE_POSTS": str(self.posts),
            "FIXTURE_DEMAND": str(self.demand),
            "FIXTURE_DEMAND_ARGS": str(self.demand_args),
        }

    def tearDown(self):
        self.dir.cleanup()

    def posted(self):
        if not self.posts.exists():
            return []
        return [json.loads(line) for line in self.posts.read_text().splitlines()]

    def guild_create(self):
        # Padding pushes the frame past the 16-bit length form.
        return ("GUILD_CREATE", {
            "id": GUILD,
            "name": "Example",
            "roles": [
                {"id": "501", "name": "member", "tags": {}},
                {"id": BOT_ROLE, "name": "bot", "tags": {"bot_id": BOT}},
            ],
            "padding": "x" * 70000,
        })

    def test_posts_messages_and_mentions_from_the_gateway(self):
        dispatches = [
            ("READY", {"user": {"id": BOT, "username": "watcher"}, "session_id": "s"}),
            self.guild_create(),
            ("MESSAGE_CREATE", message("1", "hello all\na=b")),
            ("MESSAGE_CREATE", message("2", "<@100> how do I install?", mentions=[BOT])),
            ("MESSAGE_CREATE", message("3", "<@&500> anyone?", roles=[BOT_ROLE],
                                       author=("301", "dana", None))),
            ("MESSAGE_CREATE", message("4", "<@&501> not the bot", roles=["501"])),
            ("MESSAGE_CREATE", message("5", "answer <@100>", author=(BOT, "watcher", None),
                                       mentions=[BOT], type=19)),
            ("MESSAGE_CREATE", message("6", "", type=7)),
            ("MESSAGE_CREATE", message("7", "direct", guild=None)),
            ("MESSAGE_CREATE", message("8", "fragmented")),
        ]
        fake = FakeDiscord(dispatches, expected_posts=0)
        try:
            status, stderr = run_watcher(fake, self.env)
        finally:
            fake.close()

        self.assertEqual(fake.errors, [])
        self.assertEqual(status, 1)
        self.assertIn("1000 fixture done", stderr)

        identify = fake.client_frames[0]["d"]
        self.assertEqual(identify["token"], TOKEN)
        self.assertEqual(identify["intents"], 1 | 1 << 9 | 1 << 15)
        self.assertIn("GET /?v=10&encoding=json HTTP/1.1", fake.handshake)
        self.assertEqual(fake.client_frames[-1], {"op": 1, "d": len(dispatches)})
        self.assertEqual(fake.pong, b"ping")

        def expected(id, text, author="300", name="Carla"):
            return {"guild": GUILD, "channel": CHANNEL, "message": id, "author": author,
                    "author_name": name, "text": text}

        self.assertEqual([details(argv) for argv in self.posted()], [
            ("sentinels/discord/message", "1", expected("1", "hello all\na=b")),
            ("sentinels/discord/message", "2", expected("2", "<@100> how do I install?")),
            ("sentinels/discord/mention", "2:mention", expected("2", "<@100> how do I install?")),
            ("sentinels/discord/message", "3", expected("3", "<@&500> anyone?", "301", "dana")),
            ("sentinels/discord/mention", "3:mention", expected("3", "<@&500> anyone?", "301", "dana")),
            ("sentinels/discord/message", "4", expected("4", "<@&501> not the bot")),
            ("sentinels/discord/message", "5", expected("5", "answer <@100>", BOT, "watcher")),
            ("sentinels/discord/message", "8", expected("8", "fragmented")),
        ])
        for argv in self.posted():
            self.assertEqual(argv[:3], ["sentinel", "post", "--event"])
            self.assertNotIn(TOKEN, json.dumps(argv))

    def test_posts_requested_replies_and_records_each_outcome(self):
        self.demand.write_text(json.dumps({"demand": [
            {"kind": "sentinels/discord/reply",
             "filter": {"channel": [CHANNEL], "reply_to": ["2"], "text": ["Run the installer."]}},
            {"kind": "sentinels/discord/reply",
             "filter": {"channel": [CHANNEL], "text": ["Good morning."]}},
            {"kind": "sentinels/discord/reply",
             "filter": {"channel": ["refused"], "text": ["Hidden channel."]}},
            {"kind": "sentinels/discord/reply",
             "filter": {"channel": ["busy"], "text": ["After a wait."]}},
            {"kind": "sentinels/discord/reply",
             "filter": {"channel": [CHANNEL], "text": ["one", "two"]}},
            {"kind": "sentinels/discord/reply", "filter": {"scope": ["legacy"]}},
            {"kind": "sentinels/discord/reply-other", "filter": {"channel": [CHANNEL], "text": ["x"]}},
        ]}))
        dispatches = [("READY", {"user": {"id": BOT, "username": "watcher"}, "session_id": "s"})]
        fake = FakeDiscord(dispatches, expected_posts=4, refuse=["refused"], busy=["busy"])
        try:
            status, stderr = run_watcher(fake, self.env)
        finally:
            fake.close()

        self.assertEqual(fake.errors, [])
        self.assertEqual(status, 1)
        self.assertIn("fixture done", stderr)
        self.assertEqual(json.loads(self.demand_args.read_text().splitlines()[0]),
                         ["sentinel", "demand", "--kind-prefix", "sentinels/discord/reply"])

        posts = [r for r in fake.requests if r[0] == "POST"]
        self.assertEqual([(path, body) for _m, path, _h, body in posts], [
            (f"/api/v10/channels/{CHANNEL}/messages",
             {"content": "Run the installer.",
              "message_reference": {"message_id": "2", "fail_if_not_exists": False}}),
            (f"/api/v10/channels/{CHANNEL}/messages", {"content": "Good morning."}),
            ("/api/v10/channels/refused/messages", {"content": "Hidden channel."}),
            ("/api/v10/channels/busy/messages", {"content": "After a wait."}),
            ("/api/v10/channels/busy/messages", {"content": "After a wait."}),
        ])
        for _method, _path, headers, _body in posts:
            self.assertEqual(headers["Authorization"], "Bot " + TOKEN)
            self.assertTrue(headers["User-Agent"].startswith("DiscordBot ("))

        recorded = [details(argv) for argv in self.posted()]
        refused_key = recorded[2][1]
        self.assertTrue(refused_key.startswith("reply-refused:"))
        self.assertEqual(recorded, [
            ("sentinels/discord/reply", "9001:reply",
             {"channel": CHANNEL, "reply_to": "2", "text": "Run the installer.",
              "message": "9001", "error": ""}),
            ("sentinels/discord/reply", "9002:reply",
             {"channel": CHANNEL, "reply_to": "", "text": "Good morning.",
              "message": "9002", "error": ""}),
            ("sentinels/discord/reply", refused_key,
             {"channel": "refused", "reply_to": "", "text": "Hidden channel.", "message": "",
              "error": "Discord refused the message (HTTP 403): Missing Access"}),
            ("sentinels/discord/reply", "9005:reply",
             {"channel": "busy", "reply_to": "", "text": "After a wait.",
              "message": "9005", "error": ""}),
        ])
        for argv in self.posted():
            self.assertNotIn(TOKEN, json.dumps(argv))

    def test_a_request_still_in_demand_is_posted_once(self):
        request = {"kind": "sentinels/discord/reply",
                   "filter": {"channel": [CHANNEL], "text": ["Good morning."]}}
        watcher = load().Watcher(TOKEN)
        sent = []
        watcher.reply = lambda *args: sent.append(args)
        with unittest.mock.patch.dict(os.environ, self.env):
            self.demand.write_text(json.dumps({"demand": [request]}))
            watcher.replies()
            watcher.replies()
            self.assertEqual(sent, [(CHANNEL, "", "Good morning.")])
            # Once fulfilled it leaves demand; the same request later is new.
            self.demand.write_text(json.dumps({"demand": []}))
            watcher.replies()
            self.demand.write_text(json.dumps({"demand": [request]}))
            watcher.replies()
        self.assertEqual(sent, [(CHANNEL, "", "Good morning.")] * 2)

    def test_failed_event_post_ends_the_watcher(self):
        dispatches = [
            ("READY", {"user": {"id": BOT, "username": "watcher"}, "session_id": "s"}),
            ("MESSAGE_CREATE", message("1", "hello")),
        ]
        fake = FakeDiscord(dispatches, expected_posts=0)
        try:
            status, stderr = run_watcher(fake, {**self.env, "FIXTURE_POST_EXIT": "3"})
        finally:
            fake.close()
        self.assertEqual(status, 1)
        self.assertIn("event post failed", stderr)

    def test_missing_token_is_refused(self):
        env = {k: v for k, v in self.env.items() if k != "DISCORD_BOT_TOKEN"}
        stderr = io.StringIO()
        with unittest.mock.patch.dict(os.environ, env, clear=True), contextlib.redirect_stderr(stderr):
            status = load().main()
        self.assertEqual(status, 1)
        self.assertIn("required setting DISCORD_BOT_TOKEN is missing", stderr.getvalue())


def live_cli():
    """Run one mention and its requested reply through the caller's real CLI."""
    dispatches = [
        ("READY", {"user": {"id": BOT, "username": "watcher"}, "session_id": "s"}),
        ("MESSAGE_CREATE", message("2", "<@100> how do I install?", mentions=[BOT])),
    ]
    fake = FakeDiscord(dispatches, expected_posts=1)
    try:
        status, stderr = run_watcher(fake, {"DISCORD_BOT_TOKEN": TOKEN})
    finally:
        fake.close()
    print(json.dumps({"status": status, "stderr": stderr, "errors": fake.errors,
                      "posts": [r[3] for r in fake.requests if r[0] == "POST"]}))
    return 0 if status == 1 and "fixture done" in stderr and not fake.errors else 1


if __name__ == "__main__":
    if sys.argv[1:] == ["--live-cli"]:
        sys.exit(live_cli())
    unittest.main()
