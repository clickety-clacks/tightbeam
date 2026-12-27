---
name: enzo-github-observe
description: Observe exact GitHub subjects and record linked evidence.
---

When a watched event will affect assigned work, register a bounded wait with the full event name and canonical scope. Read the subject immediately after subscribing to cover a transition that preceded the subscription. Recheck the repository, target and revision when consuming the result. Merge facts carry the integration commit, timeline identity and any base and head metadata available on first observation. The observer retains those first details before filing, so a replay after a fork rename or deletion can reuse them. Read the PR separately when additional details are needed. A replayed fact can predate a new subscription. Follow the exact read even when the observer is disabled.

Use `uncle-enzo/github-watch/` with `pr.repair-changed`, `pr.observed-checks-terminal`, `pr.checks-completed`, `pr.merged`, `pr.closed`, `pr.settled`, `branch.check-failed`, `tag.observed` or `release.published`. The scope for a PR is its HTTPS GitHub URL. For branches and tags use the HTTPS API ref locator, for example `https://api.github.com/repos/example/widget/git/ref/heads/release%2F2.x`. For a release by tag use `https://api.github.com/repos/example/widget/releases/tags/v2.3.1`. Encode a ref or tag as one percent-encoded path component, retaining its case.

The observation has scope, revision and a JSON string with source details. Read the known fields and preserve unfamiliar members if retaining the original. A checks-completed fact means the observer resolved a nonempty requirement set and found terminal results for every requirement. Failure is terminal. Unknown requirements and a confirmed empty set produce no checks-completed fact. An applicable required workflow without resolved execution evidence keeps the requirement set unknown. A separate observed-checks-terminal fact describes a nonempty snapshot of visible rows. Demand it independently when visible results are sufficient. A pending optional row delays the visible snapshot while a missing required row prevents required-check completion. Apply the repository's elected required checks and review policy separately, and compare observations to the exact checked commit. Merge-queue group checks and PR head checks may use different commits. Polling can miss transient states. A broad subscription can receive matching facts produced for someone else's concrete demand.

Explicitly identify the work item or assignment before recording evidence using your existing CLI identity. Use one string per value and preserve current entries when setting a many-valued memento.

- `uncle-enzo/github-target` is compact JSON such as `{"ref":"refs/heads/main","repo":"github.com/example/widget"}`.
- `uncle-enzo/github-pr` is a canonical PR URL.
- `uncle-enzo/github-revision` is a canonical commit URL on an assignment or attest.
- `uncle-enzo/github-integration` is compact JSON with `oid`, `ref`, `repo` and the optional `pr` number.
- `uncle-enzo/github-evidence` is a URL or recorded artifact ID.

Use sorted keys for JSON strings and retain additional members on round-trip. Each name holds at most 32 values, each 1–1024 bytes. On work or assignment rows use `tightbeam memento-set --record work_item:<id> --name uncle-enzo/github-pr --value <url>` with repeated `--value` for the full intended set. Use inline `--memento name=value` on an attest when evidence belongs to that attest. Work-item closure and a separate memento set have separate outcomes.

For issue intake, the designated executive subscribes to `uncle-enzo/github-watch/issue.changed` in standing mode with both `repo` (such as `github.com/example/widget`) and `label` (the repository's selection label). The observation scope is the issue URL. The revision identifies the occurrence and the JSON observation identifies the issue, change kind and source references. Route these under `enzo-github-intake`. `uncle-enzo/github-issue` links the GitHub ID and URL to the work item. `uncle-enzo/github-issue-routed` records what has already been sent to its delivery owner.

For PR delivery, the owner follows `pr.repair-changed` and the applicable check event with standing subscriptions:

```sh
tightbeam sentinel subscribe --event uncle-enzo/github-watch/pr.repair-changed --where scope=<PR-URL> --mode standing
tightbeam sentinel subscribe --event uncle-enzo/github-watch/pr.observed-checks-terminal --where scope=<PR-URL> --mode standing
tightbeam wake --session <owner> --assignment <coordination> --when-fact uncle-enzo/github-watch/pr.settled --when-scope <PR-URL> --fallback-after 3h --wait-reason "Waiting for the PR outcome" --prompt "Read the work, attests and live PR; reconcile repairs and outcome"
```

Use `pr.checks-completed` instead of the visible-check event when the repository uses known required checks. Subscribe first, then read immediately. Standing subscriptions have no fallback; the settlement wait has one. If it fires while the PR remains open, reread and renew it. After restart, match the wake's canonical PR URL to `assignments --session <owner>` and recover the linked work. With the optional watcher disabled, read GitHub directly and leave a bounded follow-up for pending external work.

A repair observation carries `changes`: `head` has previous/current OIDs; `review` has decision, reviews and threads with IDs, states, edit versions, reviewed commit where known and comment links; `failures` identifies each failed source, attempt ID, name, app when known, conclusion and evidence; `conflict` carries confirmed mergeability, head, destination branch and destination commit. First observation includes the head and open findings. Subsequent material changes include resolution, dismissal, edited discussion and reopening. `UNKNOWN` mergeability is pending calculation, not conflict or clearance. Incomplete review reads leave that evidence unknown while checks and settlement continue. The watcher pages reviews, threads and comment identities/edit versions/links (without comment bodies) only for explicitly demanded repair observations, checks the head and destination for movement, and persists an exact pending occurrence before posting. The first comment page comes inline with each thread; only further pages need another query. Repair-post retries leave check and settlement reporting available. A retry after restart reuses it; a reopened discussion can produce a later occurrence. This checkpoint recovers observations; the work item holds repair history.

Read the live discussion, replies and current check attempts before routing work. Compare the PR's commit to the progress and judgments on the linked work. Review objections include formal requests without inline comments. A resolved or outdated line is evidence to inspect, not a substitute for judgment. Check settlement includes failure and says nothing about repository readiness by itself.
