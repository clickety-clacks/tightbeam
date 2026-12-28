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
  --runtime-revision exact-runtime-revision --scoring-revision exact-scorer-revision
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
The saved history lists earlier incomplete runs too. Never select the best score
or rerun the old configuration to improve the reference. Without a comparable
historical result, report a first observation.

```sh
python3 evals/results/eval.py compare --run /history/new --out /history/new/comparison.json
python3 evals/results/eval.py report --run /history/new
```

Comparisons read saved bytes with no model calls. Each eligible case needs six
passes/misses per side, independent sessions, stable actual settings within each
case, unchanged material and compatible runtime/scoring revisions. Changed or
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
wrapper. Keep all private evidence in the appropriate organization's artifacts.

In Chat, the reporting worker should:

1. Name the proposed version, adopted historical run, edition and estimated work;
   confirm an on-demand request before incurring model costs.
2. Run the full set for the new version alone. Show omitted, failed, interrupted,
   retried and unscored attempts, with reasons and prevented mistakes.
3. State per-case counts, uncertain differences and qualified improvements or
   regressions separately. Explain unexpected configuration differences and which
   changed roles actually participated. Never attribute effects to unseen wording.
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
'python3 SCORER' --scoring-revision REVISION --out NEW_DIR` copies both saved sides,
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

Human judgments go back through the edition scorer with `--human`, so its original
structural checks and evidence-reference checks remain authoritative. The raw
judgment and scorer response are retained separately. A rejected or unresolved
judgment remains open according to the scorer. Custom fixture scorers must accept
this flag too. After a shared regrade, human judgments use that assessment's
snapshotted criteria and scorer command.
