---
name: enzo-github-release
description: Read tag and publication evidence and perform assigned release actions.
---

Resolve the exact tag object and peeled commit. Check the candidate evidence and release readiness for the elected source. A tag observation establishes where a tag resolved. A corresponding release observation establishes publication, including whether it is a prerelease. Record both when the workflow uses both. Invoke a publishing action only within the delegated release authority.

For shared releases, record the elected tag and publication evidence on each linked work item and wake its delivery owner when the tag is known. The delivery owner verifies that the tagged commit includes the recorded merge or equivalent backport and records how, along with the release URL, version and prerelease status. If inclusion is unclear, leave the publication link pending.

When the repository authorizes issue updates, add the verified version and public release link to the same marked comment that links the PR. Find the comment by its stored permalink or the stable marker described in `enzo-github-change`. After an uncertain write, read the comment before retrying. Preserve the PR link and record the comment permalink in the work item's evidence. Report comment write failures separately and resume from saved evidence. Issue closure follows the repository's policy.
