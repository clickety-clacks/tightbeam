---
name: enzo-github-change
description: Prepare a GitHub change or backport against the work item’s elected target.
---

Identify the base repository and full ref on the linked work. Identify the separately writable head repository and ref before making a change. A fork is a head location. The PR still belongs to the base repository.

Open or update a PR when the repository uses one. Record its canonical URL and the verified head OID. For a backport, link the source change to a distinct target and track its PR and evidence independently. Follow the repository's elected procedure for conflict resolution or direct push.

For linked issue work, read `uncle-enzo/github-issue` on the work item. When the repository authorizes comment updates and the PR is known, add one comment with its public link. Include a hidden marker `<!-- uncle-enzo:github-issue:<numeric-id> -->` using the GitHub issue ID. Page through the issue comments to find the marker on the delivery comment before posting or retrying after an uncertain write. Edit the existing marked comment if the link changed. Record its permalink as `uncle-enzo/github-evidence`, keeping existing evidence entries. Report a blocked write separately and resume from the recorded links when access permits.
