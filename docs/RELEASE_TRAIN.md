# Release train

This document describes the current release path. `main` is the only
long-lived development branch, and release changes land through reviewed pull
requests to `main`. Each release is cut from a `release-candidate/*` branch
created at a recent `main` commit. The candidate's CI and full tests run on
that branch, so later merges to `main` cannot cancel them. The exact candidate
bytes that soak are the bytes published from it.

The order for each release is: candidate run, full end-to-end run, stage
(before the soak), the user's approval to install, the final soak, then
promotion. Staging publishes the candidate as a GitHub prerelease and under the
npm dist-tag `candidate-<npm-version>`, so the final soak installs it the same
way users do. GitHub and npm `latest` change only at promotion, after a
`healthy` soak of that exact candidate. The publisher also still
accepts a candidate built directly from the `main` tip.

## Customer-boundary checks on the built package

The candidate workflow runs Check A after each native package is built. It
resolves customer-facing command and flag references using that package's CLI
help, installs its neutral identity and learns each shipped bundle in a blank
organization, resolves file and identity references, checks public links without
signing in, and reports internal record identifiers. Each platform's proof job
requires its Check A job to pass. These are release-time checks.

After staging, the release owner runs Check B on each exact staged native
archive on a machine with a signed-in model CLI, alongside the E2E runs and
soak. Staging stays ungated by Check B. Promotion of GitHub/npm latest requires
a clean report for every sealed package. CI has no model credential. Download
the public README at the candidate's source commit and use the staged bytes:

```sh
# Set CUSTOMER_READER_BLANK_TERMS privately to a JSON array of organization-only
# terms. Do not commit those terms or put them in the public report.
python3 scripts/check_customer_reader.py candidate.tgz \
  --readme README.md --output customer-boundary-B.json
```

The default reader is `claude-sonnet-5-6` through Claude's print mode with an
explicit system prompt, empty setting sources, strict MCP configuration, no
tools, no slash commands and no persisted session. Every call runs in a new
empty directory. The reader must first confirm it has no tools and knows none
of the privately supplied terms. The product inputs are only the public
README, the package file list, and one shipped text file at a time. A failed
reader call is reported and retried; two failed attempts leave the report
blocked. Findings contain the file, exact passage and reason.
An inexact quote is retried too. Every rejected-attempt finding remains in
`findings` with `quote_exact: false`, even when a retry returns a valid or clean
response. A successful retry never clears a passage the reader already flagged.
A retained inexact-quote finding can clear through rewriting the passage or a
later complete Check B run that is clean; a clean retry within the same run
cannot erase it.

`--reader-command 'command arguments'` (or `CUSTOMER_READER_COMMAND`) selects
another reader that accepts a prompt on stdin and emits the same JSON. Its
owner must provide the equivalent isolation. Set `--model` to the model it
uses so the report records it. `--source-commit` supplies source identity for
older packages without embedded build metadata. Both scripts also accept an
unpacked directory; its report uses a deterministic file-tree digest. For a
release report, use the original archive so its SHA-256 identifies the exact
bytes being published.

Retain each Check B report with the release-owner evidence. It names
`package_file`, `package_sha256`, `source_commit`, `reader_command`,
`reader_model`, `blankness_passed`, `files_read`, `skipped_files`, `findings`,
`calls`, `errors`, and `clean`. Findings contain `file`, `quote`, `reason`,
`quote_exact` and the matching allowlist approval, if any. An archive report
uses `digest_kind: "archive"`; an unpacked-tree report cannot clear promotion.

Combine the two native reports into one promotion input:

```sh
python3 scripts/verify_customer_reader_report.py combine \
  --tag '<release-tag>' --output customer-reader-report.json \
  customer-boundary-B-linux.json customer-boundary-B-darwin.json
```

The combined JSON has this schema (values below are placeholders):

```json
{
  "tag": "<release-tag>",
  "build": "<build-number>",
  "source_commit": "<source-commit>",
  "packages": [
    {"file": "<sealed-native-package.tgz>", "sha256": "<package-sha256>",
     "report": "<complete Check B report object>"}
  ]
}
```

Pass the JSON itself as the `customer_reader_report` input to the `promote`
dispatch in `publish-release.yml`. If it is too large for an input, put it at a
release-evidence URL and supply `customer_reader_report_url` and
`customer_reader_report_sha256` instead. Do not add the report to the release
assets: those assets must continue to match the sealed payload exactly.

The separate `verify-customer-reader` job uses tooling from main at dispatch
time, so a tooling fix needs no re-stage. It checks the tag/build and source
commit, compares each native archive SHA-256 with both the sealed checksum and
actual payload bytes, and requires Check B's own `clean: true` result.
Check B applies the repository allowlist and computes that result; the publish
gate does not apply the allowlist a second time. An allowlist entry is a
repository change: after adding an approval, build a new candidate package and
run a fresh full Check B with the updated allowlist, then combine its clean
report. The `promote` job depends on this job and the existing
installer verification. Resolve findings before promoting.

Both checks use `packaging/customer-boundary-allowlist.json`, initially empty.
A passage clears only by rewriting it or by an entry the product owner
explicitly approves. Each entry must name `file`, the exact `quote`, `reason`,
and `approved_by`. Neither a
partial quote nor an approval for a different file clears a finding.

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

## Stage the candidate before the soak

After the full end-to-end run passes, manually dispatch
`.github/workflows/publish-release.yml` from `main` with phase `stage` and:

- The successful candidate workflow run ID and exact candidate SHA.
- The release tag, matching the version in `cli/Cargo.toml`.
- `publication_confirmation` set to `stage:<release-tag>:<full-candidate-sha>`,
  plus the publication authority SHA-256 and window approved for staging.

Staging does not use the install-approval or soak inputs and records no
approval or soak claim. Leave them empty, or at their defaults.

The publisher verifies that the selected run completed successfully as a manual
dispatch of the candidate workflow, takes the candidate's ref from that run's
branch (`main` or `release-candidate/*`), and checks the run, ref, source SHA,
proof manifest, and `SHA256SUMS` against it. It downloads both artifacts from
that exact run, verifies the selector-ready stage against the proof, and copies
those package files into the release payload without rebuilding them. The
provenance records the candidate run, candidate workflow, source SHA,
proof-manifest hash, and publication workflow at top level. The assets include
the same native package bytes, candidate manifest, checksums, and provenance,
plus `known-models-v1.json`, the candidate commit's `priv/known-models-v1.json`
byte for byte and listed in `SHA256SUMS`.

Staging creates the release tag and a GitHub prerelease with those assets, and
publishes the sealed npm tarball under the dist-tag `candidate-<npm-version>`
(for example `candidate-0.1.18-build.6000`). npm `latest`, GitHub's latest
release and the Homebrew tap are unchanged. The stage run's sealed payload is
kept for 30 days, so promote within that time or build a new candidate.

## Approve, install, and soak the exact candidate

After the user separately approves installing that exact candidate SHA,
install those bytes and complete the soak on the maintainers' production
deployment. The final soak installs the staged npm candidate:

```sh
npx tightbeam@candidate-<npm-version> --mode full
```

Every candidate or release installation requires the user's exact approval.
Keep the full candidate SHA in the approval and soak records. A `healthy`
outcome applies only to the bytes identified by that SHA. The soak is the
final check; other testing stays in CI and isolated environments.

If the soak fails or finds a defect, do not promote the candidate. See
[Failed soak](#failed-soak) below, then fix the source through a reviewed
change to `main` and build a fresh candidate.

## Fourth release gate: production health

Before promoting a release to latest, record a health check with a `healthy`
result for the exact candidate build running on the maintainers' production
deployment under real load, and close the installed acceptance for that build.
Do not promote until the check is recorded and the acceptance is closed.

This gate applies to promoting a release, not to staging a candidate as a
prerelease or installing it for testing. The separate exact-install approval
still applies.

## Promote the same bytes

After a `healthy` soak, use the stage run's sealed formula for the separately
authorized Homebrew tap update and record the exact tap `main` commit. Do not
update the tap before the soak passes: the tap has no candidate channel.
The tap is shared with other products, so their formula commits may land on
tap `main` after stage. Promotion accepts them as long as none of them changes
`Formula/tightbeam.rb` and the tap commit itself changes only that file.

Then dispatch `.github/workflows/publish-release.yml` from `main` with phase
`promote` and:

- The same candidate run ID, candidate SHA and release tag.
- The successful stage run ID as `prepared_run_id`, and the tap commit.
- The candidate SHA that received separate install approval.
- `healthy` as the soak outcome and the exact soaked SHA.
- `publication_confirmation` set to
  `promote:<release-tag>:<full-candidate-sha>:<stage-run-id>:<tap-commit>`,
  plus the publication authority SHA-256 and window approved for promotion.

Promotion refuses unless the approval SHA and soaked SHA equal the candidate
SHA and the soak outcome is `healthy`. It verifies the staged GitHub
prerelease, the npm candidate and the tap against the sealed stage payload,
runs setup through the published npm and Homebrew commands, then makes the same
GitHub release full and latest and moves npm `latest` to the same version.
Nothing is rebuilt. The promotion receipt records the approval and soak.

The web server copies the latest release's `known-models-v1.json` to
`https://tightbeam.ing/known-models/v1.json` every 5 minutes
(`packaging/known-models-site-pull`). After promotion, the
`known-models-site-check` job waits up to 15 minutes for that URL to serve the
released bytes. It publishes nothing; if it goes red, the release stands and
the web server's pull needs a look.

A candidate that predates install channels (no
`packaging/prepare-install-channels.mjs`) has no stage: it is published
straight to latest, so its dispatch still needs the install-approval SHA,
`healthy` soak outcome and soaked SHA, and its provenance records them.

Use an unused tag exactly in the form
`v<major>.<minor>.<patch>+<build>`. Its version must match
`cli/Cargo.toml`; <build> is `git rev-list --count <candidate-sha>`. The tag
must point to the exact selected candidate: the head of its
`release-candidate/*` branch, or a commit in `main` history for a `main`
candidate. The publisher validates these
conditions and creates the release tag and GitHub Release together at staging. Do not
create the tag separately. Never update, delete, or reuse a release tag.

## Failed soak

A candidate whose soak fails is never promoted, and the tap is never updated
for it. Its GitHub prerelease and npm candidate tag are already public, so
withdraw them by hand:

- Keep the GitHub prerelease, and put a do-not-install warning at the top of
  its notes naming the failure and the safe release to use instead:
  `gh release edit <release-tag> --notes-file <notes-with-warning>`.
- Remove the npm candidate tag so `npx tightbeam@candidate-<npm-version>` stops
  resolving: `npm dist-tag rm tightbeam candidate-<npm-version>`.
- Optionally deprecate the exact version, which warns anyone who installs it
  by version: `npm deprecate tightbeam@<npm-version> "Do not install: <reason>"`.

Do not unpublish the npm version or delete the tag or release. After a source
fix, prepare a new candidate from the new `main` tip and repeat the
exact-commit checks, end-to-end run, stage, separate install approval, and
soak.

## Failed and defective releases

Retain a broken published release in the release list. Put a do-not-install warning at the top
of its notes naming the failure and safe replacement, and mark it prerelease
so it cannot be latest. Delete a release only for a leaked secret or a legal
problem. For a source rollback, use a reviewed revert on `main` and cut a new
release from a fresh candidate. Never move an earlier tag backward.
