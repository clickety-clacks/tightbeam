---
name: enzo-github-release
description: Read tag and publication evidence and perform assigned release actions.
---

Resolve the exact tag object and peeled commit. Check the candidate evidence and release readiness for the elected source. A tag observation establishes where a tag resolved. A corresponding release observation establishes publication, including whether it is a prerelease. Record both when the workflow uses both. Invoke a publishing action only within the delegated release authority.

For shared releases, record the elected tag and publication evidence on each linked work item and wake its delivery owner when the tag is known. The delivery owner verifies that the tagged commit includes the recorded merge or equivalent backport and records how, along with the release URL, version and prerelease status. If inclusion is unclear, leave the publication link pending.

When the repository authorizes issue updates, add the verified version and public release link to the same marked comment that links the PR. Find the comment by its stored permalink or the stable marker described in `enzo-github-change`. After an uncertain write, read the comment before retrying. Preserve the PR link and record the comment permalink in the work item's evidence. Report comment write failures separately and resume from saved evidence. Issue closure follows the repository's policy.

## Follow a requested fix after publication

Keep the symptom, affected population or route, existing check, comparison rule
and baseline on the original work item. Record the old build, target, browser,
check and actual result with `artifact-record --kind data --work-item …`.
Link that baseline artifact to the exact published tag, peeled source commit
and target in a `progress` attest on the open delivery assignment. Use that
attest ID as this observation’s follow-up ID. Requests sharing a release keep
their own evidence and answers.

Use `uncle-enzo/build-watch/build.observed` and the compact scope described in
`setup.md`: `[product,route,tag,sourceCommit,followUpProgressId]`.
Reuse it on retry; a later check after rollback gets a fresh progress record.
The route names a configured running-version endpoint, not a release page.

1. Register the wait before reading the service:
   `tightbeam wake --session <owner> --assignment <delivery> --key <wait-key> --when-fact uncle-enzo/build-watch/build.observed --when-scope '<compact scope>' --fallback-after 3h --wait-reason "Waiting for the selected build on the affected route" --prompt "<re-read work and route; dispatch the agreed check for the exact build>"`.
   This creates watcher demand. Do not add `sentinel subscribe`.
2. Read the configured endpoint immediately. If the exact build already serves,
   proceed and request withdrawal of the pending wake with `cancel-wake <wakeId>`.
   Read its result: an already fired wake cannot be recalled. Re-read work on
   delivery so overlapping paths do not repeat the check.
3. On a fact wake, read `fact-get --kind uncle-enzo/build-watch/build.observed --scope '<compact scope>'`
   and recheck the service; an earlier observation may no longer describe it.
   A fallback also calls for a fresh read. If rollout is pending, renew with a
   new wake key and read the route again. If the selected build was skipped,
   replaced or cannot be established, document insufficient evidence. Never
   silently substitute the latest release.
4. Dispatch an existing generic verifier using
   `dispatch --key <stable-observation-check-key> --effect-kind evidence --work-item <original> --parent-assignment <delivery> --to <verifier> --subject "<symptom check>" --brief "<check, target, exact release, baseline and comparison rule>"`.
   Reuse the dispatch key for retries of this observation.
5. The verifier records measurements with
   `artifact-record --kind report --work-item <original> --produced-by-assignment <evidence> --title "<check result>" --path <report>`.
   Report target, expected and observed builds, observation times, actual coverage,
   before/after values, check source, result and missing evidence. File
   `attest <evidence> --kind verdict --verdict <result> --note "<finding>" --memento uncle-enzo/github-evidence=<report ID>`,
   then a separate completion attest. Completion closes the check; the verdict
   answers whether the symptom recovered. The default completion notice wakes
   the accountable owner.
6. Read `attests <evidence>` and `artifact-content-fetch <report ID>`, then record
   the next action as progress on the delivery assignment. Retain the request
   when recovery is not established. Give the current repair owner the exact
   failed step, build and report: wake an existing open repair assignment, or
   dispatch a repair assignment when repair is already authorized.

Use these verdicts on the evidence assignment:

| Verdict | Meaning and owner action |
| --- | --- |
| `recovered` | The old build reproduced the symptom and the same check passes on the target build. Credit only the tested population; finish only if it covers the agreed request. |
| `still-present` | The symptom occurs on the target build. Include partial improvement and affected groups in the repair handoff. |
| `insufficient-evidence` | The comparison cannot answer the request. Name the missing observation and who can obtain it; keep the request open, wait if evidence will arrive later, and repeat the check. An old build that never reproduced the symptom and a passing new build do not establish recovery. |

For timing regressions, use the agreed request type and comparable measurement
windows. Separate old-build and new-build requests; a mixed average cannot
establish recovery. Report a partial rollout’s tested group and leave wider
recovery open. Improvement alone does not establish causation.

### Chat: scroll stays above Latest

Use a designated long, quiet test conversation in a separate test organization
on the affected Chat service. Scrolling can advance read position. Use the same
standalone web route, browser and viewport for baseline and target measurements.
Do not run the full test driver against the deployment: it starts a scratch
system and posts messages. Reuse only the gesture and measurement from
[the released scroll check](https://github.com/clickety-clacks/tightbeam-chat/blob/956c0fdf944b1a73388f70e148a1cb86e8d85da1/scripts/compat/scroll.mjs#L146-L195).

Read the server identity before and after the gesture at the configured
`GET /__chat/version` endpoint (`product=tightbeam-chat`, `tag`,
`sourceCommit`). Compare the page’s loaded script with the published package’s
browser asset to detect an old tab. From rest at the bottom, scroll up 15 wheel
steps of 10 pixels, 100 milliseconds apart. Half a second later, record how far
up the view stayed and whether **Latest** appeared. The released check expects
150 pixels up, within two pixels, with the button visible.

A server build change during the gesture or an earlier browser asset means
insufficient evidence for this build. A jump on the target build is
still-present. Recovered requires a reproducing old-build baseline and a passing
target check. Record actual measurements; a published release and version match
alone cannot answer this question.

## Optional original-promise check

Where the project selected this check in its E2E brief, read the saved expectation
and coverage result on the original work item. The ordinary linked coverage
assignment may already be complete. When the exact candidate is available,
dispatch a separate evidence assignment to the same independent tester:

```sh
tightbeam dispatch --session <tester-session> --work-item <original-work-item-id> \
  --effect-kind evidence --subject "Original promise on <candidate-package>" \
  --memento uncle-enzo/github-evidence=<expectation-artifact-id> \
  --brief "Retrieve expectation <artifact-id> (SHA-256 <expectation-sha256>). Test its saved steps on package <download-location>, source <commit-url>, build run <run-url> attempt <attempt>, package SHA-256 <package-sha256>. Use <isolated-harness-and-runner-contract>. Follow the E2E modifier report template; deliver a report and verdict, then complete this evidence assignment for any outcome."
```

If packaging is pending, rely on the normal completion notice when it already
reaches you. Otherwise record a dependency wake on your coordination assignment
for the package assignment to close:

```sh
tightbeam wake --session <owner-session> --assignment <coordination-assignment-id> \
  --predicate '{"conditions":[{"fact":"assignment.state","op":"eq","value":"closed"}],"bindings":{"assignmentId":"<package-assignment-id>"},"resolverRef":{"kind":"assignment","id":"<package-assignment-id>"}}' \
  --fallback-after 3h --wait-reason "Waiting for candidate package details" \
  --prompt "Read the package outcome and exact candidate details before dispatching the saved steps."
```

This also works if packaging already closed. A fallback asks for status, not an
assumed success. Other observers can use the built-in `assignment-landed` fact
scoped to the assignment ID for completion; closure alone never proves a pass.
No new package-ready event or watcher is required.

Read the tester's verdict and report after completion. The report identifies the
expectation and its fingerprint, source commit, run and attempt, downloaded
package fingerprint, environment, inputs, expected versus actual at each step,
evidence and repeat instructions. `verified` binds the report artifact and hash;
`verification-failed` and free-text `inconclusive` reference the report in the
note and `uncle-enzo/github-evidence` memento without the artifact/hash pair.
`uncle-enzo/github-revision` identifies the candidate commit URL in every case.

Record progress on the coordination assignment. For a mismatch, wake the active
builder with the first differing step, package fingerprint, run and report. If
the builder's assignment closed, dispatch the finding to the responsible author
through the project's existing repair process. Keep the expectation intact;
changed intent needs a new version citing the decision and previous expectation,
and a fresh tester if the previous one has seen the code. Replacement packages
get a new evidence assignment and attempt. A pass applies only to tested bytes.

Use `work-item-get` to find assignments, `attests` to read verdicts and mementos,
`artifacts --work-item` to find files and `artifact-content-fetch` to recover
saved bytes. The repository's existing policy decides what a finding means for
release; this optional check adds no release requirement or publishing authority.
