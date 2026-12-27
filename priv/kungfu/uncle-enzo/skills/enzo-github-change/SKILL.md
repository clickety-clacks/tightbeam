---
name: enzo-github-change
description: Prepare a GitHub change or backport against the work item’s elected target.
---

Identify the base repository and full ref on the linked work. Identify the separately writable head repository and ref before making a change. A fork is a head location. The PR still belongs to the base repository.

Open or update a PR when the repository uses one. Record its canonical URL and the verified head OID. For a backport, link the source change to a distinct target and track its PR and evidence independently. Follow the repository's elected procedure for conflict resolution or direct push.

For linked issue work, read `uncle-enzo/github-issue` on the work item. When the repository authorizes comment updates and the PR is known, add one comment with its public link. Include a hidden marker `<!-- uncle-enzo:github-issue:<numeric-id> -->` using the GitHub issue ID. Page through the issue comments to find the marker on the delivery comment before posting or retrying after an uncertain write. Edit the existing marked comment if the link changed. Record its permalink as `uncle-enzo/github-evidence`, keeping existing evidence entries. Report a blocked write separately and resume from the recorded links when access permits.

Use `tightbeam memento-set --record work_item:<id> --name uncle-enzo/github-pr --value <PR-URL>` and the equivalent `assignment:<id>` records for both author and coordination assignments. Repeated `--value` supplies the full intended set; preserve existing links. Record `uncle-enzo/github-target` as compact sorted JSON, for example `{"ref":"refs/heads/main","repo":"github.com/example/widget"}` on the work and any assignment covered by the elected exact-revision rule. On each author `progress`, attach `--memento uncle-enzo/github-revision=<canonical-commit-URL>` and `--memento uncle-enzo/github-evidence=<URL-or-artifact-ID>`. Report what changed, remaining findings and test evidence. If the owner has not learned the PR URL, wake it with that report and exact head.

For a repair wake, read the original work, attests and current PR before editing. Reconcile the named objection, check attempt or conflict against the current head and earlier repairs. Read discussion replies: an outdated line can retain an unresolved concern. A dismissed request or resolved thread may remove work. A failed attempt overtaken by success needs no repair. Distinguish code defects, infrastructure trouble and optional checks. Follow the repository's conflict procedure; a branch merely behind its target can still merge cleanly. Take genuine changes to the request to the owner, with the source and trade-off.

Keep the assignment open for repairs when required by its brief. After a revised commit, record exact-head progress, including remaining points and what earlier review covered. The delivery owner arranges fresh separate review and updates a review already underway if the head moves again. Never describe an old-head judgment as review of the replacement.
