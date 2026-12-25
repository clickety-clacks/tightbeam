# Release train

This document describes the current release path. `main` is the only
long-lived development branch, and release changes land through reviewed pull
requests to `main`. Each release is cut from a `release-candidate/*` branch
created at a recent `main` commit. The candidate's CI and full tests run on
that branch, so later merges to `main` cannot cancel them. The exact candidate
bytes that soak are the bytes published from it. The publisher also still
accepts a candidate built directly from the `main` tip.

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

1. Select a recent reviewed `main` commit and record its full 40-character
   SHA. Create a release branch at it, named
   `release-candidate/<version>-<short-sha>`, for example
   `git push origin <sha>:refs/heads/release-candidate/0.1.18-1a2b3c4d`.
   Push nothing more to that branch after its candidate run starts: the
   publisher accepts a branch candidate only while it is still the exact head
   of its branch.
2. Manually dispatch `.github/workflows/release-candidate.yml` from that
   branch, using `candidate_branch=<the branch name>` and the branch head SHA.
   A branch candidate always runs the full tests; the `ci` and `targeted` test
   modes apply only to `main` candidates. A push to the branch also starts a
   run, but only a manual run from the branch stages a candidate that can be
   installed and published. The full macOS test runs on the hosted
   `macos-latest` runner by default. Set `darwin_test_runner` to
   `self-hosted-tb-macos` to run it on the self-hosted `tb-macos` runner
   instead; the workflow accepts that choice only for a manual run from the
   exact candidate branch head, or of `main` dispatched from this repository's
   `main`, and fails otherwise.

   To build a candidate from `main` instead, dispatch the workflow on `main`
   with `candidate_branch=main`. Its `test_mode` defaults to `ci`, which
   reuses the green `main` CI for the exact source commit and does not rerun
   the tests: give a SHA in `main` history whose CI passed, or omit it and the
   workflow selects a green commit from the dispatched revision's `main`
   history. `test_mode=full` runs the full tests on the exact dispatched
   `main` revision, and `test_mode=targeted` reruns only the named Linux
   tests.
3. The workflow checks the candidate's source: a branch candidate must be the
   head of its branch, and a `main` candidate must be in `main` history. It
   then tests that source as its test mode says: `full` (every branch
   candidate) runs the full Linux release test gate, `ci` uses the verified
   green `main` CI, and `targeted` runs only the named Linux tests and skips
   Darwin tests. It builds the Linux package, verifies its evidence, and
   uploads `release-candidate-proof-<sha>-linux-x86_64` with the
   canonical manifest, `SHA256SUMS`, package and supporting build evidence.
   For the first install, use
   `release-candidate-stage-<sha>-linux-x86_64` after the Linux test, package,
   proof and installer setup jobs pass; they do not wait for Darwin.
   The stage contains selector-ready package
   names and the identical package bytes, candidate manifest,
   `release-provenance.json`, and `SHA256SUMS`. The candidate provenance has a
   top-level `workflow` URL and binds the candidate run, workflow SHA, source
   commit, planned release tag and proof-manifest hash. The macOS test,
   package and proof jobs run independently when a runner is available.
   Each installer setup job, `installer-setup` on the Linux stage and
   `installer-setup-darwin` on the macOS stage, runs a real
   `setup --mode quick --yes` through the staged npx package and then the
   staged Homebrew formula on a disposable hosted runner, with Pi and a local
   fake model. The npx setup is first interrupted, as Ctrl-C would, once it
   has recorded Main, and checked to have stopped partway; the same command
   run again must finish and keep that pairing and Main, with no second
   pairing or Main. For each, it checks that the user services run, Main exists,
   the Chat link setup prints opens, and Main answers a first message sent
   through Chat. It then runs setup again in a terminal with the real Claude
   and Codex CLIs and no credentials, presses Ctrl-C at each provider's
   sign-in as a terminal does, and checks that setup skips that provider,
   keeps the terminal and carries on to its end: the first setup already
   sent the Tour Guide's welcome, so it prints its closing line and returns. It removes
   the install before the next.

   The same jobs then install the published release from npm and from the
   Homebrew tap, talk to Main in Chat, and upgrade to the staged candidate
   with the one command a user runs, with nobody to answer a question. After
   each upgrade the new build must run with the same messages and sign-in, and
   Main must answer in Chat. Two packages made from the candidate, with later
   build numbers, follow it. The first does not start and overwrites the
   database, and the candidate must come back with its data. The second must
   install, and older releases must be gone. The npx journey runs in quick mode,
   where Main starts the last upgrade itself, and in full mode, where the last
   upgrade is killed partway and the same command finishes it. On Linux, full
   mode also keeps the unit file and an administrator's drop-in for it. In the Homebrew
   journey, `brew upgrade` alone must install both later packages, and no
   service or link may name a versioned Homebrew directory. Publication accepts
   only a successful candidate run, so both platforms' setup results are known
   before a release is published.
   Once both platforms pass, the unsuffixed `release-candidate-proof-<sha>`
   and `release-candidate-stage-<sha>` artifacts contain both platforms for
   later publication.
4. Treat the candidate as unpublished. The tag in candidate provenance is
   metadata for the later publication step; this workflow creates no Git tag
   or GitHub Release.

The publisher accepts a successful manual candidate run from `main` or from a
`release-candidate/*` branch, and takes the candidate's ref from that run. For
a `main` candidate, staging and publication check that the exact selected
candidate is still in the fetched canonical `main` history; new commits on
`main` can land while it is tested and soaked. A `release-candidate/*`
candidate must still be the exact head of its branch, its workflow SHA must
equal its source SHA, and its embedded provenance must name the same protected
base as its proof. Either way, the published packages are the exact candidate
bytes.

A failed check does not produce an eligible candidate. Fix the source through
a reviewed change to `main`, then dispatch a new candidate for the new exact
SHA. Never repair or reuse a failed candidate run.

The harness freshness check is one of these checks. The candidate fails when a
gated harness pin (Claude, Codex, Pi or Cursor) is behind its newest upstream
release, or when the check cannot read an upstream feed to tell. Antigravity
publishes no version feed, so its pin is hand-curated and not gated. Refresh a
stale pin through a reviewed change to `main` and cut again.

## Run the full e2e suite on the candidate

After `release-candidate.yml` succeeds, and before the install description for
that candidate goes to the user, dispatch the end-to-end harness against the
candidate's exact bytes:

```sh
gh workflow run e2e.yml -f package=candidate:<candidate-run-id> -f select=full
```

It runs separately from the candidate build, so a provider outage during a
journey cannot fail the candidate run. It runs the harness from the
candidate's own commit, so checks added to `main` after the cut do not judge it. [E2E.md](E2E.md) describes the result.
The dispatcher records the outcome as a Tightbeam fact,
`tightbeam-e2e-full-passed` when every platform's `e2e-result.json` says
`passed`, otherwise `tightbeam-e2e-full-failed`, scoped to the candidate's
Linux tgz sha256, with the e2e run ID, the candidate commit and a link to the
summary. A candidate whose full e2e run did not pass (`failed`, `incomplete`
or `nothing_run`) does not go to the user for install approval; fix the
source or the test host and run it again, or build a new candidate. A real
leg reported "not run" because its harness has no working test credential,
and the "Needs a real signed-in Pi/Cursor test" banner, do not stop a pass;
whoever records the result sends the banner to the release owner and the
product's executive.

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
dispatch of the candidate workflow, takes the candidate's ref from that run's
branch (`main` or `release-candidate/*`), and checks the run, ref, source SHA,
proof manifest, and `SHA256SUMS` against it. It downloads both artifacts from that exact run, verifies the
selector-ready stage against the proof, and copies those package files into the
release payload without rebuilding them. It rechecks the payload before
creating the GitHub Release. The provenance records the candidate run,
candidate workflow, source SHA, proof-manifest hash, approval SHA, `healthy`
soak, and publication workflow at top level. The published assets include the
same native package bytes, candidate manifest, checksums, and provenance, plus
`known-models-v1.json`, the candidate commit's `priv/known-models-v1.json`
byte for byte and listed in `SHA256SUMS`. The web server copies the latest
release's `known-models-v1.json` to `https://tightbeam.ing/known-models/v1.json`
every 5 minutes (`packaging/known-models-site-pull`). After the release is
published, the `known-models-site-check` job waits up to 15 minutes for that URL
to serve the released bytes. It publishes nothing; if it goes red, the release
stands and the web server's pull needs a look.

Use an unused tag exactly in the form
`v<major>.<minor>.<patch>+<build>`. Its version must match
`cli/Cargo.toml`; <build> is `git rev-list --count <candidate-sha>`. The tag
must point to the exact selected candidate: the head of its
`release-candidate/*` branch, or a commit in `main` history for a `main`
candidate. The publisher validates these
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
