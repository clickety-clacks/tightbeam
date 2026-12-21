---
name: linear
description: Subscribe to read-only Linear issue changes and new issue comments.
---

# Linear webhooks

Learn the updated sentinels bundle first. A Linear workspace admin must configure
one webhook for Issue and Comment, for one team or all public teams. Route public
HTTPS `/linear` to `127.0.0.1:<port>/linear`; a private tailnet URL cannot receive
Linear deliveries. Tailscale Funnel is one possible route. This watcher never
provisions ingress, reads the Linear API, writes Linear or scans historical issues.

```sh
tightbeam host-env-set --sentinel sentinels/linear LINEAR_WEBHOOK_PORT=<port>
tightbeam host-env-set --sentinel sentinels/linear LINEAR_WEBHOOK_SECRET=<signing-secret>
# Optional: dedicated automation actors only, never a shared human by default.
tightbeam host-env-set --sentinel sentinels/linear LINEAR_IGNORE_ACTOR_IDS=<comma-separated-ids>
tightbeam sentinel enable sentinels/linear
tightbeam sentinel list
tightbeam sentinel events
```

Choose exact team keys, workflow names or stable IDs from Linear. `scope` is the
immutable issue UUID across renames. Names and IDs are scalar strings; unavailable
context is empty. Comments with only issueId still route by scope. Comments do
not carry issue state, project or cycle filters.

```sh
tightbeam sentinel subscribe --event sentinels/linear/issue.created --where team=ENG --where state_type=triage
tightbeam sentinel subscribe --event sentinels/linear/issue.state_changed --where team=ENG --where 'state=In Review'
tightbeam sentinel subscribe --event sentinels/linear/issue.state_changed --where issue=ENG-42 --where state=Done --where state=Canceled --mode once
tightbeam sentinel subscribe --event sentinels/linear/issue.label --where label_id=LABEL_UUID --where action=initial --where action=added
tightbeam sentinel subscribe --event sentinels/linear/comment.profile_link --where profile_url=https://linear.app/acme/profiles/alex
tightbeam sentinel subscribe --event sentinels/linear/comment.created --where scope=ISSUE_UUID
tightbeam sentinel subscriptions
tightbeam sentinel unsubscribe <subscription-id>
```

Different fields are AND; repeated values within a field are OR. Matching is exact
and case-sensitive. Standing is default; only once accepts a fallback. Labels route
only on `issue.label`, not on later state changes. For initial and later ownership,
subscribe to both creation and assignment changes with the same assignee_id.

`comment.profile_link` finds distinct bare or Markdown target URLs of the form
`https://linear.app/<workspace>/profiles/<slug>`, outside inline and fenced code.
It strips query, fragment and trailing slash, preserving path case. Sentence
punctuation is excluded; longer profile subpaths are not profile links. Fenced
code inside block quotes and list items is also excluded. Inline code spans may
cross lines within one paragraph; paragraph breaks and escaped delimiters remain
ordinary text. Plain @names
do not match. A pasted link can match; mentions without profile links can be
missed. This is not a verified recipient list.

Accepted occurrences persist in local `linear.sqlite3` in the sentinel working
directory. Restart resumes them; retries keep the first details and immutable key.
Demand is checked when processing, so a delayed occurrence can reach a newly
created subscription. A successful no-match is terminal. Delivery order is not
guaranteed: check current Linear state before acting. First enable starts empty.
Linear retries failed receipt after one minute, one hour and six hours, then may
disable the webhook. After an outage check its delivery status, re-enable if needed
and reconcile manually. Lost local storage and exhausted retries can leave gaps.

Before writing via another tool, check current state and skip satisfied changes.
Avoid automated replies on broad comment subscriptions. Ignore dedicated actor IDs
(and comment author IDs) when configured; missing actors remain observable.
Deduplication cannot stop a loop of genuinely new comments. The watcher chooses no
agent, creates no assignment and changes no Linear data.
