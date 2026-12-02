# Release train

This document describes the current release path. `main` is the only
long-lived development branch. Release changes land through reviewed pull
requests to `main`, and each release candidate is built from the exact current
`main` commit.

## Prepare the release commit

Set the release version in `cli/Cargo.toml` as part of the reviewed source
change. In that change, re-check each external-agent skill shipped by
`tightbeam skill install` (listed in `cli/src/skills.rs`) against the updated
`tightbeam --help` output and update its `Written for Tightbeam <version>.` line.
Pull request CI runs `scripts/verify_external_skills.py`; the existing push
checks for `0.1.*` branches remain for compatibility.

## Pass the pre-candidate gates

Before building any release candidate, all three gates must pass:

1. **Release parity:** Every change shipped in every earlier release must be on
   `main`, or be accounted for by a recorded equivalent implementation or an
   intentional removal explicitly ruled by the product owner. Any missing
   feature blocks the candidate. Listing it under **Breaking changes** does
   not satisfy this gate.
2. **Upgrade:** The proposed release commit must boot and migrate cleanly from a
   database shaped like the previous release's. Run this on an isolated host
   and database; never use the live installation.
3. **Pull-request suites:** The `ci` workflow reports `linux` and `macos` for
   the exact PR head. Linux always runs the full `scripts/verify_mix.sh` and
   `cargo test` suites after building the source CLI. The `macos` check runs
   native ARM64 smoke for application boot, containment, CLI diagnostics and
   process-group behavior. It can be skipped only when the scope job verifies
   that the complete change set is limited to explicitly inert files. An
   unknown or incomplete change set runs smoke. Check both contexts before
   building a candidate and do not merge a red check. Main checks report
   results without GitHub enforcement. Merge-group heads, legacy release
   pushes and normal manual suite dispatches retain both full platform suites.
   The release candidate separately requires both full suites and both
   native package proofs from its exact source SHA.

Do not build a release candidate until all three gates hold.

## Build the final unpublished candidate

1. Select the reviewed commit at the current `main` tip and record its full
   40-character SHA.
2. Manually dispatch `.github/workflows/release-candidate.yml` on `main`, using
   `candidate_branch=main` and that exact SHA. The full macOS test runs on the
   hosted `macos-latest` runner by default. Set `darwin_test_runner` to
   `self-hosted-tb-macos` to run it on the self-hosted `tb-macos` runner
   instead; the workflow accepts that choice only for a manual run of `main`
   dispatched from this repository's `main`, and fails otherwise.
3. The workflow checks that the dispatched SHA is the current `main` tip, runs
   the full Linux and macOS release test gates, builds both native packages,
   verifies the candidate evidence, and uploads the proof artifact
   `release-candidate-proof-<sha>`. It contains the canonical manifest,
   `SHA256SUMS`, raw package files and supporting build evidence. For `main`,
   it also uploads `release-candidate-stage-<sha>` with selector-ready package
   names and the identical package bytes, candidate manifest,
   `release-provenance.json`, and `SHA256SUMS`. The candidate provenance has a
   top-level `workflow` URL and binds the candidate run, workflow SHA, source
   commit, planned release tag and proof-manifest hash.
4. Treat the candidate as unpublished. The tag in candidate provenance is
   metadata for the later publication step; this workflow creates no Git tag
   or GitHub Release.

The publisher accepts only a successful manual candidate run from `main`.
Legacy candidate-branch runs are not eligible for publication. Staging and
publication check that the exact selected candidate is still in the fetched
canonical `main` history. New commits on `main` can land while it is tested and
soaked.

A failed check does not produce an eligible candidate. Fix the source through
a reviewed change to `main`, then dispatch a new candidate for the new exact
SHA. Never repair or reuse a failed candidate run.

## Approve, install, and soak the exact candidate

After the user separately approves installing that exact candidate SHA,
install those bytes and complete the soak on the maintainers' production
deployment. Every candidate or release installation requires the user's exact
approval. Keep the full candidate SHA in the approval and soak records. A
`healthy` outcome applies only to the bytes identified by that SHA. The soak
is the final check; other testing stays in CI and isolated environments.

If the soak fails or finds a defect, do not publish the candidate. Fix the
source through a reviewed change to `main` and build a fresh candidate. The
failed candidate remains unpublished.

## Fourth release gate: production health

Before publishing or promoting a release, record a health check with a
`healthy` result for the exact candidate build running on the maintainers'
production deployment under real load, and close the installed acceptance for
that build. Do not publish or promote until the check is recorded and the
acceptance is closed.

This gate applies to publishing or promoting a release, not installing an
unpublished candidate for testing. The separate exact-install approval still
applies.

## Publish the same bytes

After a `healthy` soak, manually dispatch `.github/workflows/publish-release.yml`
from `main` with these values:

- The successful candidate workflow run ID and exact candidate SHA.
- The release tag, matching the version in `cli/Cargo.toml`.
- The candidate SHA that received separate install approval.
- `healthy` as the soak outcome and the exact soaked SHA.

The publisher requires the approval SHA and soaked SHA to equal the candidate
SHA. It verifies that the selected run completed successfully as a manual
dispatch from `main`, and checks the run, source SHA, proof manifest, and
`SHA256SUMS`. It downloads both artifacts from that exact run, verifies the
selector-ready stage against the proof, and copies those package files into the
release payload without rebuilding them. It rechecks the payload before
creating the GitHub Release. The provenance records the candidate run,
candidate workflow, source SHA, proof-manifest hash, approval SHA, `healthy`
soak, and publication workflow at top level. The published assets include the
same native package bytes, candidate manifest, checksums, and provenance.

Use an unused tag exactly in the form
`v<major>.<minor>.<patch>+<build>`. Its version must match
`cli/Cargo.toml`; <build> is `git rev-list --count <candidate-sha>`. The tag
must point to the exact selected candidate in `main` history. The publisher validates these
conditions and creates the release tag and GitHub Release together. Do not
create the tag separately. Never update, delete, or reuse a release tag.

## Failed and defective releases

A failed candidate or unhealthy soak is never published. After a source fix,
prepare a new candidate from the new `main` tip and repeat the exact-commit
checks, separate install approval, and soak.

Retain a broken published release in the release list. Put a do-not-install warning at the top
of its notes naming the failure and safe replacement, and mark it prerelease
so it cannot be latest. Delete a release only for a leaked secret or a legal
problem. For a source rollback, use a reviewed revert on `main` and cut a new
release from a fresh candidate. Never move an earlier tag backward.

## One-off Linux-only candidate

For an urgent Linux-only build, push the reviewed commit to a dedicated
`release-candidate/linux-only/<name>` branch. Pushes to that namespace do not
start the workflow. Then manually dispatch `.github/workflows/release-candidate.yml`
from that same branch with `candidate_branch` set to the branch, `candidate_sha`
set to its exact head, and `linux_only` checked. The workflow refuses
`linux_only` for any other repository, event, ref or SHA, and refuses the
namespace without `linux_only`. `linux_only` cannot be combined with a
`darwin_test_runner` other than `hosted`.

The run tests and packages Linux only, smoke-tests the exact Linux package on a
fresh Ubuntu 24.04 runner, and checks that the bundled `crypto.so` requires no
OpenSSL symbol version newer than 3.0.x, recording the linked `libcrypto`. It
uploads `linux-only-candidate-proof-<sha>` with `releasable: false`. It never
creates `release-candidate-proof-<sha>` or `release-candidate-stage-<sha>`, so
`publish-release` cannot select it.

