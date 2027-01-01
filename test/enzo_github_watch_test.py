"""Offline synthetic endpoints for the shipped observer and its acceptance test."""

import copy
import hashlib
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
import unittest.mock

PROGRAM = Path(__file__).resolve().parents[1] / "priv/kungfu/uncle-enzo/sentinels/github-watch"
PREFIX = "uncle-enzo/github-watch/"
ROOT = "https://api.github.com/repos/example/widget/"
PULL = "https://github.com/example/widget/pull/"
HEAD = "a" * 40
MERGE = "b" * 40
HEAD2 = "c" * 40
QUEUE = "d" * 40
BACKPORT_MERGE = "e" * 40


def load(program):
    loader = importlib.machinery.SourceFileLoader("enzo_watch", str(program))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    loader.exec_module(module)
    return module


class Fixture:
    def __init__(self, demand, pattern):
        self.demand = demand
        self.pattern = pattern
        self.posts = []
        self.reads = []
        self.fail_post = False
        self.head_repo = {"full_name": "fork/widget"}

    def tightbeam_json(self, args):
        if args[:2] == ["sentinel", "demand"]:
            return {"demand": self.demand, "extra": "ignored"}
        if args[:2] == ["sentinel", "post"]:
            self.posts.append(dict(zip(("event", "key", "scope", "revision", "observation"),
                                       (args[3], args[5], *(item.split("=", 1)[1] for item in args[7::2])))))
            if self.fail_post:
                raise OSError("simulated lost acknowledgement after filing")
        return {}

    def rest(self, endpoint):
        self.reads.append(endpoint)
        path = endpoint.split("?")[0]
        ref = "main" if self.pattern.startswith("trunk") else "release/2.x"
        trunk_head = HEAD2 if self.pattern in {"trunk-h2", "trunk-merged-h2"} else HEAD
        if path.endswith("/pulls/17") and self.pattern in {"trunk-open", "trunk-all-terminal", "trunk-h2"}:
            return {"head": {"sha": trunk_head, "repo": self.head_repo},
                    "base": {"ref": ref}, "state": "open"}
        if path.endswith("/pulls/17"):
            return {"head": {"sha": trunk_head, "repo": self.head_repo},
                    "base": {"ref": ref}, "state": "closed", "merge_commit_sha": MERGE,
                    "extra": {"ignored": True}}
        if path.endswith("/issues/17/timeline"):
            return [{"event": "merged", "id": 1, "created_at": "2026-01-01T00:00:00Z",
                     "commit_id": MERGE}]
        if path.endswith("/pulls/81"):
            return {"head": {"sha": HEAD2}, "base": {"ref": "main"}, "state": "closed",
                    "merge_commit_sha": MERGE}
        if path.endswith("/issues/81/timeline"):
            return [{"event": "merged", "id": 81, "created_at": "2026-01-01T00:00:00Z",
                     "commit_id": MERGE}]
        if path.endswith("/pulls/89"):
            state = "closed" if self.pattern.startswith("backport-transition") else "open"
            return {"head": {"sha": HEAD}, "base": {"ref": ref}, "state": state}
        if path.endswith("/issues/89/timeline"):
            return [{"event": "closed", "id": 89, "created_at": "2026-01-02T00:00:00Z"}]
        if path.endswith("/pulls/92"):
            return {"head": {"sha": HEAD}, "base": {"ref": ref}, "state": "closed",
                    "merge_commit_sha": BACKPORT_MERGE}
        if path.endswith("/issues/92/timeline"):
            return [{"event": "merged", "id": 92, "created_at": "2099-01-03T00:00:00Z",
                     "commit_id": BACKPORT_MERGE}]
        if "/rules/branches/" in path:
            return [{"type": "required_status_checks", "parameters": {"required_status_checks": [
                {"context": "ci", "integration_id": 42}
            ]}}]
        if "/branches/" in path:
            return {"protected": False}
        if path.endswith("/check-runs"):
            return {"check_runs": [
                {"id": 2, "name": "ci", "status": "completed", "app": {"id": 42},
                 "conclusion": "success" if HEAD2 in path or QUEUE in path else "failure", "extra": 1},
                {"id": 3, "name": "advisory",
                 "status": "completed" if self.pattern == "trunk-all-terminal" else "queued",
                 "conclusion": "success" if self.pattern == "trunk-all-terminal" else None},
            ]}
        if path.endswith("/statuses"):
            return []
        if "/git/ref/" in path:
            oid = BACKPORT_MERGE if self.pattern.startswith("backport-transition") else MERGE
            return {"object": {"type": "commit", "sha": oid}}
        if "/releases/tags/" in path:
            return {"draft": self.pattern == "backport-transition-draft", "published_at": "2026-01-01T00:00:00Z",
                    "id": 3, "tag_name": "v2.3.1", "prerelease": False,
                    "html_url": "https://github.com/example/widget/releases/tag/v2.3.1"}
        raise AssertionError(endpoint)



class IssueFixture(Fixture):
    """Synthetic GitHub only; observer persistence and reconciliation are real."""
    def __init__(self):
        super().__init__([{"kind": PREFIX + "issue.changed",
                           "filter": {"repo": ["github.com/example/widget"], "label": ["ready"]}}], "issues")
        self.issue = {"id": 4200, "number": 42, "html_url": PULL.replace("/pull/", "/issues/") + "42",
                      "title": "Preserve my request", "body": "Original constraints",
                      "state": "open", "updated_at": "2026-01-01T00:00:00Z"}
        self.events = []
        self.timeline = []
        self.comments = []
        self.selected = True
        self.commands = []
        self.conditionals = []
        self.extra_issues = []
        self.unavailable = set()

    def tightbeam_json(self, args):
        self.commands.append(args)
        if args[0] == "execution-map":
            return {"items": []}
        if args[:2] == ["sentinel", "post"]:
            self.posts.append(list(args))
            if self.fail_post:
                raise OSError("lost acknowledgement")
            return {}
        return super().tightbeam_json(args)

    def rest_conditional(self, endpoint, etag=None):
        self.conditionals.append((endpoint, etag))
        value = self.rest(endpoint)
        next_etag = '"' + hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest() + '"'
        return (None if etag == next_etag else copy.deepcopy(value)), next_etag

    def rest(self, endpoint):
        self.reads.append(endpoint)
        path = endpoint.split("?")[0]
        if any(path.endswith("/issues/" + str(number)) for number in self.unavailable):
            raise self.read_error("unavailable issue")
        if path.endswith("/issues/events"):
            return self.events
        if path.endswith("/issues"):
            pr = dict(self.issue, id=4300, number=43, pull_request={})
            return ([self.issue, pr] if self.selected else []) + self.extra_issues
        if path.endswith("/issues/42"):
            return self.issue
        for issue in self.extra_issues:
            if path.endswith("/issues/" + str(issue["number"])):
                return issue
        if path.endswith("/timeline"):
            return self.timeline
        if path.endswith("/comments"):
            return self.comments
        raise AssertionError(endpoint)

class RepairFixture(Fixture):
    """A PR journey with formal review only: no inline threads or open browser."""
    def rest(self, endpoint):
        if endpoint.split("?")[0].endswith("/pulls/89"):
            return {"head": {"sha": HEAD2 if self.pattern in {"repair-new", "repair-green"} else HEAD},
                    "base": {"ref": "release/2.x", "sha": MERGE}, "state": "open"}
        if "/check-runs?" in endpoint:
            green = self.pattern == "repair-green"
            return {"check_runs": [
                {"id": 20 if green else 10, "name": "ci", "app": {"id": 42},
                 "status": "completed", "conclusion": "success" if green else "failure"},
                {"id": 11, "name": "advisory", "status": "completed" if green else "queued",
                 "conclusion": "success" if green else None}]}
        return super().rest(endpoint)

    def graphql(self, query, **variables):
        head = HEAD2 if self.pattern in {"repair-new", "repair-green"} else HEAD
        if "latestOpinionatedReviews" in query:
            field = "latestOpinionatedReviews"
            nodes = [{"id": "review-1", "state": "CHANGES_REQUESTED", "commit": {"oid": HEAD},
                      "submittedAt": "2026-01-01T00:00:00Z", "updatedAt": "2026-01-01T00:00:00Z",
                      "url": PULL + "89#pullrequestreview-1"}]
            if self.pattern == "repair-green":
                nodes = [{**nodes[0], "id": "review-2", "state": "APPROVED", "commit": {"oid": head}}]
        elif "reviewThreads" in query:
            field, nodes = "reviewThreads", []
        else:
            return {"repository": {"pullRequest": {
                "headRefOid": head, "baseRefOid": MERGE, "baseRefName": "release/2.x",
                "state": "OPEN", "mergeable": "CONFLICTING" if self.pattern == "repair-conflict" else "MERGEABLE",
                "reviewDecision": "APPROVED" if self.pattern == "repair-green" else "CHANGES_REQUESTED"}}}
        return {"repository": {"pullRequest": {field: {
            "nodes": nodes, "pageInfo": {"hasNextPage": False, "endCursor": None}}}}}


def demand(kind, scope):
    return {"kind": PREFIX + kind, "filter": {"scope": [scope]}}


class WatchTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.cursor = Path(self.tmp.name)
        self.watch = load(PROGRAM)

    def test_issue_restart_replays_exact_pending_then_tracks_offline_selection(self):
        fixture = IssueFixture()
        fixture.fail_post = True
        self.assertFalse(self.watch.Observer(fixture, self.cursor).poll())
        pending = fixture.posts[0]
        fixture.fail_post = False
        fixture.issue["body"] = "Changed during outage"
        fixture.issue["updated_at"] = "2026-01-02T00:00:00Z"
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(pending, fixture.posts[1])
        payloads = lambda: [json.loads(row[-1].split("=", 1)[1]) for row in fixture.posts]
        self.assertEqual([row["change"] for row in payloads()], ["selected", "selected", "edited"])
        self.assertTrue(all(row["issueId"] == 4200 for row in payloads()))
        before = len(fixture.posts)
        fixture.selected = False
        fixture.events = [{"id": 50, "event": "labeled", "label": {"name": "ready"}, "issue": fixture.issue, "created_at": "2000-01-01T00:00:00Z"},
                          {"id": 51, "event": "unlabeled", "label": {"name": "ready"}, "issue": fixture.issue}]
        fixture.timeline = [{"id": 50, "event": "labeled", "label": {"name": "ready"},
                             "created_at": "2099-01-03T00:00:00Z"}]
        fixture.comments = [{"id": 70, "body": "Question", "html_url": fixture.issue["html_url"] + "#issuecomment-70",
                             "updated_at": "2099-01-03T00:00:00Z"},
                            {"id": 71, "body": "<!-- uncle-enzo:github-issue:4200 --> PR link", "updated_at": "2099-01-03T00:00:00Z"}]
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual([row["change"] for row in payloads()[before:]], ["labeled", "comment"])
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(len(fixture.posts), before + 2)
        self.assertTrue(any(etag for _, etag in fixture.conditionals))
        self.assertTrue(any("/comments?since=" in endpoint for endpoint, _ in fixture.conditionals))
        fixture.comments[0]["body"] = "Edited question"
        fixture.comments[0]["updated_at"] = "2099-01-04T00:00:00Z"
        fixture.timeline.append({"id": 80, "event": "reopened", "created_at": "2099-01-04T00:00:00Z"})
        fixture.events.insert(0, {"id": 80, "event": "reopened", "issue": fixture.issue})
        # The issue timestamp did not change, but the edited comment must arrive.
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual([row["change"] for row in payloads()[-2:]], ["reopened", "comment"])

    def test_fresh_selection_snapshots_old_history_and_isolates_unavailable_issue(self):
        fixture = IssueFixture()
        fixture.read_error = self.watch.ReadError
        fixture.events = [{"id": 90, "event": "reopened", "issue": fixture.issue}]
        fixture.timeline = [{"id": 90, "event": "reopened", "created_at": "2000-01-01T00:00:00Z"}]
        fixture.comments = [{"id": 70, "body": "Old question", "updated_at": "2000-01-01T00:00:00Z",
                             "html_url": fixture.issue["html_url"] + "#issuecomment-70"}]
        fixture.extra_issues = [dict(fixture.issue, id=4400, number=44,
                                    html_url=fixture.issue["html_url"].replace("/42", "/44"))]
        fixture.unavailable = {44}
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        payloads = [json.loads(row[-1].split("=", 1)[1]) for row in fixture.posts]
        self.assertEqual(len(payloads), 1)
        self.assertEqual(payloads[0]["change"], "selected")
        self.assertEqual(payloads[0]["lastReopenId"], 90)
        self.assertEqual(set(payloads[0]["commentRevisions"]), {"70"})
        fixture.unavailable.clear()
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(len(fixture.posts), 2)
        self.assertEqual(json.loads(fixture.posts[-1][-1].split("=", 1)[1])["issueId"], 4400)

    def test_label_added_then_removed_offline_still_selects_and_delivers_later_history(self):
        fixture = IssueFixture()
        fixture.selected = False
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(fixture.posts, [])
        fixture.events = [
            {"id": 53, "event": "reopened", "issue": fixture.issue},
            {"id": 52, "event": "unlabeled", "label": {"name": "ready"}, "issue": fixture.issue},
            {"id": 51, "event": "labeled", "label": {"name": "ready"}, "issue": fixture.issue,
             "created_at": "2000-01-01T00:00:00Z"},
        ]
        fixture.timeline = [{"id": 53, "event": "reopened", "created_at": "2099-01-01T00:00:00Z"}]
        fixture.comments = [{"id": 80, "body": "Offline question", "updated_at": "2099-01-01T00:00:00Z",
                             "html_url": fixture.issue["html_url"] + "#issuecomment-80"}]
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        payloads = [json.loads(row[-1].split("=", 1)[1]) for row in fixture.posts]
        self.assertEqual([row["change"] for row in payloads], ["selected", "reopened", "comment"])
        self.assertIsNone(payloads[0]["lastReopenId"])
        self.assertEqual(payloads[0]["commentRevisions"], {})
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(len(fixture.posts), 3)

    def test_formal_review_failure_conflict_and_retry_survive_restart(self):
        fixture = RepairFixture([demand("pr.repair-changed", PULL + "89"),
                                 demand("pr.observed-checks-terminal", PULL + "89")], "repair-start")
        def poll():
            self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        poll()
        first = fixture.posts[0]
        changes = json.loads(first["observation"])["changes"]
        self.assertEqual(changes["review"]["threads"], [])
        self.assertEqual(changes["review"]["reviews"][0]["state"], "CHANGES_REQUESTED")
        self.assertEqual(len(changes["failures"]), 1)
        poll()
        self.assertEqual(fixture.posts, [first])
        fixture.pattern = "repair-conflict"
        poll()
        self.assertEqual(json.loads(fixture.posts[-1]["observation"])["changes"]["conflict"]["state"], "CONFLICTING")
        fixture.pattern = "repair-new"
        poll()
        changes = json.loads(fixture.posts[-1]["observation"])["changes"]
        self.assertEqual(changes["head"], {"previous": HEAD, "current": HEAD2})
        self.assertEqual(changes["conflict"]["state"], "MERGEABLE")
        fixture.pattern = "repair-green"
        poll()
        self.assertEqual(fixture.posts[-1]["event"], PREFIX + "pr.observed-checks-terminal")
        review = json.loads(fixture.posts[-2]["observation"])["changes"]["review"]
        approvals = [row for row in review["reviews"] if row["state"] == "APPROVED" and not row.get("removed")]
        self.assertEqual([row["commit"]["oid"] for row in approvals], [HEAD2])
        self.assertEqual(review["decision"], "APPROVED")

    def test_repair_lost_ack_replays_same_occurrence_after_restart(self):
        fixture = RepairFixture([demand("pr.repair-changed", PULL + "89")], "repair-start")
        fixture.fail_post = True
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        first = fixture.posts[0]
        fixture.fail_post = False
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(fixture.posts, [first, first])
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(fixture.posts, [first, first])

    def test_thread_comments_inline_then_paginated_and_resolved(self):
        class Threads(RepairFixture):
            def graphql(self, query, **variables):
                self.reads.append((query, variables))
                comment = lambda number: {"id": str(number), "updatedAt": "2026-01-01T00:00:00Z",
                                          "url": PULL + "89#discussion-" + str(number),
                                          "pullRequestReview": {"id": "review-1", "commit": {"oid": HEAD}}}
                if "node(id:" in query:
                    self_outer.assertEqual(variables["cursor"], "page-2")
                    return {"node": {"comments": {"nodes": [comment(2)],
                            "pageInfo": {"hasNextPage": False, "endCursor": None}}}}
                result = super().graphql(query, **variables)
                if "reviewThreads" in query:
                    result["repository"]["pullRequest"]["reviewThreads"]["nodes"] = [{
                        "id": "thread-1", "isResolved": self.pattern == "repair-green", "isOutdated": False,
                        "comments": {"nodes": [comment(1)],
                                     "pageInfo": {"hasNextPage": True, "endCursor": "page-2"}}}]
                return result
        self_outer = self
        fixture = Threads([demand("pr.repair-changed", PULL + "89")], "repair-start")
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        changes = json.loads(fixture.posts[-1]["observation"])["changes"]
        self.assertEqual([row["id"] for row in changes["review"]["threads"][0]["comments"]], ["1", "2"])
        queries = [row[0] for row in fixture.reads if isinstance(row, tuple)]
        self.assertEqual(sum("node(id:" in query for query in queries), 1)
        self.assertTrue(all("body" not in query for query in queries))
        fixture.pattern = "repair-green"
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        review = json.loads(fixture.posts[-1]["observation"])["changes"]["review"]
        self.assertTrue(review["threads"][0]["isResolved"])

    def test_repair_post_outage_does_not_hold_up_checks_or_closure(self):
        class Outage(RepairFixture):
            def tightbeam_json(self, args):
                if args[:2] == ["sentinel", "post"] and args[3] == PREFIX + "pr.repair-changed":
                    super().tightbeam_json(args)
                    raise OSError("repair post unavailable")
                return super().tightbeam_json(args)

            def rest(self, endpoint):
                if "/issues/89/timeline" in endpoint and self.pattern != "repair-closed":
                    return []
                if self.pattern == "repair-closed" and endpoint.split("?")[0].endswith("/pulls/89"):
                    return {"head": {"sha": HEAD2}, "base": {"ref": "release/2.x", "sha": MERGE},
                            "state": "closed"}
                return super().rest(endpoint)

        scope = PULL + "89"
        fixture = Outage([demand(kind, scope) for kind in
                          ["pr.repair-changed", "pr.observed-checks-terminal", "pr.settled"]], "repair-green")
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertIn(PREFIX + "pr.observed-checks-terminal", [post["event"] for post in fixture.posts])
        first = fixture.posts[0]
        fixture.pattern = "repair-closed"
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(fixture.posts[2], first)
        self.assertEqual(fixture.posts[-1]["event"], PREFIX + "pr.settled")
        self.assertEqual(json.loads(fixture.posts[-1]["observation"])["state"], "closed-unmerged")

    def test_base_movement_does_not_repeat_conflict_or_claim_clearance(self):
        class Moving(RepairFixture):
            base_revision = MERGE
            move_during_read = False

            def graphql(self, query, **variables):
                result = super().graphql(query, **variables)
                metadata = result["repository"]["pullRequest"]
                if "baseRefOid" in metadata:
                    metadata["baseRefOid"] = self.base_revision
                return result

            def rest(self, endpoint):
                result = super().rest(endpoint)
                if endpoint.split("?")[0].endswith("/pulls/89"):
                    result["base"]["sha"] = QUEUE if self.move_during_read else self.base_revision
                return result

        fixture = Moving([demand("pr.repair-changed", PULL + "89")], "repair-conflict")
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        fixture.base_revision = QUEUE
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(len(fixture.posts), 1)
        fixture.base_revision = MERGE
        fixture.move_during_read = True
        fixture.pattern = "repair-start"
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(len(fixture.posts), 1)
        fixture.move_during_read = False
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(json.loads(fixture.posts[-1]["observation"])["changes"]["conflict"]["state"], "MERGEABLE")

    def test_graphql_sends_numeric_number_but_literal_string_cursors(self):
        runner = self.watch.Runner(None)
        with unittest.mock.patch.object(runner, "_gh", return_value='{"data":{}}') as gh:
            runner.graphql("query", number=89, cursor="001", owner="example")
        self.assertEqual(gh.call_args.args[0], ["api", "graphql", "-f", "query=query",
                                               "-F", "number=89", "-f", "cursor=001", "-f", "owner=example"])

    def test_review_deltas_omit_unchanged_findings_and_preserve_removal_ids(self):
        class Delta(RepairFixture):
            def graphql(self, query, **variables):
                result = super().graphql(query, **variables)
                pull = result["repository"]["pullRequest"]
                if "latestOpinionatedReviews" in pull:
                    rows = pull["latestOpinionatedReviews"]["nodes"]
                    if self.pattern != "repair-remove":
                        rows.append({**rows[0], "id": "unrelated-review"})
                if "reviewThreads" in pull:
                    comment = lambda number: {"id": str(number), "updatedAt": self.pattern if number == 1 else "unchanged",
                                              "url": PULL + "89#discussion-" + str(number),
                                              "pullRequestReview": {"id": "review-1", "commit": {"oid": HEAD}}}
                    comments = [comment(1), comment(2)]
                    if self.pattern == "repair-remove":
                        comments = comments[:1]
                    threads = [{"id": "thread-1", "isResolved": self.pattern == "repair-remove",
                                "isOutdated": self.pattern == "repair-remove",
                                "comments": {"nodes": comments,
                                             "pageInfo": {"hasNextPage": False, "endCursor": None}}}]
                    if self.pattern != "repair-remove":
                        threads.append({"id": "unrelated-thread", "isResolved": False, "isOutdated": False,
                                        "comments": {"nodes": [], "pageInfo": {
                                            "hasNextPage": False, "endCursor": None}}})
                    pull["reviewThreads"]["nodes"] = threads
                return result

        fixture = Delta([demand("pr.repair-changed", PULL + "89")], "repair-start")
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        fixture.pattern = "repair-edit"
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        delta = json.loads(fixture.posts[-1]["observation"])["changes"]["review"]
        self.assertEqual(set(delta), {"threads"})
        self.assertEqual([thread["id"] for thread in delta["threads"]], ["thread-1"])
        self.assertEqual([comment["id"] for comment in delta["threads"][0]["comments"]], ["1"])
        saved = json.loads(next(self.cursor.glob("repair-*.json")).read_text())["snapshot"]["review"]
        self.assertEqual(len(saved["reviews"]), 2)
        self.assertEqual(len(saved["threads"]), 2)
        self.assertEqual(len(saved["threads"][0]["comments"]), 2)
        fixture.pattern = "repair-remove"
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        delta = json.loads(fixture.posts[-1]["observation"])["changes"]["review"]
        self.assertEqual([(row["id"], row["removed"]) for row in delta["reviews"]], [("unrelated-review", True)])
        thread, removed_thread = delta["threads"]
        self.assertTrue(thread["isResolved"])
        self.assertTrue(thread["isOutdated"])
        self.assertEqual(thread["comments"][1]["id"], "2")
        self.assertTrue(thread["comments"][1]["removed"])
        self.assertEqual(removed_thread["id"], "unrelated-thread")
        self.assertTrue(removed_thread["removed"])
        self.assertNotIn("comments", removed_thread)
        count = len(fixture.posts)
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(len(fixture.posts), count)

    def test_trunk_merge_replays_identically_after_restart(self):
        fixture = Fixture([demand("pr.merged", PULL + "17"), demand("pr.settled", PULL + "17")], "trunk")
        observer = self.watch.Observer(fixture, self.cursor)
        fixture.fail_post = True
        self.assertFalse(observer.poll())
        self.assertEqual(len(list(self.cursor.iterdir())), 1)
        self.assertTrue(next(self.cursor.iterdir()).name.startswith("merge-"))
        fixture.fail_post = False
        fixture.head_repo = None
        self.assertTrue(observer.poll())
        fixture.head_repo = {"full_name": "renamed/widget"}
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(fixture.posts[0], fixture.posts[1])
        self.assertEqual(fixture.posts[1:3], fixture.posts[3:])
        self.assertEqual(len({post["key"] for post in fixture.posts}), 2)
        self.assertEqual(fixture.posts[0]["revision"], MERGE)
        first = json.loads(fixture.posts[0]["observation"])
        self.assertEqual((first["base"], first["head"], first["headRepository"]),
                         ("main", HEAD, "fork/widget"))
        self.assertTrue(all(json.loads(post["observation"]) == first for post in fixture.posts))

    def test_long_timeline_resumes_last_page_with_bounded_overlap(self):
        class Paged(Fixture):
            def rest(self, endpoint):
                if "/timeline?" not in endpoint:
                    return super().rest(endpoint)
                self.reads.append(endpoint)
                page = int(endpoint.split("page=")[-1])
                if page <= 2:
                    return [{"event": "commented", "id": page * 100 + i} for i in range(100)]
                return [{"event": "merged", "id": 400, "created_at": "2026-01-01T00:00:00Z",
                         "commit_id": MERGE}]

        fixture = Paged([demand("pr.merged", PULL + "17")], "trunk")
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        pages = lambda: [x.split("page=")[-1] for x in fixture.reads if "/timeline?" in x]
        self.assertEqual(pages(), ["1", "2", "3"])
        fixture.reads.clear()
        self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
        self.assertEqual(pages(), ["3"])
        self.assertEqual(fixture.posts[0], fixture.posts[1])

    def test_paired_events_use_distinct_evidence_and_demand(self):
        watch = self.watch
        visible = "pr.observed-checks-terminal"
        required = "pr.checks-completed"
        required_a = {"context": "A", "integration_id": 42}
        required_b = {"context": "B"}
        a = {"id": 4, "name": "A", "app": {"id": 42}, "status": "completed", "conclusion": "failure"}
        b = {"id": 5, "name": "B", "status": "completed", "conclusion": "success"}
        pending_b = {**b, "status": "queued", "conclusion": None}

        class ChecksFixture(Fixture):
            def rest(self, endpoint):
                if "/rules/branches/" in endpoint:
                    return [{"type": "required_status_checks", "parameters": {
                        "required_status_checks": self.requirements or []
                    }}]
                if endpoint.endswith("/protection"):
                    raise watch.ReadError("protection unavailable")
                if "/branches/" in endpoint:
                    return {"protected": self.requirements is None}
                if "/check-runs?" in endpoint:
                    return {"check_runs": self.checks}
                return super().rest(endpoint)

        cases = [
            (None, [{**a, "isRequired": True}], {visible, required}, {visible}),
            ([], [a], {visible, required}, {visible}),
            ([required_a, required_b], [a], {visible, required}, {visible}),
            ([required_a], [a, pending_b], {visible, required}, {required}),
            ([required_a], [{**a, "conclusion": "unknown"}], {visible, required}, set()),
            ([required_a, required_b], [a, b], {visible, required}, {visible, required}),
            (None, [], {visible, required}, set()),
            ([], [], {visible, required}, set()),
            ([required_a, required_b], [a, b], {visible}, {visible}),
            ([required_a, required_b], [a, b], {required}, {required}),
        ]
        for requirements, checks, kinds, expected in cases:
            with self.subTest(requirements=requirements, checks=checks, kinds=kinds):
                fixture = ChecksFixture([demand(kind, PULL + "89") for kind in kinds], "backport")
                fixture.requirements = requirements
                fixture.checks = checks
                observer = watch.Observer(fixture, self.cursor)
                self.assertTrue(observer.poll())
                self.assertEqual({post["event"] for post in fixture.posts}, {PREFIX + k for k in expected})
                self.assertEqual(len({post["key"] for post in fixture.posts}), len(expected))
                for post in fixture.posts:
                    self.assertEqual(post["revision"], HEAD)
                    payload = json.loads(post["observation"])
                    if post["event"] == PREFIX + required:
                        self.assertEqual(payload["requirements"][0],
                                         ["A", 42, [["check-run", 4, 42, "failure"]]])
                    else:
                        self.assertEqual(payload["count"], len(checks))
                initial = fixture.posts.copy()
                self.assertTrue(observer.poll())
                self.assertEqual(fixture.posts, initial + initial)
                if kinds == {visible}:
                    self.assertFalse(any("/rules/branches/" in path for path in fixture.reads))

    def test_mixed_required_workflow_and_status_only_reports_visible_completion(self):
        class Mixed(Fixture):
            def rest(self, endpoint):
                if "/rules/branches/" in endpoint:
                    return [*super().rest(endpoint), {"type": "workflows", "parameters": {}}]
                if "/check-runs?" in endpoint:
                    return {"check_runs": [{"id": 2, "name": "ci", "app": {"id": 42},
                                            "status": "completed", "conclusion": "failure"}]}
                return super().rest(endpoint)

        scope = PULL + "89"
        fixture = Mixed([demand("pr.checks-completed", scope),
                         demand("pr.observed-checks-terminal", scope)], "backport")
        with unittest.mock.patch("sys.stderr", new_callable=io.StringIO) as errors:
            self.assertTrue(self.watch.Observer(fixture, self.cursor).poll())
            self.assertIn("required workflow", errors.getvalue())
        self.assertEqual([post["event"] for post in fixture.posts],
                         [PREFIX + "pr.observed-checks-terminal"])

    def test_required_source_and_latest_attempt_must_match(self):
        observer = self.watch.Observer(None, self.cursor)
        required = [("ci", 42), ("macos", None)]
        ci = {"source": "check-run", "id": 1, "name": "ci", "app": 42, "conclusion": "failure"}
        macos = {"source": "status", "id": 2, "name": "macos", "conclusion": "success"}
        self.assertEqual(observer.completed_requirements(required, [ci]), [])
        self.assertEqual(observer.completed_requirements(required, [{**ci, "app": 41}, macos]), [])
        pending = {**ci, "id": 3, "conclusion": None}
        self.assertEqual(observer.completed_requirements(required, [ci, macos, pending]), [])
        self.assertEqual(observer.completed_requirements(required, [ci, macos])[0]["attempts"], [ci])


BUILD_WATCH = PROGRAM.with_name("build-watch")


class WitnessSampleTest(unittest.TestCase):
    """Current-state samples within one launch: lost replies and returning demand."""

    def test_pull_head_lost_reply_and_returning_demand_post_fresh_samples(self):
        watch = load(PROGRAM)
        scope = '{"pull":7,"repo":"github.com/example/widget"}'
        selected = [{"kind": PREFIX + "pr.head", "filter": {"scope": [scope]}}]

        class Runner:
            def __init__(self):
                self.demand, self.head, self.lost, self.posts = selected, HEAD, False, []

            def tightbeam_json(self, args):
                if args[:2] == ["sentinel", "demand"]:
                    return {"demand": self.demand}
                if args[:2] == ["sentinel", "post"]:
                    self.posts.append(json.loads(args[-1].removeprefix("witness=")))
                    if self.lost:
                        raise watch.ReadError("tightbeam failed: reply lost after filing")
                return {}

            def rest(self, endpoint):
                return {"head": {"sha": self.head}, "base": {"ref": "main"}, "state": "open"}

        runner = Runner()
        with tempfile.TemporaryDirectory() as cursors:
            observer = watch.Observer(runner, Path(cursors))
            observer.poll()
            runner.head, runner.lost = HEAD2, True
            self.assertFalse(observer.poll())
            runner.head, runner.lost = HEAD, False
            observer.poll()
            observer.poll()
            runner.demand = []
            observer.poll()
            runner.demand = selected
            observer.poll()
        heads = [post["result"]["head"] for post in runner.posts]
        orders = [post["order"]["value"] for post in runner.posts]
        self.assertEqual(heads, [HEAD, HEAD2, HEAD, HEAD])
        self.assertEqual(orders, sorted(set(orders)))

    def test_route_lost_reply_and_returning_demand_post_fresh_samples(self):
        watch = load(BUILD_WATCH)
        scope = '{"route":"staging"}'
        selected = [{"kind": watch.ROUTE_EVENT, "filter": {"scope": [scope]}}]
        state = {"demand": selected, "tag": "v1", "lost": False}
        posts = []

        def tightbeam(args):
            if args[:2] == ["sentinel", "demand"]:
                return {"demand": state["demand"]}
            if args[:2] == ["sentinel", "post"]:
                posts.append(json.loads(args[-1].removeprefix("witness=")))
                if state["lost"]:
                    raise RuntimeError("reply lost after filing")
            return {}

        def urlopen(endpoint, timeout):
            build = {"product": "widget", "tag": state["tag"], "sourceCommit": HEAD}
            return io.BytesIO(json.dumps(build).encode())

        observer = watch.Observer({"staging": "http://staging.invalid/version"}, None)
        observer.tightbeam = tightbeam
        with unittest.mock.patch.object(watch, "urlopen", urlopen):
            observer.poll()
            state.update(tag="v2", lost=True)
            self.assertFalse(observer.poll())
            state.update(tag="v1", lost=False)
            observer.poll()
            observer.poll()
            state["demand"] = []
            observer.poll()
            state["demand"] = selected
            observer.poll()
        tags = [post["result"]["build"]["tag"] for post in posts]
        orders = [post["order"]["value"] for post in posts]
        self.assertEqual(tags, ["v1", "v2", "v1", "v1"])
        self.assertEqual(orders, sorted(set(orders)))

    def test_typed_subjects_accept_the_gateway_repository_names_exactly(self):
        watch = load(PROGRAM)
        for repo in ("github.com/Example/Widget", "github.com/example/.github"):
            scope = json.dumps({"pull": 7, "repo": repo}, separators=(",", ":"), sort_keys=True)
            self.assertEqual(watch.witness_subject("pr.head", scope), {"pull": 7, "repo": repo})
        for repo in ("github.com/.example/widget", "github.com/example/widget/extra"):
            scope = json.dumps({"pull": 7, "repo": repo}, separators=(",", ":"), sort_keys=True)
            self.assertIsNone(watch.witness_subject("pr.head", scope))
        self.assertIsNone(watch.PR.fullmatch("https://github.com/Example/Widget/pull/7"))

    def test_pull_head_resample_demand_posts_unchanged_result_afresh(self):
        watch = load(PROGRAM)
        scope = '{"pull":7,"repo":"github.com/Example/Widget"}'
        plain = {"kind": PREFIX + "pr.head", "filter": {"scope": [scope]}}
        fresh = dict(plain, resample=True)
        merge = {"kind": PREFIX + "pr.merge", "filter": {"scope": [scope]}, "resample": True}

        class Runner:
            def __init__(self):
                self.demand, self.posts = [plain], []

            def tightbeam_json(self, args):
                if args[:2] == ["sentinel", "demand"]:
                    return {"demand": self.demand}
                if args[:2] == ["sentinel", "post"]:
                    self.posts.append(json.loads(args[-1].removeprefix("witness=")))
                return {}

            def rest(self, endpoint):
                return {"head": {"sha": HEAD}, "base": {"ref": "main"}, "state": "open"}

        runner = Runner()
        with tempfile.TemporaryDirectory() as cursors:
            observer = watch.Observer(runner, Path(cursors))
            observer.poll()
            observer.poll()
            # The selection never leaves demand; an overlapping entry asks to resample.
            runner.demand = [plain, fresh]
            observer.poll()
            observer.poll()
            runner.demand = [plain]
            observer.poll()
            # A resample bit on an occurrence kind does not touch the head sample.
            runner.demand = [plain, merge]
            observer.poll()
        heads = [post for post in runner.posts if post["type"] == "github.pull.head/v1"]
        self.assertEqual([post["result"]["head"] for post in heads], [HEAD, HEAD, HEAD])
        self.assertTrue(all(post["subject"]["repo"] == "github.com/Example/Widget" for post in heads))
        orders = [post["order"]["value"] for post in heads]
        self.assertEqual(orders, sorted(set(orders)))
        self.assertEqual(len({post["occurrence"] for post in heads}), 3)

    def test_route_resample_demand_posts_unchanged_build_afresh(self):
        watch = load(BUILD_WATCH)
        scope = '{"route":"staging"}'
        plain = {"kind": watch.ROUTE_EVENT, "filter": {"scope": [scope]}}
        state = {"demand": [plain]}
        posts = []

        def tightbeam(args):
            if args[:2] == ["sentinel", "demand"]:
                return {"demand": state["demand"]}
            if args[:2] == ["sentinel", "post"]:
                posts.append(json.loads(args[-1].removeprefix("witness=")))
            return {}

        def urlopen(endpoint, timeout):
            build = {"product": "widget", "tag": "v1", "sourceCommit": HEAD}
            return io.BytesIO(json.dumps(build).encode())

        observer = watch.Observer({"staging": "http://staging.invalid/version"}, None)
        observer.tightbeam = tightbeam
        with unittest.mock.patch.object(watch, "urlopen", urlopen):
            observer.poll()
            observer.poll()
            state["demand"] = [plain, dict(plain, resample=True)]
            observer.poll()
            observer.poll()
            state["demand"] = [plain]
            observer.poll()
        self.assertEqual([post["result"]["build"]["tag"] for post in posts], ["v1", "v1", "v1"])
        orders = [post["order"]["value"] for post in posts]
        self.assertEqual(orders, sorted(set(orders)))


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "--gh-fixture":
        with open(os.environ["ENZO_FIXTURE_READS"], "a", encoding="utf-8") as reads:
            print(sys.argv[2], file=reads)
        if "ENZO_FIXTURE_COMMENT_STORE" in os.environ:
            store = Path(os.environ["ENZO_FIXTURE_COMMENT_STORE"])
            comments = json.loads(store.read_text()) if store.exists() else []
            args = sys.argv[3:]
            method = args[args.index("--method") + 1] if "--method" in args else "GET"
            if method == "GET":
                print(json.dumps(comments))
                sys.exit(0)
            body = args[args.index("--field") + 1].split("=", 1)[1]
            if method == "POST":
                comments.append({"id": 700, "body": body,
                                 "html_url": "https://github.com/example/widget/issues/42#issuecomment-700"})
            elif method == "PATCH":
                comments[0]["body"] = body
            else:
                raise AssertionError(method)
            store.write_text(json.dumps(comments))
            if method == "POST":
                print("simulated response loss after accepted comment", file=sys.stderr)
                sys.exit(1)
            print(json.dumps(comments[0]))
            sys.exit(0)
        pattern = os.environ["ENZO_FIXTURE_PATTERN"]
        fixture = (IssueFixture() if pattern.startswith("issues") else
                   RepairFixture([], pattern) if pattern.startswith("repair-") else Fixture([], pattern))
        if pattern in {"issues-edited", "issues-reopened"}:
            fixture.issue["body"] = "Edited original request"
            fixture.issue["updated_at"] = "2099-01-01T00:00:00Z"
        if pattern == "issues-reopened":
            fixture.events = [{"id": 90, "event": "reopened", "issue": fixture.issue}]
            fixture.timeline = [{"id": 90, "event": "reopened", "created_at": "2099-01-01T00:00:00Z"}]
        if sys.argv[2] == "graphql":
            query = next(arg[6:] for arg in sys.argv[3:] if arg.startswith("query="))
            print(json.dumps({"data": fixture.graphql(query)}))
            sys.exit(0)
        value = fixture.rest(sys.argv[2])
        if "--include" in sys.argv:
            etag = '"' + hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest() + '"'
            if "If-None-Match: " + etag in sys.argv:
                print("HTTP/2.0 304 Not Modified\nETag: " + etag + "\n")
                print("gh: HTTP 304", file=sys.stderr)
                sys.exit(1)
            print("HTTP/2 200 OK\nETag: " + etag + "\n")
        print(json.dumps(value))
    else:
        unittest.main()
