# tightbeam_ex — agent notes

## Branch and release conventions

`main` is the only long-lived development branch. Use short-lived branches and
reviewed pull requests targeting `main`. Cut each release from a
`release-candidate/*` branch created at a recent `main` commit; the
[release train](docs/RELEASE_TRAIN.md) has the steps. Carry open
version-branch work onto `main` without losing work or delaying the pending
release. Preserve old branches and history; this transition does not authorize
deleting branches or rewriting history.

Develop major multi-commit work behind a default-off feature flag on main. When the feature is testable, tell the operator and, with the operator's approval, enable it on the operator's test installation. Shipped releases keep the flag off by default so other users opt in. Release the feature by removing the flag, so it is on for everyone, after its soak or on the operator's explicit instruction. Record each flag's owner, testable state and removal condition in the feature-flag register.

### Release pauses

During a release pause, merge to `main` only if the work is behind a feature flag
and the release owner explicitly allows the merge. Work a flag cannot switch
off, such as new stored records, schema changes, or install-time upgrade steps,
waits until the release is cut. After the cut, follow the feature-flag policy above.

When lifting or re-imposing a pause, the release owner tells every owner with
pending merges and confirms each received the update. A previous reopening
does not carry over to a re-imposed pause.

### Release and install work

Run measurements as soon as they are needed. Measurements on a disposable copy
of production data run off the production host need no extra approval. Measure
only timings, counts, and internal code names. Never measure content or
identities.

Run release and install steps back to back. Start the next step as soon as the
previous one finishes and the next step's requirements are met. Do not insert
timed waits, due times, or scheduled checkpoints between steps.

### Cutting a release

Before building a candidate, pass all three gates in
[the release train](docs/RELEASE_TRAIN.md): every change in earlier releases is
on `main` or accounted for as an equivalent or an intentional removal ruled by
the product owner; the proposed release boots and migrates from a database
shaped like the previous release's on an isolated host; and every pull request
to `main` runs the full Linux suite, plus native macOS smoke unless the change
set is proven inert for macOS. Check both contexts before building a candidate.
Do not merge a pull request with either check red;
at present, the checks report results but do not block merges automatically.
A missing feature blocks the candidate; a **Breaking changes** entry does not
replace release parity. Then CI builds a candidate and `SHA256SUMS` from the
exact release commit without publishing a release. Those exact bytes are then
staged as a GitHub prerelease and under the npm `candidate-<version>` dist-tag,
so the soak installs them the way users do; GitHub and npm `latest` stay on
the previous release. After the user separately approves installing that exact
candidate, soak those bytes on the maintainers’ production deployment. The
soak is the final check; other testing stays in CI and isolated environments.
Promote the identical bytes to latest only if the soak is healthy. A failed
candidate is never promoted; mark its prerelease do-not-install, remove its
npm candidate tag, fix the problem and build a new candidate. Record the
candidate hash, soak outcome and publication identity. Every candidate or
release installation needs the user's exact approval. If the release tooling
cannot support this flow, report the gap rather than substitute a rebuild or
promote before the soak.

The fourth release gate requires a recorded health check with a `healthy`
result for the exact candidate running on the maintainers' production
deployment under real load, with its installed acceptance closed, before
promoting. It does not prevent installing an unpublished
candidate for testing; the exact-install approval still applies.

Keep a broken published release available. Put a clear do-not-install warning at
the top of its notes naming the failure and safe replacement, and mark it
prerelease so it cannot be latest. Delete a release only for a leaked secret or
a legal problem.

Every release note must include a **Breaking changes** section listing each
client-visible change to responses, fields, delivery, or stored data that Chat,
Tuner, ATC, or the Harklight Tightbeam adapter may depend on, or state
"None".

## Guidance changes with behavior

When a change alters agent-facing behavior (commands, options, CLI help, the
wire contract, seeded rails and rules), update the guidance agents read about
it in the same change: the shipped skills, the operating manual, seeded and
kungfu guidance. At minimum bump the date in `guidance-last-updated.txt`. The
e2e `guidance` area (`e2e/guidance_test.exs`) fails a run whose change touches
agent-facing code without touching guidance. Both path lists are in
`[area.guidance]` in `e2e/areas.toml`.

## Keep the substrate neutral

The substrate (`priv/seed`, `priv/guidance`, `priv/skills`, and Main's default
archetype) stays neutral. Put ways of working in the applicable kungfu bundle,
never in substrate guidance.

## ACP / harness facts (for anyone touching the adapter layer)

- **Zed is the ACP reference implementation.** For ANY protocol capability/semantics
  question (session lifecycle, methods, update shapes): read
  github.com/zed-industries/agent-client-protocol and the zed source BEFORE concluding
  a capability exists or is missing. Two stale conclusions were already overturned by
  it (per-session unload EXISTS as session/close; hook semantics).
- **Harness CLIs auto-update under us** (codex 0.144.5→0.144.6→0.145.0 in two days).
  Pin binaries explicitly (CODEX_PATH); re-probe behavior per version; never trust
  yesterday's diagnosis against today's binary.
- **codex hooks run under `codex app-server` (the adapter path), TRUST-GATED** — not
  inert (that earlier conclusion was a 0.144.x bundled-binary + untrusted-state
  artifact, refuted 2026-07-23). The same core engine serves every frontend. A
  hook handler arms only if trusted or `bypass_hook_trust` is set; that key is a
  thread/start REQUEST override only, not config.toml or an app-server CLI flag.
  tightbeam delivers it via `CODEX_CONFIG={"bypass_hook_trust":true}`
  on the adapter spawn, which codex-acp spreads into every thread/start config map.
  Verified at rust-v0.145.0: PreToolUse fires for shell + unified_exec (tool "Bash",
  full command text) and deny actually blocks. Two prerequisites: CODEX_PATH must pin
  the binary (codex-acp otherwise runs a stale bundled 0.144.5), and the boot
  wiring-check prompt must ask the probe model to echo the refusal verbatim (codex
  surfaces a block as a tool result, not agent text).

## Change only what the task requires

A change to EXISTING OBSERVABLE BEHAVIOR needs named, LIVE authority: a clause in a
current (non-archived) spec, an explicit directive, or a confirmed bug. Verify the
clause's currency — a clause's existence is not its authority (a retired spec's ghost
clause once silently killed session-implied CLI identity). Conformance sweeps,
port-fidelity mandates, refactors, and tidiness NEVER authorize behavior changes: when
a clause you're implementing demands one, STOP and report it as a finding for
adjudication. Parity refactors owe byte-parity except changes the spec names as
intentional.

## React to events; don't poll your own data

Work the gateway does on its own state should run when the state changes, not
on a timer that re-checks it. A loop that wakes every second to ask "did
anything change?" costs the same whether or not anything did, grows with the
data it scans, and shares the one database owner with every request, so a slow
pass stalls the whole gateway. Fire on the event that causes the work (a write,
a turn ending, a lane changing state), and when work is due at a time, set one
timer for the earliest due time instead of ticking.

Poll only where the event-driven version is too complex for the value it gives,
or where the state lives outside the gateway with no way to be told (an external
service with no webhook). When you add a safety net for missed events, make it
slow (minutes), have it repair what it finds, and count each repair as a miss in
the gateway's miss counter with a log line naming what was missed, so production
data shows whether the event path ever drops anything.

## Verification

Release database fixtures in `test/fixtures/releases` come from the corresponding release packages.

- The Evidence section of
  `test/support/fixtures/kungfu/agentic-engineering/guidance/engineering-core.md` decides which
  tests to add or require. Established tests and gates, including CI
  configuration, stay; take one you believe is wrong to its owner. Adding a
  gate, check or process step needs the user's approval.
- Repository commands. Run those whose checks that rule keeps:
  - Elixir: `mix format --check-formatted` and `scripts/verify_mix.sh`.
  - Rust, from `cli/`: `cargo fmt --check` and `cargo test`.
- The canonical gate handles environment hygiene. For ad-hoc Mix runs outside the
  script, such as `mix test path/to/file.exs`, use `env -u NAME` to remove every
  inherited `TIGHTBEAM_*` and `RELEASE_*` variable.
  The canonical gate removes inherited `TIGHTBEAM_*` variables before setting its
  test-specific values. Keep stripping both prefixes: that proof covers
  only config, while `RELEASE_ROOT` is read directly from the environment in `lib/`.
- Make the requested change first, then run the focused checks that exercise it.
  Do not run a full-suite baseline before writing code; an untouched-tree replay
  delays the change without proving its result.
- For a change to shipped documentation, use `sh packaging/assemble.sh` when
  package inclusion or assembly is the behavior under examination; documentation
  alone does not require a build or full suite.

## Tests — a green run is not the goal, a correct one is

**Green tests < correct tests.** A suite that passes because its assertions were removed is
worse than a red one: it reports safety it does not have, and it hides the regression from
everyone downstream.

- Preserve tests of required behavior; removing or weakening their assertions to
  hide a defect is not a passing result. Remove a test or gate only through its
  owner. Removing a feature or module
  still needs authority for that behavior change.
- **Never stub a test out** — no `assert true`, no emptied body, no permanent skip/tag, no
  assertion weakened until it stops failing. A test that asserts nothing is a lie.
- **Reconcile instead.** When a test fails, first decide which side is wrong. If the code is
  wrong, fix the code. If the test encodes behavior the spec has since changed, rewrite it to
  assert the NEW correct behavior — the test keeps its subject and its teeth.
- **Make sure the test is real.** It must be able to fail: it exercises the actual subject, it
  asserts a specific observable outcome, and breaking the code it covers turns it red. If you
  cannot state what regression it would catch, it is not a test yet.
- **A mock that diverges from the real harness tests fake shit.**
  Mocks are valid ONLY for properties that live entirely on OUR side of the ACP seam
  (durability, ordering, races, SQL — stage pathologies freely). Any test whose property
  depends on what the OTHER side actually does is circular through a mock: it verifies our
  handling of a reply we authored. Every boundary assumption a mock encodes (which methods
  exist, what replies carry, which config options a harness declares) must be backed by
  recorded real responses or applicable live evidence. Choose the `feature_smoke` cases
  that exercise the affected adapter behavior; touching the adapter seam alone does not
  require the full matrix.

## Report dirt, never accommodate it

Code that meets unexpected state — a database in an unknown shape, a missing table, a
file an older version wrote — must REFUSE LOUDLY and name what it found, never guess
and repair. Probing live state to deduce its shape (try-and-catch-duplicate ALTERs,
sniffing stored DDL, existence guards) is the tell; ~2,000 lines of exactly that were
deleted 2026-08-01. If a shape must be known, stamp it at write time; a missing or
unknown stamp is a refusal and a bug report, never an inference.
