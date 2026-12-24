"""Verify group behavior through the already running archived gateway."""

import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import uuid


def run(root, tb, relay, relay_env, log, watcher, wait_for, read_rows, recipient):
    state = root / "relay-state"
    relay_db = state / "relay.db"
    gateway_db = root / "base/state.db"
    agent = Path(os.environ["E2E_REAL_AGENT"])
    groups_enabled = os.environ["E2E_GROUPS_DISABLED"] == "0"

    def agent_call(arguments, journal):
        return subprocess.run(
            [agent, "--identity-dir", os.environ["E2E_IDENTITY"], "--state-dir", journal, *arguments],
            text=True, capture_output=True, timeout=20,
        )

    def tick(environment=relay_env, expected=0):
        result = subprocess.run(
            [sys.executable, relay, "--config", root / "relay.json", "--state-dir", state],
            cwd=root / "relay", env=environment, stdout=log, stderr=log, timeout=40,
        )
        assert result.returncode == expected

    def send(address, title, **extra):
        return tb("sender", "people-send", {
            "addresses": [address], "title": title, "body": "synthetic",
            "work_item_id": "wi-relay-fixture", **extra,
        })["record"]["id"]

    def operations(conversation):
        return tb("sender", "people-status", {"conversation_id": conversation})["operations"]

    def report(conversation):
        # people-status omits "report" until the relay reports the operation.
        return operations(conversation)[-1].get("report")

    def projection(shared, identity="E2E_RECEIVER"):
        return [item for item in recipient("/v2/inbox", identity=identity)["items"]
                if (item.get("shared") or {}).get("shared_id") == shared]

    def checkpoint():
        rows = read_rows(relay_db, "SELECT checkpoint FROM feed")
        return json.loads(rows[0][0]) if rows and rows[0][0] else {}

    if not groups_enabled:
        op = str(uuid.uuid4())
        group = str(uuid.uuid4())
        journal = root / "disabled-prepare"
        prepared = agent_call([
            "send", "--group-id", group, "--session", str(uuid.uuid4()),
            "--sender-id", "app:relay-e2e", "--type", "fyi", "--title", "Disabled prepare",
            "--op-id", op, "--prepare",
        ], journal)
        result = json.loads(prepared.stdout)
        assert prepared.returncode == 5
        assert (result["kind"], result["status"], result["error"], result["op_id"]) == (
            "refused", 400, "unsupported", op,
        )

        def absent(operation, directory):
            journal_id = json.loads(agent_call(["journal-id"], directory).stdout)["journal_id"]
            retry = agent_call(["retry", "--op-id", operation, "--journal-id", journal_id], directory)
            result = json.loads(retry.stdout)
            assert retry.returncode == 1 and result["kind"] == "operation_absent"
            assert result["op_id"] == operation

        absent(op, journal)
        before = recipient("/v2/inbox", groups=False)["items"]
        refused = send(f"group-id:{group}", "Disabled group")
        tick()
        result = report(refused)
        assert result["refusal"]["code"] == "unsupported" and result["outcomes"] == []
        assert recipient("/v2/inbox", groups=False)["items"] == before
        [(relay_op,)] = read_rows(relay_db, "SELECT operation_id FROM writes")
        absent(relay_op, state / "agent")
        named = send("user:fixture-person", "Named while groups disabled")
        tick()
        assert report(named)["outcomes"] == [{"address": "user:fixture-person", "status": "reached"}]
        print("PASS disabled typed refusal, no Agent journal or inbox effects, and named delivery")

        with watcher(relay, root, relay_env, log) as process:
            wait_for(lambda: checkpoint().get("groups") is False, 12, "shared checkpoint")
            process.send_signal(signal.SIGSTOP)
            try:
                Path(os.environ["E2E_RESTART_REQUEST"]).touch()
                restart = Path(os.environ["E2E_RESTART_READY"])
                wait_for(restart.exists, 20, "stock Server enabling group capability")
                group = recipient("/v2/groups", {"name": "Reconnect fixture"})["group"]["id"]
                conversation = send(f"group-id:{group}", "One send after reconnect")
                before_writes = read_rows(relay_db, "SELECT count(*) FROM writes")[0][0]
            finally:
                process.send_signal(signal.SIGCONT)
            result = wait_for(lambda: report(conversation), 25, "group send after reconnect")
            assert result["outcomes"] == [{"address": f"group-id:{group}", "status": "reached"}]
            assert len(projection(result["remote_conversation_id"])) == 1
            assert read_rows(relay_db, "SELECT count(*) FROM writes") == [(before_writes + 1,)]
            wait_for(lambda: checkpoint().get("groups") is True, 20, "group checkpoint")
        print("PASS Server reconnect switches cursor scope and produces one group send")
        return

    writes = read_rows(relay_db, "SELECT count(*) FROM writes")
    inbox = recipient("/v2/inbox")["items"]
    tick()
    assert read_rows(relay_db, "SELECT count(*) FROM writes") == writes
    assert recipient("/v2/inbox")["items"] == inbox
    print("PASS a relay pass with nothing queued succeeds and sends nothing")

    removed = send("user:outside-person", "Removed from the organization")
    tick()
    result = report(removed)
    assert result["refusal"]["code"] == "recipient_refused" and result["outcomes"] == [], result
    assert "recipient_refused" in result["refusal"]["message"]
    added = send("user:group-member", "Added to the organization")
    tick()
    assert report(added)["outcomes"] == [{"address": "user:group-member", "status": "reached"}]
    print("PASS a person added to the organization is reached and a removed one is refused")

    creator = "E2E_MEMBER_IDENTITY"
    group = recipient("/v2/groups", {"name": "Fixture release team"}, identity=creator)["group"]
    group_id = group["id"]
    group_route = f"/v2/groups/{group_id}"
    known = f"group-id:{group_id}"
    invitation = recipient(group_route + "/invitations", {"person_id": os.environ["E2E_PERSON"]},
                           identity=creator)["invitation"]
    operation = str(uuid.uuid4())
    prepared = agent_call([
        "send", "--group-id", group_id, "--session", str(uuid.uuid4()),
        "--sender-id", "app:relay-e2e", "--type", "fyi", "--title", "Prepare only",
        "--op-id", operation, "--prepare",
    ], root / "enabled-prepare")
    result = json.loads(prepared.stdout)
    assert prepared.returncode == 0 and result["kind"] == "prepared"
    selector = result["prepared"]["recipients"]
    assert selector["kind"] == "group" and selector["group_id"] == group_id
    print("PASS stock Agent fresh prepare discovers enabled group capability")

    prejoin = send(known, "Known ID before acceptance")
    tick()
    shared = report(prejoin)["remote_conversation_id"]
    assert len(projection(shared, creator)) == 1 and projection(shared) == []

    decision = (root / "group-decision").read_text()
    decision_fields = {
        "decision_request_id": decision, "choices": [{"id": "yes", "label": "accept"}],
        "answer_rule": {"kind": "named", "address": "user:fixture-person"},
    }
    unavailable = send(f"group:{group['name']}", "Decider has not joined", **decision_fields)
    tick()
    result = report(unavailable)
    assert result["refusal"]["code"] == "invalid_field" and result["outcomes"] == []
    recipient(f"/v2/group-invitations/{invitation['id']}/accept", {})
    assert len(projection(shared)) == 1
    conversation = send(f"group:{group['name']}", "Named group decision", **decision_fields)
    tick()
    shared = report(conversation)["remote_conversation_id"]
    tb("sender", "people-update", {
        "conversation_id": conversation, "revision": 1, "title": "Revised group decision",
        "body": "synthetic group revision",
    })
    tick()
    # An update report carries only the new revision; the conversation binding
    # stays on the original send operation's report.
    history = operations(conversation)
    assert history[0]["report"]["remote_conversation_id"] == shared
    assert history[-1]["report"]["remote_revision"] == 2
    first, = projection(shared)
    other, = projection(shared, creator)
    assert first["request_revision"] == other["request_revision"] == 2
    status, _ = recipient(f"/v2/items/{other['item_id']}/answer",
                          {"request_revision": 2, "choice": "yes"}, identity=creator, expect=403)
    assert status == 403
    recipient(f"/v2/items/{first['item_id']}/answer", {"request_revision": 2, "choice": "yes"})
    tick()
    assert read_rows(gateway_db, "SELECT status FROM decision_requests WHERE id=?", (decision,)) == [("ruled",)]
    print("PASS group consent controls projection and named decider authority")

    marker = root / "lost-group-chat"
    reply = "Replay on group receipt loss"
    # Lose only this test's Chat on this conversation, after a fresh acceptance.
    lost_chat_env = dict(relay_env, E2E_LOST_ACCEPT=str(marker), E2E_LOST_ACCEPT_MATCH=json.dumps({
        "kind": "chat", "remote_conversation_id": shared, "content": {"body": reply},
    }))
    def group_position(position, label):
        # A completed group cursor is {rev, continuation, groups}; a baseline
        # cursor still carries a resume token and has no comparable rev.
        assert (isinstance(position, dict) and "token" not in position
                and position.get("groups") is True and type(position.get("rev")) is int
                and isinstance(position.get("continuation"), str)), \
            f"{label} is not a completed group cursor: keys={sorted(position or {})}"
        return position["continuation"], position["rev"]

    before_scope, before_rev = group_position(checkpoint(), "pre-reply cursor")
    with watcher(relay, root, lost_chat_env, log):
        recipient(f"/v2/items/{other['item_id']}/replies", {"text": reply}, identity=creator)
        wait_for(marker.exists, 15, "accepted group Chat with dropped response")
        lost = json.loads(marker.read_text())
        assert (lost["kind"], lost["remote_conversation_id"], lost["accepted"], lost["duplicate"]) == (
            "chat", shared, True, False), f"marker matched kind={lost.get('kind')}"
        query = "SELECT wakeId FROM people_events WHERE kind='chat' AND conversation=?"
        wakes = read_rows(gateway_db, query, (conversation,))
        kinds = read_rows(gateway_db, "SELECT kind, count(*) FROM people_events "
                          "WHERE conversation=? GROUP BY kind ORDER BY kind", (conversation,))
        lost_rows = read_rows(gateway_db, "SELECT wakeId FROM people_events "
                              "WHERE conversation=? AND kind='chat' AND event=?",
                              (conversation, lost["event_id"]))
        assert len(wakes) == 1 and wakes[0][0] and lost_rows == wakes, \
            f"chat wakes={len(wakes)} lost_rows={len(lost_rows)} event kinds={kinds}"
        # The relay holds at most one pending event; it must be the lost Chat, so
        # a later event cannot substitute for it during the retry delay.
        pending = read_rows(relay_db, "SELECT event FROM events")
        assert len(pending) == 1, f"pending relay events={len(pending)}"
        pending = json.loads(pending[0][0])
        assert (pending["event"]["kind"], pending["event"]["event_id"]) == ("chat", lost["event_id"]), \
            f"pending relay event kind={pending['event'].get('kind')}"
        # The watcher retries after its 15 s delay; allow two retry periods.
        wait_for(lambda: read_rows(relay_db, "SELECT count(*) FROM events") == [(0,)],
                 30, "group event ACK after report")
        assert read_rows(gateway_db, query, (conversation,)) == wakes
        # Same group continuation throughout; the retained Chat's position is past
        # the pre-reply rev, and after its ACK the stored cursor is at least there
        # (later events may move it further).
        event_scope, event_rev = group_position(pending["checkpoint"], "retained event cursor")
        after_scope, after_rev = group_position(checkpoint(), "post-ACK cursor")
        assert event_scope == after_scope == before_scope, "group continuation changed during replay"
        assert before_rev < event_rev <= after_rev, \
            f"group cursor did not advance: before={before_rev} event={event_rev} after={after_rev}"
    print("PASS group Chat replay preserves one durable wake and group cursor")

    # The other person Chats too, and the other person answers a question either may answer.
    question = send(known, "Either person may answer", answer_rule={"kind": "first"},
                    choices=[{"id": "yes", "label": "accept"}])
    tick()
    asked, = projection(report(question)["remote_conversation_id"], creator)
    recipient(f"/v2/items/{asked['item_id']}/answer", {"request_revision": 1, "choice": "yes"}, identity=creator)
    recipient(f"/v2/items/{first['item_id']}/replies", {"text": "Chat from the other person"})
    query = ("SELECT conversation, kind, count(*), count(DISTINCT wakeId) FROM people_events "
             "WHERE conversation IN (?,?) AND kind IN ('answer','chat') "
             "GROUP BY conversation, kind ORDER BY kind, conversation")
    expected = sorted([(conversation, "answer", 1), (question, "answer", 1), (conversation, "chat", 2)],
                      key=lambda row: (row[1], row[0]))
    for attempt in ("first pass", "repeat pass"):
        tick()
        rows = read_rows(gateway_db, query, (conversation, question))
        assert [row[:3] for row in rows] == expected, f"{attempt}: {[row[1:] for row in rows]}"
        # A named decision's answer is delivered as the ruling, so only the others carry a wake here.
        assert all(row[3] == row[2] for row in rows if row[:2] != (conversation, "answer")), \
            f"{attempt} wakes: {[row[1:] for row in rows]}"
    print("PASS each person's answer and Chat reaches the sender once, with none repeated")

    send_fault = root / "agent-fault"
    send_fault.mkdir(mode=0o700)
    (send_fault / "harklight-agent").symlink_to(Path(__file__).with_name("harklight-agent-fault"))
    lost = root / "lost-group-send"
    fault_env = dict(relay_env, PATH=str(send_fault) + os.pathsep + relay_env["PATH"],
                     E2E_REAL_AGENT=str(agent), E2E_INJECT_FLAG=str(lost),
                     E2E_RECEIVER=os.environ["E2E_RECEIVER"])
    fresh = send(known, "Group send with response loss")
    tick(fault_env, expected=1)
    assert report(fresh) is None
    accepted = lost.read_text()
    sql = "SELECT operation_id FROM writes ORDER BY rowid"
    issued = read_rows(relay_db, sql)
    tick()
    assert read_rows(relay_db, sql) == issued
    assert report(fresh)["remote_conversation_id"] == accepted
    assert len(projection(accepted)) == len(projection(accepted, creator)) == 1
    print("PASS group send response-loss recovery reuses the stable operation and remote item")
