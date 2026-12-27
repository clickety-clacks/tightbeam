# GitHub intake

Start from the assigned outcome and the repository's existing procedures. Record the intended destination and identify missing repository access or decisions before the action that needs them. A branch, review or release choice belongs to the linked work and the organization electing it.

To start work from GitHub, configure the repository's chosen intake label and executive as described in `setup.md`. The executive subscribes before the first read.

```sh
tightbeam sentinel subscribe --event uncle-enzo/github-watch/issue.changed \
  --where repo=github.com/example/widget --where label=ready --mode standing
```

Use the `enzo-github-intake` skill for the first scan and recovery. The label selects an issue once. Future edits, comments, and reopens follow its linked work item and current delivery owner, including after label removal. The repository's branch, review, release and issue comment policies govern the linked work.
