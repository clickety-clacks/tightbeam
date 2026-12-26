# Tightbeam installer

Run `npx tightbeam --mode quick` to install and run setup on Apple Silicon
macOS or x86-64 Linux. The installer requires Node.js 24 or newer and tar.
Other arguments are passed through to `tightbeam setup`.

Run `npx tightbeam@latest` to upgrade an installation made by setup. It keeps
your data, asks no setup questions and puts the previous version back if the
new one does not start. `tightbeam upgrade` does the same. See the
[upgrade guide](https://github.com/clickety-clacks/tightbeam/blob/main/docs/UPGRADE.md).

npm's `latest` tag selects the newest published installer. Each installer
downloads the exact GitHub release it was built for, verifies the archive
against that release's `SHA256SUMS`, and keeps the verified payload under
`~/.local/share/tightbeam-install`. An upgrade removes payloads older than the
previous release. The installer prints the executable's path.

GitHub release tags use the form `vX.Y.Z+BUILD`. To select an exact release, run
`npx tightbeam@X.Y.Z-build.BUILD`. In a project with a local Tightbeam dependency,
use `npx tightbeam@latest` to explicitly select npm's latest tag.

## Release publication

Candidate workflows render and dry-run the npm package. Before the final
release soak, **publish-release.yml** stages the exact GitHub assets as a public
prerelease and publishes the sealed npm tarball under the per-release dist-tag
`candidate-<npm-version>`, which the soak installs with
`npx tightbeam@candidate-<npm-version> --mode full`. Staging needs no
install-approval or soak inputs. npm writes use the source repository's **NPM_TOKEN** Actions secret.
For an approved stage dispatch, set `publication_confirmation` to
`stage:<release-tag>:<full-candidate-sha>`.

After a healthy soak, use the successful stage run's sealed formula for the
separately authorized tap update. Record the exact tap main commit. The new formula and exact npm
version are publicly installable at this point. GitHub and npm `latest` still
refer to their previous releases.

Dispatch the promotion phase with the successful stage run ID and tap
commit, the install-approval SHA, `healthy` soak outcome and soaked SHA, and
set `publication_confirmation` to
`promote:<release-tag>:<full-candidate-sha>:<stage-run-id>:<tap-commit>`.
These confirmations bind the requested inputs to each phase. Follow the
release approval process before dispatch. For each phase provide the SHA-256
of its separately approved release receipt and the approved UTC epoch window
in `START:EXPIRY` form. Retries use the same approval and stop after expiry.
The promotion phase refuses unless the approval and soak name the exact
candidate SHA and the soak is healthy. It verifies both
public installers against the exact candidate,
promotes the same GitHub release, and then advances npm `latest`. Keep the
original stage and verification receipts. Within their 30-day retention
window, rerun failed jobs to resume. A retry verifies any state already
published and refuses mismatched bytes, unexpected tap state or a different
latest release. Keep partial or mismatched releases in place for review.
