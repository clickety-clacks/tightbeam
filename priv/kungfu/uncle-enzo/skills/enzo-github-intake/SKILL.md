---
name: enzo-github-intake
description: Route selected GitHub issues to one Tightbeam work item and deliver follow-ups to its current owner.
---

## Subscribe and catch up

Read the repository's elected intake label, owning user, and issue comment policy. Run routing through the designated executive so that one session processes changes in order. Other sessions may observe the same facts.

```sh
tightbeam sentinel subscribe --event uncle-enzo/github-watch/issue.changed \
  --where repo=github.com/example/widget --where label=ready --mode standing
```

Subscribe before reading. Take the repository issue-event position, page through open issues with the label, then read events since that position to pick up intervening selections. Exclude pull requests. A label starts tracking. Removing it leaves the work item linked. Look for label events even when the label has since been removed or the issue has closed.

A fresh `selected` observation includes `lastReopenId` and `commentRevisions` for history before selection. Use those values as the baseline for the first brief. Re-read the issue and compare current comment revisions against the baseline so questions added or edited since selection reach the owner. An offline label event sets the selection boundary when available. For already linked work, use the stored routed snapshot to reconcile after a restart or executive transfer.

On a new executive, a missed turn, or watcher downtime, reconcile directly with GitHub. Use the last complete repository event position where available and page through current selections. Recover linked issues from `execution-map --origin all` and `work-item-get` under the same owning user, including closed items. Page through the issue timeline and comments, and compare them and the current issue with the last routed snapshot. Old facts can predate the subscription. GitHub can only return the history it still retains.

## Create, read and hand off

1. Read the current issue from GitHub. Use its numeric REST issue ID and canonical HTTPS issue URL, with the same owning user through transfers. Run the keyed create as that user's executive session for each selection, recovery, or follow-up. The gateway takes the owning user from the calling session.

   ```sh
   tightbeam work-item-create \
     --key "enzo:github.com:issue:$issue_id" --title "$repo#$number $title" \
     --memento "uncle-enzo/github-issue=$issue_link"
   ```

   Set `issue_link` to compact JSON such as `{"id":12345,"url":"https://github.com/<owner>/<repository>/issues/<number>"}`. Read the returned item using `work-item-get`. Initialize its body with `work-item-update <id> --body <text>` only if missing, before handoff. Preserve the original request and constraints in the reporter's words. For a long original, record the full text using `artifact-record` and reference it in the body. Keep that original and local decisions when applying later changes.

2. For open work without a delivery owner, choose a deliverator and use `work-item-handoff --work-item <id> --delivery-owner <session> --brief <text>`. Include the original ask, repository procedures and comment authority, and any pending changes or questions. For an item reopened without an open owner assignment, hand it back to the current owner or an available replacement. After an uncertain handoff, read the owner and open assignments before retrying. An owner with its open coordination assignment establishes that handoff committed. A transfer can already have selected a different owner by the time you read the item.

3. For a changed request or question, read `deliveryOwnerSessionKey` immediately before sending. Use `tightbeam wake --session <owner> --key <key> --prompt <text>` without an assignment argument. The key includes the work item ID, change identity and recipient. Include the work ID, what changed and source links. If several comment revisions arrived, include each new or edited question. The recipient rechecks ownership and forwards outstanding changes to the current owner with a keyed wake if it has moved. While work is open, the owner records material changes as progress on the coordination assignment and carries accepted corrections into the work and brief. Use the ordinary decision path for unresolved product choices.

4. After the handoff or update is queued, set `uncle-enzo/github-issue-routed` on `work_item:<id>` using `memento-set`. Save the digest of the exact title, body, state and sorted comment IDs and revisions sent, and the latest reopen event ID handled by that routing. On initial handoff, read the timeline and baseline the latest reopen already reflected in the brief. Retain comment IDs and revisions as evidence when needed to distinguish later questions. Exclude the owner’s marked link comment. Skip an unchanged snapshot. Read current GitHub state and the stored snapshot on each wake so a stale event cannot roll back a newer brief. On retry, keep the same change identity and recipient for any already queued update to that recipient. Read the assignment result to establish what was done with the update.

## Handle reopening and closure

Compare the reopen event ID to the stored ID and check that the issue is currently open. If the work is open, route the update. If the work closed as completed and the repository timeline establishes that GitHub reopened the issue after that completion, run `work-item-reopen <id>` and hand off on that same item. Previous assignments stay closed. A restart between reopening and handoff must finish the handoff rather than create a second item. Repeated labels, stale reopens, and ordinary comments leave completed work closed. Send questions to the current owner even on closed work. If that owner has retired, route the question to its successor. Bring shelved, canceled, superseded or failed work to the executive for disposition on the same record. A GitHub close alone establishes no release.

The deliverator tracks PR, merge and publication evidence on the linked work and follows the elected repository policy for issue comments. See `enzo-github-change`, `enzo-github-integrate` and `enzo-github-release`.
