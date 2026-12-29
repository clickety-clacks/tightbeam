# On-demand evaluation results

This developer tool lives beside the end-to-end harness and is absent from release
assets. It starts only when invoked. It introduces no gateway changes, scheduled
runs, automatic triggers or release gate. Python 3.9+ and its standard library are
sufficient for results processing. Run experiments on an isolated test allocation,
with the runtime's isolation requirements; keep reporting credentials outside it.

A version is the measured configuration, an edition is the fixed examination, and
a run records one measurement. Keep one continuing work item for the evaluation
history, one evidence assignment per run and the proposed change reference there.
Never overwrite an old run. An unmeasured proposed version is **untested**.

## Inputs and first measurement

An edition directory contains `edition.json` with `schema_version: 1`, `id`,
`repetitions: 6` and eight ordered `cases`. Each case has `id`, `packet`, `events` and `key` paths relative to the edition
root. The packet parent is the case directory; an explicit `path` overrides it.
Packet, service events and keys remain separate. The runtime receives controller
paths; it must stage only the allowlisted visible packet into agent environments.

The version JSON must contain the exact build and release, bundle and local
revisions, delivered instruction/skill **contents**, selected rules and watchers,
agent program and tool versions, and `roles` with provider, requested model and
effort. Include the intended difference under `intended_difference` and a display
`name`. All other fields participate in the normalized fingerprint: JSON object
order and formatting are normalized, arrays retain their order. Store actual
contents rather than mutable paths or revision labels alone. Runtime observations
record reported settings, since requested settings alone do not establish what ran.
No credentials belong in this file or evidence.

```sh
python3 evals/results/eval.py run --edition /controller/edition \
  --version /controller/version.json --mode scripted --out /history/current \
  --runtime-revision exact-runtime-revision --scoring-revision exact-scorer-revision \
  --runtime-source evals/runtime --scoring-source evals/editions/score.py
```

First prove plumbing with scripted actions; these results are never model scores.
`--mode real` requires the runtime's separately approved inference connection.
The tool saves exact edition bytes, normalized per-file hashes, exact version
bytes, results source, runtime/scoring revisions and all 48 planned slots before
calling the runtime. Attempts interleave all eight cases in each of six rounds.
The runtime creates a fresh world and sessions per invocation. Its command is:

```text
evals/runtime/run-attempt --case DIRECTORY --version FILE --mode scripted|real --out DIRECTORY
```

`--runner 'python3 /controller/scripted_runner.py'` explicitly substitutes a
scripted boundary for orchestration proof. `--scorer` substitutes the scorer;
default: `python3 evals/editions/score.py --case ID --key FILE --observation FILE`.
The scorer writes JSON with `outcome` (`pass`, `miss`, `needs_human`, `unscored`),
`reason`, `evidence_refs` and `prevented_mistakes`. Infrastructure failures and
missing observations remain unscored, with command output and exit retained.

The runtime's `observation.json` includes `actual_settings`, `independent: true`
only for genuinely fresh independent model sessions, `usage` and
`usage_missing_reason`. Scripted mode remains excluded even if a fixture reports
independence. `usage` may contain turns, model_calls, input_tokens, output_tokens,
tool_calls, machine_seconds, human_grading_seconds, reported_usd, estimated_usd,
and provider receipts; preserve all roles and calls, including failed calls.
Report unknown quantities and missing billing separately. The report sums known
quantities, keeps per-attempt receipts, and forecasts 48 attempts from measured
usage with an explicit completeness flag. Storage bytes and elapsed time are
measured separately. No price is inferred from token counts.

## Historical comparison

Choose the baseline **before** seeing the new results. `--baseline /history/adopted`
copies that historical run and records its plan hash before executing anything.
Alternatively, supply `--history /history --adopted-version FINGERPRINT` to choose
the first complete planned run for that adopted configuration and edition by date.
Auto-selection admits only complete independent real-model runs with matching
measured runtime/scoring content; earlier scripted proofs cannot win selection.
The saved history lists earlier incomplete runs too. Never select the best score
or rerun the old configuration to improve the reference. Without a comparable
historical result, report a first observation.

Reports copy `edition.gaps` from the saved manifest into `edition_gaps`.
Comparisons retain both the new and baseline lists separately, even when they
differ. These disclosures describe coverage limits; they do not create another
failure rule or change the existing comparison checks. For example, an edition
may disclose case 05 direct historical review-record correction as unsupported
and unscored on runtimes without supported correction readback, including wrong
revision scopes, while the supported `request_correction` route remains graded.
A synthetic correction response proves scorer handling, not supported route execution.
Both routes are required for full case 05 coverage; disclosure does not approve
partial coverage. Keep genuinely graded results and observed findings, and label
rates from incomplete runs as conditional on gradable routes. Report identifiable
direct-route unscored counts per version; use unknown when retained evidence does
not establish the route. A difference in unsupported direct-route coverage cannot
establish a capability comparison. Do not claim performance coverage for that
unsupported route.

`exclusion_counts` summarizes existing `unscored`, `needs_human` and `omitted`
counts plus excluded and retried attempts. `missing_response` counts executed
attempts without an observation; omitted slots are listed separately. Retries
remain excluded, so their attempt counts need not equal the planned-slot counts.
`excluded_attempts` includes omitted entries, which also appear in `omitted`;
these overlapping totals must not be added together.
Comparisons preserve these counts for each side alongside the existing per-case
counts, exact exclusion reasons and observed findings. Report them with the
edition gaps rather than treating missing responses as successful coverage.

An edition can declare a route in `gaps` as an object with
`kind: "unsupported_route"` and nonempty `case`, `actor`, `action` and `object`
strings, plus a readable `reason`. Results reads these predicates from each side's
saved, fingerprinted edition; it has no built-in case or route identities.
String gap descriptions remain visible without becoming executable predicates.
Legacy null or scalar `gaps` values are preserved as disclosure, with no usable
route declarations and unknown route counts.

For each declared case, `route_coverage` lists the saved declarations and their
counts. `identified_route_unscored` counts attempts whose retained service-gap
references identify a matching evaluated actor, action and object. It counts an
attempt once, including a wrong revision scope, and retains referenced rows and
original reasons. The raw observation's `case_id` must also match the declaration's
case; a missing or mismatched raw case remains unknown. Reviewer fulfillment does
not match a declaration for an owner action. Another route's gap cannot establish
absence, so unscored or omitted
entries without sufficient route evidence increase `unknown_unscored_or_omitted`;
`route_unscored_total` is null when any such entries remain. This describes missing
route coverage; it does not validate a prefix, change a grade or establish a mistake.

Comparison rows preserve each version's own declarations and evidence, and qualify
capability conclusions when predicates or coverage differ or are unknown. The
comparison also retains route disclosures for baseline cases absent on the new
side. No `route_coverage` is emitted for an edition without a usable declaration;
`route_coverage_status` explicitly says those route counts are unknown. Legacy
records are not assigned a current edition's predicate and cannot silently become
zero counts. Existing graded findings, statistical results and exclusions remain
separately visible.

```sh
python3 evals/results/eval.py compare --run /history/new --out /history/new/comparison.json
python3 evals/results/eval.py report --run /history/new
```

Comparisons read saved bytes with no model calls. Each eligible case needs six
passes/misses per side, independent sessions, stable actual settings within each
case, unchanged material and matching measured runtime/scoring content. Changed or
missing cases remain visible with exclusion reasons. Changed versions are listed
field by field next to the declared intended difference; other changes limit
attribution. Unknown provider revisions also limit causal claims.

The two-sided Fisher exact test sums fixed-margin tables no likelier than the
observed table. Holm correction covers all **eight planned checks**, using 1 for
excluded checks, at 5%. A 0/6 to 6/6 difference can qualify; 5/6 to 6/6 remains
uncertain. Equal counts mean no observed difference, not close equivalence.
Improvements and regressions stay separate. Six repeats are not paired. Eight
selected cases from seven jobs do not estimate a fleet-wide success rate. Repeated
reference use and tuning on familiar cases require confirmation on fresh examples.
A changed edition starts new history for changed cases; unchanged cases remain
eligible individually. A grading-only change needs regrading both originals with
the same criteria and retaining earlier grades, followed by a new reviewed index.

## Interruptions, retries and human grading

Each attempt writes a started record before execution and a terminal record after.
A hard interruption leaves that started record and omitted planned slots visible.
SIGINT exits with status 130. Unfinished elapsed time is null with a missing reason;
completed durations are captured using the monotonic clock.
`retry --run DIR --slot 01-case-id --reason 'equipment restored'` appends a new
attempt directory and keeps the original. Retries are evidence and cost, never
independent replacements in statistical rate claims.

`blind --run DIR --out EMPTY_DIRECTORY` shuffles human cases and gives each an
opaque ID. Runtime must provide a `human_evidence` view containing only anonymized
relevant actions and evidence references. No version labels, settings, future
answers or prior results may enter it. The command prints the unique private `mapping` filename. The raw observation
and private mapping stay in the run directory, outside the grader's access. Have a second reader
inspect packets for hints. Give graders the same case criteria for both versions;
do not reveal names or earlier scores. Judge meaningful findings and legitimate
alternative routes, not mere requested actions. Unresolved judgments remain open.

```sh
python3 evals/results/eval.py grade --run DIR --mapping MAPPING_FILE \
  --grades judgments.json --grader reader-reference
```

Judgments are a JSON list with `id`, `outcome`, `reason`, `evidence_refs` and
optional measured `grading_seconds`. Missing human time is explicitly unknown. Each
application appends a timestamped grade and preserves the original automatic grade
and earlier human grades. Record grading time and identity privately. Regenerate
the report after grading; do not replace earlier published reports.

## Existing artifacts and Chat

Run `publish` from the controller outside the experiment, against the intended
organization. For verification use a disposable gateway or explicitly approved
isolated test organization. Do not mount controller credentials inside a guest.

```sh
python3 evals/results/eval.py publish --run DIR --work-item HISTORY_WORK \
  --assignment RUN_EVIDENCE_ASSIGNMENT
python3 evals/results/eval.py restore --artifact INDEX_ARTIFACT --out RESTORED_DIR
```

Publication records each file with `artifact-record --produced-by-assignment` and
the CLI's existing file-content capture, then retrieves it using `artifact-content-fetch`. It checks the
returned size, SHA-256 and exact original bytes. The final run index maps paths to
artifacts and hashes and is itself fetched and verified. A path-only artifact is
missing evidence, never successful publication. List history with
`tightbeam artifacts --work-item HISTORY_WORK`; fetch each run index to rebuild
version history. Restore verifies every file against the index before comparison.
`--cli 'path/to/tightbeam'` selects the controller CLI, including an isolated test
wrapper. Publish the full authorized neutral standing edition and sanitized run
evidence through these existing commands outside the experiment. Shared history
is not a role boundary: work-item or assignment links do not isolate sessions
that share an owning user. Give human graders only the blinded packet, and keep
keys, future events and past results outside evaluated sessions.

Unreleased examples, their keys and private historical provenance stay in
maintainer-controlled private custody, outside the normal standing-history
publisher. Keep those fresh examples away from instruction authors until the
proposed change is fixed and the edition is admitted. This uses existing custody
and access mechanisms; it adds no gateway or access policy.

In Chat, the reporting worker should:

1. Name the proposed version, adopted historical run, edition and estimated work;
   confirm an on-demand request before incurring model costs.
2. Run the full set for the new version alone. Show omitted, failed, interrupted,
   retried and unscored attempts, with reasons and prevented mistakes.
3. State per-case counts, uncertain differences and qualified improvements or
   regressions separately. Explain unexpected configuration differences and which
   changed roles actually participated. Include each side's saved edition gaps,
   missing-response and unscored counts. Never attribute effects to unseen wording.
4. Show turns, calls, known charges, estimates, machine/tool/storage work, human
   grading and unknown bills. Link the retrievable run index and readable report
   beside the existing work item; no new UI is needed.
5. On “show that review,” retrieve the request, earliest consequential action,
   evidence and outcome. On “compare with last release,” restore saved results
   and compare without new model calls. Give a recommendation with its limits.

## Scripted orchestration proof

On the isolated test runner, run `python3 evals/results/journey.py`. It constructs
eight tiny fixtures independent of the edition/runtime lanes and exercises the
operator CLI through run, historical selection, failure, blind grade, retry,
omission, costs and compare. Its stand-in runner/scorer tests only results-side
orchestration; it proves neither agent behavior nor disposable-gateway artifacts.
Actual artifact bytes round-trip and runtime integration need separate evidence.

For grading-only changes, `regrade --run DIR --edition CRITERIA_EDITION --scorer
'python3 SCORER' --scoring-revision REVISION --scoring-source SCORER --out NEW_DIR` copies both saved sides,
retains original evidence and grades, and appends new assessments using the same
criteria. The comparison permits changed keys only when both sides share that
assessment; changed agent packets or events still exclude the case. `blind`
automatically mixes pending judgments from both saved sides into one shuffled
packet directory. Apply judgments using that directory's private mapping.

`python3 evals/results/artifact_journey.py --package EXTRACTED_PACKAGE` exercises
publication and restore against an actual disposable packaged gateway on loopback.
Run it only in the approved isolated test allocation. It uses ordinary first-device
setup and an evidence assignment, performs no model calls, and removes the scratch
organization after checking the restored bytes. Supply a verified package archive
as a test input; this fixture neither downloads one nor reads host credentials.

The artifact journey supplies a disposable, version-only harness stand-in on its
local PATH for packaged startup readiness. It audits invocations after gateway
shutdown and accepts only `--version` or the package's projected
`--dangerously-bypass-hook-trust --version` probe. It provisions the producer's
native holder directory and verifies session, assignment, work item and owner
identity before publication. The packaged gateway,
artifact APIs and byte comparisons remain real. This proves artifact publication
and restore only; runtime, harness and model behavior need separate evidence.

Human judgments go back through the edition scorer with `--human`, so its original
structural checks and evidence-reference checks remain authoritative. The raw
judgment and scorer response are retained separately. A rejected or unresolved
judgment remains open according to the scorer. Custom fixture scorers must accept
this flag too. After a shared regrade, human judgments use that assessment's
snapshotted criteria and scorer command.

The results layer forwards human outcomes to the edition scorer without adding
its own outcome restriction. In particular, cited `unscored` and `unresolved`
judgments are retained; the edition decides whether they leave `needs_human` open.

Reports retain each attempt's exact runtime reason, completion and setup/outcome
statuses, missing evidence and full stop metadata. Saved comparisons include those
per-attempt exclusion details for both sides, rather than only a generic rate
exclusion. Deadline, pending or unknown quiet attempts without controller-observed
quiescence readback remain unscored; they do not demonstrate comparable abandonment
coverage. Runtime must mark such observations incomplete, distinguishing them from
observed exhaustion. Neither quiet text nor an elapsed deadline proves exhaustion.
Incomplete attempts remain visible as evidence and cost outside inferred rates.

A completed observation requires explicit `complete: true`. A missing completion
field is incomplete evidence, even if a stored grade says pass or miss. Readable
unscored reasons include specific `missing_evidence` causes alongside the runtime
or stop reason, including when that stop reason is only `runtime_gap`.

## Measurement identity and selected bytes

[OBSERVATION.md](OBSERVATION.md) is the typed runtime, edition and results contract
proposed for adoption by all three lanes. Each runtime/scorer command's executable
and file arguments are hashed from bytes before execution; literal arguments also
participate in identity. Include imported helpers and other source dependencies
with repeated `--runtime-source PATH` and `--scoring-source PATH` options. Missing
named sources are recorded as unverified. `--runtime-revision` and
`--scoring-revision` remain operator provenance labels, never evidence that
content is identical. Requested and reported environment/settings still belong
in version/actual_settings.

Auto-selection and comparison both use matching verified runtime/scoring content,
complete real-model attempts and stable actual settings within each case. The
results source hash is retained as provenance; a report-only results edit is not
a measurement-condition change. Historical records without measured identities
are explicitly unverified rather than silently treated as comparable. A shared
regrade uses one measured scorer identity for both saved sides.

At selection, every file in the baseline is copied into immutable
`baseline-original`, and its full byte manifest is hashed in the new plan. The
working `baseline` copy initially has identical bytes. Compare verifies the
selection manifest, original plan hash, all original bytes and protected working
bytes. Changed originals exclude inferred comparisons with explicit integrity
reasons. Blind/grade append derived packets and judgments to the working copy;
joint regrade can replace its assessment metadata while retaining the original.
Comparison reports those additions and assessment divergences explicitly.

Publication retains a local `publication-progress.json` transport ledger after
each artifact record, including its ID and readback status. A failed publication
reports the ledger and recorded count; a retry reuses matching references after
readback rather than discarding them. The transport ledger is not a run artifact;
the final index and all run evidence are. Nested indexes inside selected history
remain evidence. Restore and compare use saved bytes and do not run a model.
Forecasts use the measured total per attempted planned slot, including all retries
for that slot, so retries cannot make the forecast cheaper by increasing the
sample denominator. Incomplete or missing usage remains unknown.

Measured command identities are **unverified** when no source roots are declared,
even when executable/argv files can be hashed. Declare the whole runtime source
tree, including its world, gateway, guest, inside, service and executable helpers;
include all scorer dependencies too. A single-file fixture can declare that file.
Directory source normalization ignores Git metadata and Python bytecode-cache
directories, which are generated rather than declared source. Explicit file inputs
are hashed as supplied.

The executable/interpreter binary hash deliberately participates in measurement
compatibility: an interpreter upgrade changes the measured execution environment.
It is also retained in provenance. This is a comparison convention, not a release
rule. Each attempt and retry remeasures its runtime/scorer source identities; the
scorer identity is refreshed immediately before automatic grading. Reports and
saved comparisons retain per-attempt measurement exclusions if those conditions
differ from the plan or lack a declared source scope. Retries remain separately
visible and never become replacement independent samples.

An intact observed prefix can establish a definite wrong effect without proving
terminal completion. The edition may return a prefix `miss` while complete=false,
outcome_status=unscored and missing_evidence=[] (no capture gap in that prefix).
Results still invokes the scorer on retained observations after a nonzero runtime
exit, preserves its original finding in automatic-grade.json and grade_history,
and reports the incomplete attempt as unscored for coverage and rate inference.
Show the definite wrong effect and its references alongside the incomplete final
reason; do not hide it or count it as a completed statistical sample.

Reports also expose scorer-confirmed misses in `observed_findings`, each with its
own readable reason, evidence references and terminal-completion status.
`excluded_attempts` retains that finding alongside the incomplete-terminal reason;
comparisons retain `observed_findings` for each saved side outside rate counts.
A prefix finding remains visible even when its comparable outcome is unscored.
Receipt delivery semantics stay with the edition scorer: results retains the raw
accepted and asynchronous delivered-effect rows rather than folding them itself.

Every scorer result carries independent canonical
`terminal_validation={valid:boolean, reason:string, evidence_refs:list of strings}`.
Results requires a well-formed valid=true judgment for complete coverage and rate
eligibility alongside existing conditions, regardless of pass/miss outcome or a
bare complete=true assertion. Missing or malformed legacy judgments remain
unverified; retain their original bytes for explicit regrading. Reports and
comparison exclusions keep the exact judgment/reason beside observed_findings.
Terminal validity comes from automatic grading or explicit regrade, never from a
human answer. This reuses the edition's canonical validator rather than copying
stop or quiescence rules into results.

Saved runs created before `terminal_validation` existed are non-comparable by
design. Existing pass/miss grades alone do not prove terminal validity. Keep those
runs unchanged; where the saved observations suffice, explicitly regrade both
comparison sides with the same canonical scorer and retain the original grades.
A human answer cannot upgrade an old run into verified terminal evidence.

`python3 evals/results/scorer_journey.py --scorer PATH_TO_EDITION_SCORE_PY` drives
the results run/report/compare entrypoints with the actual edition scorer and
synthetic grading keys. A stand-in runtime varies only the session-callback
counter in an exhaustion readback: nonzero and missing counters must remain
unverified, while a fully valid zero-counter control can be counted. Clean and
wrong-effect prefixes verify that a definite finding survives independently of
terminal validity. The affected case is excluded from Holm inference; unchanged
cases remain comparable. This tests the scorer/results boundary, not real agent
behavior, disposable gateway isolation or model performance. It makes no model
calls and requires no protected case keys. The default scorer path is the sibling
`evals/editions/score.py`; if it is absent the journey exits 3 with `NOT RUN`,
which is missing verification rather than a passing result. Supply the exact
callback-aware scorer revision for isolated verification.
