# Tightbeam performance adapter

Run this adapter through the shared Harklight E2E performance runner on an
approved isolated Linux test host. The adapter takes one absolute artifact
directory. The runner sets `PERF_SCRATCH_DIR`, captures adapter output, and
computes percentiles from the UTF-8 `samples.tsv` observations.

Set `PERF_PACKAGE` to a source supported by the Tightbeam package intake.
Use `file:/absolute/path/to/package.tgz` for a staged package with its matching
`SHA256SUMS`, or `build:SHA` to assemble a checkout revision. The adapter
records package commit and digest independently of the runner's adapter
checkout revision. Keep both pinned for comparisons.

```sh
PERF_PACKAGE=file:/scratch/package.tgz python3 /path/to/harklight-e2e/perf/runner.py \
  run --source . --suite tightbeam --out /scratch/artifacts/tightbeam
python3 /path/to/harklight-e2e/perf/runner.py report \
  --results /scratch/artifacts --out /scratch/report tightbeam
```

Use the scripted E2E toolchain, including Elixir/OTP, npm, the required harness
CLIs, Python, SQLite and Linux user/network namespaces. The template helper
installs package adapters with a fresh home and no provider credentials.
Every benchmark gateway starts in the scripted loopback namespace with
synthetic credentials and the existing local fake model. The adapter never
reads the real E2E credential directory. The package has its own base, home,
database, logs and temporary files. Process cleanup and scratch removal are
recorded in `cleanup.txt`. The runner removes its enclosing scratch path.
The adapter allows 90 minutes for dependency setup, package assembly and
measurement. It bounds driver and diagnostic-capture shutdown separately.
Publish the report and artifact only after `python3 perf/redact.py <output>`
succeeds on the entire result tree. Detailed adapter output is kept in
`adapter-detail.log` so it can be filtered with the other diagnostics. A file
or directory name containing the runner account or hostname as a filename
component blocks publication.

## Workload

Boot a fresh packaged gateway, pair a synthetic device, and create four
working streams and a history stream through the client API. Stop the gateway
and insert 20,000 synthetic historical messages into SQLite. Boot that
populated store in a new gateway process and measure until its boot readiness
report includes the scripted Claude leg. The driver submits 16 rounds of four
concurrent streams with a one-second target interval and no catch-up concurrency
across rounds. Each stream rotates through immediate wake, conditional wake
followed by a scoped fact, and assignment dispatch. The fake model returns a
fixed reply. Allow the gateway to batch notices and drain to persisted terminal
turns. A stimulus refusal, missing source, or duplicate delivery fails the
leg. Distinct sources can share one delivering notice turn. Latency, memory,
SQL counts and timeout counts have no performance pass thresholds.

## Samples and limits

- `populated_ready` is elapsed driver wall time through the packaged boot and
  readiness observer. It includes loopback namespace startup and the observer
  polling interval. It does not include fixture construction.
- `*_to_wake_fired`, `*_to_delivery` and `*_to_turn_end` use persisted source
  wake creation and firing timestamps and the linked turn's timestamps.
  Delivery measures time to the gateway starting the turn. Sources delivered
  Direct dispatch uses the assignment opening timestamp. Queued dispatch
  follows the persisted wake to its delivering turn.
  `condition_fact_to_delivery` starts at the matching condition fact timestamp. A
  fallback does not count as fact recognition.
  in one notice batch can share a turn. `terminal_turns` counts distinct turns.
- `gateway_rss` and `gateway_open_fds` are Linux procfs reads for the gateway
  BEAM after each round. They exclude the driver, model and adapter processes.
  The samples are observations during the burst and can miss peaks between
  rounds.
- `writer_queue` uses `db_server_completed.queue_ms` where
  `effect_kind=write`. `sqlite_commit` measures the duration of the
  instrumented SQLite call for the exact normalized `COMMIT` statement.
  The statement ID is the first eight SHA-256 bytes prefixed by `sql_`.
  The DB owner calls `DBObservation.sqlite` around `Sqlite3.execute` for
  transaction COMMIT. The span reports duration for attempts, including a
  possible SQLite error. It excludes callbacks and unrelated statements.
- `observed_slow_write_sql` uses the gateway's default 2,000 ms slow statement
  definition on captured write SQL spans. `observed_write_deadline_exceeded`
  counts distinct write call IDs with a deadline-class result in the window.
  The existing `result_class` field is now set to `deadline_exceeded` on a
  `db_call_abandoned` observation only when its caller uses deadline mode.
  Ordinary abandon retains its prior shape and counts separately. If an
  ordinary caller abandoned before the owner later refused the expired
  request, the ordinary caller record takes precedence for that ID. Calls
  that expire before entering DBObservation have no diagnostic ID and are
  outside these counts. Read and unclassified operations are excluded.
- The gateway's primary diagnostic sink still rotates through four files
  bounded at 4,096 records or 16 MiB each. The Linux adapter arms an inotify
  watcher before the measured gateway starts. It keeps a scratch hard link
  for each observed primary inode, then copies the pinned segments after
  teardown. Multiple names for one inode never create duplicate samples.
  Slow and pressure side archives are retained as evidence only. The
  `diagnostic-capture.json` generation count and
  `observation-coverage.json` timestamp bounds, sink health and gap list
  document coverage. Missing segments, event loss and sink failures leave
  the leg failed with partial samples preserved.
- `holder-prod-report.json` retains the packaged TurnFinishMetrics report,
  for the exact half-open burst window, with its collection start and
  aggregate count, p50, p95 and maximum. The driver verifies that the report
  contains actual finishes in that window. These aggregates are omitted from
  TSV because it requires individual observations. Turn finish is the committed running-turn ending, including
  DB admission and inline recognition. The scheduler's in-memory collector
  resets if the scheduler restarts.

The evidence contains only synthetic workload data and scratch-gateway
diagnostics. Keep test-host wiring outside the source and workflow report.
